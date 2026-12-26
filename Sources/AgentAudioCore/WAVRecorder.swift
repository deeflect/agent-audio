import CoreAudio
import CRingBuffer
import Darwin
import Foundation
import os

public let maxWAVDataBytes: UInt64 = UInt64(UInt32.max - 36)

public enum WAVError: Error, LocalizedError, Equatable {
    case invalidSampleRate(Int)
    case invalidChannels(Int)
    case dataSizeOverflow(UInt64)
    case openFailed(String)
    case alreadyRecording

    public var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let sr): return "Invalid sample rate: \(sr)"
        case .invalidChannels(let ch): return "Invalid channel count: \(ch)"
        case .dataSizeOverflow(let bytes): return "WAV data size exceeds 4 GiB RIFF limit: \(bytes)"
        case .openFailed(let msg): return msg
        case .alreadyRecording: return "Recording already in progress"
        }
    }
}

public func makeWAVHeader(dataBytes: UInt32, sampleRate: Int, channels: Int) throws -> Data {
    guard sampleRate > 0, sampleRate <= 768_000 else {
        throw WAVError.invalidSampleRate(sampleRate)
    }
    guard channels > 0, channels <= 64 else {
        throw WAVError.invalidChannels(channels)
    }
    guard UInt64(dataBytes) <= maxWAVDataBytes else {
        throw WAVError.dataSizeOverflow(UInt64(dataBytes))
    }

    let blockAlignInt = channels * 2
    let byteRateInt = sampleRate * blockAlignInt
    guard blockAlignInt <= Int(UInt16.max), byteRateInt <= Int(UInt32.max) else {
        throw WAVError.invalidSampleRate(sampleRate)
    }

    var d = Data(capacity: 44)
    func putU32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    func putU16(_ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    d.append(contentsOf: "RIFF".utf8)
    putU32(36 + dataBytes)
    d.append(contentsOf: "WAVE".utf8)
    d.append(contentsOf: "fmt ".utf8)
    putU32(16)
    putU16(1) // Linear PCM
    putU16(UInt16(channels))
    putU32(UInt32(sampleRate))
    putU32(UInt32(byteRateInt))
    putU16(UInt16(blockAlignInt))
    putU16(16)
    d.append(contentsOf: "data".utf8)
    putU32(dataBytes)
    return d
}

public struct AudioLevelMetrics: Equatable, Sendable {
    public let peakDB: Double?
    public let rmsDB: Double?

    public init(peakDB: Double?, rmsDB: Double?) {
        self.peakDB = peakDB
        self.rmsDB = rmsDB
    }
}

public func computeAudioLevels(peakInt16: Int32, sumSquaresNormalized: Double, sampleCount: UInt64) -> AudioLevelMetrics {
    let peakNorm = Double(peakInt16) / 32767.0
    let peakDB: Double? = peakNorm > 1e-7 ? ((20.0 * log10(peakNorm)) * 10.0).rounded() / 10.0 : nil
    let rmsNorm = sampleCount > 0 ? sqrt(sumSquaresNormalized / Double(sampleCount)) : 0.0
    let rmsDB: Double? = rmsNorm > 1e-7 ? ((20.0 * log10(rmsNorm)) * 10.0).rounded() / 10.0 : nil
    return AudioLevelMetrics(peakDB: peakDB, rmsDB: rmsDB)
}

public struct RecordingResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let path: String
    public let durationSec: Double
    public let sampleRate: Int
    public let channels: Int
    public let frames: Int
    public let peakDB: Double?
    public let rmsDB: Double?
    public let mutedPIDs: [Int32]
    public let droppedSamples: UInt64
    public let error: String?

    public init(
        ok: Bool,
        path: String,
        durationSec: Double,
        sampleRate: Int,
        channels: Int,
        frames: Int,
        peakDB: Double?,
        rmsDB: Double?,
        mutedPIDs: [Int32],
        droppedSamples: UInt64 = 0,
        error: String?
    ) {
        self.ok = ok
        self.path = path
        self.durationSec = durationSec
        self.sampleRate = sampleRate
        self.channels = channels
        self.frames = frames
        self.peakDB = peakDB
        self.rmsDB = rmsDB
        self.mutedPIDs = mutedPIDs
        self.droppedSamples = droppedSamples
        self.error = error
    }
}

public struct TrackedPID: Equatable, Sendable {
    public let pid: Int32
    public let startTimeSec: Int
    public let startTimeUsec: Int32

    public init(pid: Int32, startTimeSec: Int, startTimeUsec: Int32) {
        self.pid = pid
        self.startTimeSec = startTimeSec
        self.startTimeUsec = startTimeUsec
    }
}

/// Lock-free real-time audio recorder backed by a C11 SPSC ring buffer.
/// `consume(...)` is wait-free and performs zero heap allocations or locks on the CoreAudio RT thread.
public final class AudioRecorder: @unchecked Sendable {
    private static let ringCapacitySamples: Int = 1 << 19 // 524,288 Int16 samples (~5.4s @ 48kHz stereo)
    private static let drainChunkSamples: Int = 16384

    private let ring: UnsafeMutablePointer<aa_spsc_ring>
    private let metaLock = OSAllocatedUnfairLock()
    private let writeQueue = DispatchQueue(label: "com.deeflect.agent-audio.wav-writer", qos: .utility)

    // Metadata guarded by metaLock (never touched on RT audio thread).
    private var active = false
    private var generation: UInt64 = 0
    private var outputURL: URL?
    private var seenPIDs: Set<Int32> = []
    private var targetPID: TrackedPID?
    private var defaultSampleRate: Int = 48_000
    private var defaultChannels: Int = 2

    // Writer-only state (accessed strictly on writeQueue).
    private var writerFH: FileHandle?
    private var drainTimer: DispatchSourceTimer?
    private var drainScratch: [Int16]
    private var writtenBytes: UInt64 = 0
    private var peakInt16: Int32 = 0
    private var sumSquaresNorm: Double = 0
    private var totalSamplesWritten: UInt64 = 0
    private var writeError: String?
    private var hitRIFFLimit = false

    public init() {
        guard let r = aa_ring_create(Self.ringCapacitySamples) else {
            fatalError("Failed to allocate audio ring buffer")
        }
        self.ring = r
        self.drainScratch = [Int16](repeating: 0, count: Self.drainChunkSamples)
    }

    deinit {
        drainTimer?.cancel()
        drainTimer = nil
        aa_ring_set_active(ring, false)
        try? writerFH?.close()
        writerFH = nil
        aa_ring_destroy(ring)
    }

    public var isRecording: Bool {
        metaLock.withLock { active }
    }

    public var recordingTarget: TrackedPID? {
        metaLock.withLock { active ? targetPID : nil }
    }

    public func noteMutedPIDs(_ pids: [Int32]) {
        metaLock.withLock {
            guard active else { return }
            for p in pids { seenPIDs.insert(p) }
        }
    }

    @discardableResult
    public func start(
        path: String,
        sampleRate: Int,
        channels: Int,
        target: TrackedPID?
    ) throws -> UInt64 {
        let url = URL(fileURLWithPath: path)
        let initSR = sampleRate > 0 ? sampleRate : 48_000
        let initCh = channels > 0 ? channels : 2

        return try writeQueue.sync {
            let alreadyActive = metaLock.withLock { self.active }
            if alreadyActive {
                throw WAVError.alreadyRecording
            }

            let header = try makeWAVHeader(dataBytes: 0, sampleRate: initSR, channels: initCh)

            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                let err = String(cString: strerror(errno))
                throw WAVError.openFailed("Cannot open output WAV at \(path): \(err)")
            }

            let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try fh.write(contentsOf: header)
            } catch {
                try? fh.close()
                throw error
            }

            self.drainTimer?.cancel()
            self.drainTimer = nil
            self.writerFH = fh
            self.writtenBytes = 0
            self.peakInt16 = 0
            self.sumSquaresNorm = 0
            self.totalSamplesWritten = 0
            self.writeError = nil
            self.hitRIFFLimit = false

            let gen: UInt64 = metaLock.withLock {
                self.generation &+= 1
                self.active = true
                self.outputURL = url
                self.seenPIDs = []
                self.targetPID = target
                self.defaultSampleRate = initSR
                self.defaultChannels = initCh
                return self.generation
            }

            aa_ring_reset(self.ring, true)

            let t = DispatchSource.makeTimerSource(queue: self.writeQueue)
            t.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
            t.setEventHandler { [weak self] in
                self?.drainRingLockedOnWriteQueue()
            }
            t.resume()
            self.drainTimer = t

            return gen
        }
    }

    /// Real-time CoreAudio IOProc entry point: wait-free, zero heap allocations, zero locks.
    public func consume(bufferList: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription) {
        guard aa_ring_try_enter_producer(ring) else { return }
        defer { aa_ring_leave_producer(ring) }

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        guard isFloat, format.mBitsPerChannel == 32 else { return }

        let sr = Int(format.mSampleRate.rounded())
        let chCount = Int(format.mChannelsPerFrame)
        guard sr > 0, chCount > 0, chCount <= 64 else { return }

        guard aa_ring_check_or_set_format(ring, Int32(sr), Int32(chCount)) else {
            return
        }

        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard !abl.isEmpty else { return }

        let isNonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        if isNonInterleaved {
            let activeChannels = min(chCount, abl.count)
            guard activeChannels > 0 else { return }

            var minFrames = Int.max
            for c in 0..<activeChannels {
                let f = Int(abl[c].mDataByteSize) / MemoryLayout<Float>.size
                if f < minFrames { minFrames = f }
            }
            guard minFrames > 0, minFrames != Int.max else { return }

            withUnsafeTemporaryAllocation(of: UnsafePointer<Float>?.self, capacity: activeChannels) { ptrBuf in
                for c in 0..<activeChannels {
                    ptrBuf[c] = abl[c].mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
                }
                _ = aa_ring_push_float32_noninterleaved(
                    ring,
                    UnsafePointer(ptrBuf.baseAddress),
                    activeChannels,
                    minFrames,
                    chCount
                )
            }
        } else {
            let buf = abl[0]
            guard let raw = buf.mData else { return }
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = totalFloats / chCount
            guard frameCount > 0 else { return }
            let ptr = raw.assumingMemoryBound(to: Float.self)
            _ = aa_ring_push_float32_interleaved(ring, ptr, frameCount, chCount)
        }
    }

    private func drainRingLockedOnWriteQueue() {
        guard let fh = writerFH else { return }

        while true {
            let popped: Int = drainScratch.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return 0 }
                return aa_ring_pop_pcm16(ring, base, buf.count)
            }
            if popped == 0 { break }
            if writeError != nil || hitRIFFLimit { continue }

            let ch = max(1, Int(aa_ring_channels(ring)))
            let frameBytes = UInt64(ch * 2)
            let alignedLimit = (maxWAVDataBytes / frameBytes) * frameBytes

            let bytesNeeded = UInt64(popped) * 2
            var samplesToWrite = popped
            if writtenBytes + bytesNeeded > alignedLimit {
                let remainingBytes = alignedLimit > writtenBytes ? alignedLimit - writtenBytes : 0
                let remainingFrames = remainingBytes / frameBytes
                samplesToWrite = Int(remainingFrames) * ch
                hitRIFFLimit = true
            }
            guard samplesToWrite > 0 else { continue }

            for i in 0..<samplesToWrite {
                let s = Int32(drainScratch[i])
                let absS = s < 0 ? -s : s
                if absS > peakInt16 { peakInt16 = absS }
                let norm = Double(s) / 32767.0
                sumSquaresNorm += norm * norm
            }

            let byteCount = samplesToWrite * MemoryLayout<Int16>.size
            let data = drainScratch.withUnsafeBufferPointer { buf -> Data in
                Data(bytes: buf.baseAddress!, count: byteCount)
            }
            do {
                try fh.write(contentsOf: data)
                writtenBytes += UInt64(byteCount)
                totalSamplesWritten += UInt64(samplesToWrite)
            } catch {
                writeError = "WAV write failed: \(error.localizedDescription)"
            }
        }
    }

    /// Stops recording, drains any buffered samples, finalizes the WAV header, and closes the file.
    /// If `expectedGeneration` is provided and does not match the current recording, returns nil without stopping.
    public func stop(expectedGeneration: UInt64? = nil) -> RecordingResult? {
        writeQueue.sync {
            let state = metaLock.withLock { () -> (matches: Bool, wasActive: Bool, defaultSR: Int, defaultCh: Int) in
                if let exp = expectedGeneration, (!active || generation != exp) {
                    return (false, active, defaultSampleRate, defaultChannels)
                }
                return (true, active, defaultSampleRate, defaultChannels)
            }

            guard state.matches else { return nil }

            guard state.wasActive else {
                return RecordingResult(
                    ok: false,
                    path: "",
                    durationSec: 0,
                    sampleRate: 48_000,
                    channels: 2,
                    frames: 0,
                    peakDB: nil,
                    rmsDB: nil,
                    mutedPIDs: [],
                    droppedSamples: 0,
                    error: "No active recording"
                )
            }

            self.drainTimer?.cancel()
            self.drainTimer = nil

            aa_ring_set_active(self.ring, false)
            self.drainRingLockedOnWriteQueue()

            let ringSR = Int(aa_ring_sample_rate(self.ring))
            let ringCh = Int(aa_ring_channels(self.ring))
            let finalSR = ringSR > 0 ? ringSR : state.defaultSR
            let finalCh = ringCh > 0 ? ringCh : state.defaultCh
            let dropped = aa_ring_dropped_samples(self.ring)

            if let fh = self.writerFH {
                self.writerFH = nil
                do {
                    let headerBytes = UInt32(min(maxWAVDataBytes, self.writtenBytes))
                    let header = try makeWAVHeader(dataBytes: headerBytes, sampleRate: finalSR, channels: finalCh)
                    try fh.seek(toOffset: 0)
                    try fh.write(contentsOf: header)
                    try fh.synchronize()
                    try fh.close()
                } catch {
                    if self.writeError == nil {
                        self.writeError = "WAV finalize failed: \(error.localizedDescription)"
                    }
                    try? fh.close()
                }
            }

            let meta = metaLock.withLock { () -> (URL?, [Int32]) in
                let res = (outputURL, Array(seenPIDs).sorted())
                active = false
                outputURL = nil
                targetPID = nil
                seenPIDs.removeAll()
                return res
            }

            let finalBytes = self.writtenBytes
            let finalPeak = self.peakInt16
            let finalSumSq = self.sumSquaresNorm
            let finalSamples = self.totalSamplesWritten

            let finalError: String?
            if let err = self.writeError {
                finalError = err
            } else if aa_ring_format_changed(self.ring) {
                finalError = "Audio stream format changed mid-recording; remaining samples were dropped"
            } else if self.hitRIFFLimit {
                finalError = "WAV reached 4 GiB RIFF size limit and was truncated cleanly"
            } else {
                finalError = nil
            }

            guard let url = meta.0 else {
                return RecordingResult(
                    ok: false,
                    path: "",
                    durationSec: 0,
                    sampleRate: 48_000,
                    channels: 2,
                    frames: 0,
                    peakDB: nil,
                    rmsDB: nil,
                    mutedPIDs: [],
                    droppedSamples: 0,
                    error: "No active recording"
                )
            }

            let frames = finalCh > 0 ? Int(finalBytes / UInt64(finalCh * 2)) : 0
            let dur = finalSR > 0 ? Double(frames) / Double(finalSR) : 0
            let levels = computeAudioLevels(
                peakInt16: finalPeak,
                sumSquaresNormalized: finalSumSq,
                sampleCount: finalSamples
            )

            return RecordingResult(
                ok: finalError == nil,
                path: url.path,
                durationSec: (dur * 100.0).rounded() / 100.0,
                sampleRate: finalSR,
                channels: finalCh,
                frames: frames,
                peakDB: levels.peakDB,
                rmsDB: levels.rmsDB,
                mutedPIDs: meta.1,
                droppedSamples: dropped,
                error: finalError
            )
        }
    }
}
