import AgentAudioCore
import CRingBuffer
import Darwin
import Foundation
import os
import XCTest

final class DekkerAndProtocolTests: XCTestCase {

    // MARK: - ARM64 Dekker Fence: SPSC Producer vs Reset/Deactivate

    func testDekkerProducerResetMutualExclusionUnderContention() {
        guard let ring = aa_ring_create(4096) else {
            XCTFail("Failed to allocate ring buffer")
            return
        }
        defer { aa_ring_destroy(ring) }

        let stopFlag = OSAllocatedUnfairLock(initialState: false)
        let enteredCount = OSAllocatedUnfairLock(initialState: 0)
        let producerDone = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInteractive).async {
            var localEnters = 0
            let chunk: [Int16] = Array(repeating: 1234, count: 16)
            while !stopFlag.withLock({ $0 }) {
                if aa_ring_try_enter_producer(ring) {
                    chunk.withUnsafeBufferPointer { buf in
                        _ = aa_ring_push_pcm16(ring, buf.baseAddress, buf.count)
                    }
                    aa_ring_leave_producer(ring)
                    localEnters += 1
                }
            }
            let finalEnters = localEnters
            enteredCount.withLock { $0 = finalEnters }
            producerDone.signal()
        }

        var drainBuf = [Int16](repeating: 0, count: 4096)
        var violationAfterReset = 0
        var violationAfterDeactivate = 0

        for _ in 0..<4000 {
            // 1. Reset with active = false: Dekker fence must guarantee no producer
            //    is inside or enters after aa_ring_reset returns.
            aa_ring_reset(ring, false)
            if aa_ring_is_active(ring) {
                violationAfterReset += 1
            }
            sched_yield()
            let poppedAfterReset = drainBuf.withUnsafeMutableBufferPointer { buf in
                aa_ring_pop_pcm16(ring, buf.baseAddress, buf.count)
            }
            if poppedAfterReset != 0 || aa_ring_dropped_samples(ring) != 0 {
                violationAfterReset += 1
                break
            }

            // 2. Enable briefly so producer contends with deactivate/reset.
            aa_ring_set_active(ring, true)
            sched_yield()

            // 3. Deactivate: once aa_ring_set_active(false) returns, draining the ring
            //    must leave it permanently empty until re-enabled.
            aa_ring_set_active(ring, false)
            while true {
                let n = drainBuf.withUnsafeMutableBufferPointer { buf in
                    aa_ring_pop_pcm16(ring, buf.baseAddress, buf.count)
                }
                if n == 0 { break }
            }
            sched_yield()
            let latePop = drainBuf.withUnsafeMutableBufferPointer { buf in
                aa_ring_pop_pcm16(ring, buf.baseAddress, buf.count)
            }
            if latePop != 0 {
                violationAfterDeactivate += 1
                break
            }
        }

        stopFlag.withLock { $0 = true }
        XCTAssertEqual(producerDone.wait(timeout: .now() + .seconds(5)), .success)

        XCTAssertEqual(violationAfterReset, 0, "Producer wrote samples after aa_ring_reset(false) returned")
        XCTAssertEqual(violationAfterDeactivate, 0, "Producer wrote samples after aa_ring_set_active(false) returned")
        XCTAssertGreaterThan(enteredCount.withLock({ $0 }), 0, "Producer thread should have contended with reset loop")
    }

    // MARK: - Long AGENT_AUDIO_STATE_DIR Fallback Socket Path

    func testFallbackSocketPathDeterministicAndUniqueForLongStateDirs() {
        let longPrefix = "/tmp/" + String(repeating: "a", count: 95)
        let dirA = longPrefix + "/dir-A"
        let dirB = longPrefix + "/dir-B"

        let pathsA1 = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": dirA])
        let pathsA2 = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": dirA])
        let pathsATrailingSlash = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": dirA + "/"])
        let pathsADotDot = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": dirA + "/nested/.."])
        let pathsB = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": dirB])

        let legacyShared = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("agent-audio.sock").path

        // Deterministic across identical and canonically equivalent paths.
        XCTAssertEqual(pathsA1.socketPath, pathsA2.socketPath)
        XCTAssertEqual(pathsA1.socketPath, pathsATrailingSlash.socketPath)
        XCTAssertEqual(pathsA1.socketPath, pathsADotDot.socketPath)

        // Distinct per distinct stateDir and never collides on global shared fallback.
        XCTAssertNotEqual(pathsA1.socketPath, pathsB.socketPath)
        XCTAssertNotEqual(pathsA1.socketPath, legacyShared)
        XCTAssertNotEqual(pathsB.socketPath, legacyShared)

        // Format and sun_path length guarantees: "/tmp/aa-<16 hex>.sock" (29 bytes < 40).
        let hexPattern = #"^/tmp/aa-[0-9a-f]{16}\.sock$"#
        XCTAssertNotNil(pathsA1.socketPath.range(of: hexPattern, options: .regularExpression))
        XCTAssertNotNil(pathsB.socketPath.range(of: hexPattern, options: .regularExpression))
        XCTAssertLessThan(pathsA1.socketPath.utf8.count, 40)
        XCTAssertLessThan(pathsB.socketPath.utf8.count, 40)
    }

    func testSocketPathThresholdAt103UTF8Bytes() {
        // "/agent-audio.sock" is 17 UTF-8 bytes.
        // So a stateDir of 85 bytes yields 102 bytes (keeps preferredSock),
        // and a stateDir of 86 bytes yields 103 bytes (uses hashed fallback).
        let state85 = "/tmp/" + String(repeating: "x", count: 80)
        let state86 = "/tmp/" + String(repeating: "x", count: 81)

        let p85 = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": state85])
        let p86 = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": state86])

        XCTAssertEqual(p85.socketPath, state85 + "/agent-audio.sock")
        XCTAssertEqual(p85.socketPath.utf8.count, 102)

        XCTAssertTrue(p86.socketPath.hasPrefix("/tmp/aa-"))
        XCTAssertTrue(p86.socketPath.hasSuffix(".sock"))
        XCTAssertLessThan(p86.socketPath.utf8.count, 40)

        // Multi-byte UTF-8: 30 characters * 3 bytes ("é" is 2 bytes, "あ" is 3 bytes) = 90 bytes + "/tmp/" (5) + "/agent-audio.sock" (17) = 112 bytes >= 103.
        let utf8State = "/tmp/" + String(repeating: "あ", count: 30)
        let pUTF8 = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": utf8State])
        XCTAssertTrue(pUTF8.socketPath.hasPrefix("/tmp/aa-"))
        XCTAssertLessThan(pUTF8.socketPath.utf8.count, 40)
    }

    func testFallbackSocketPathCanBindUnixSocket() {
        let syntheticLongState = "/tmp/agent-audio-bind-test-\(UUID().uuidString)-" + String(repeating: "z", count: 60)
        let paths = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": syntheticLongState])
        XCTAssertTrue(paths.socketPath.hasPrefix("/tmp/aa-"))

        unlink(paths.socketPath)
        defer { unlink(paths.socketPath) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { close(fd) } }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let copied = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { dst in
                strlcpy(dst, paths.socketPath, 104)
            }
        }
        XCTAssertLessThan(copied, 104)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRes, 0, "bind failed with errno \(errno)")
    }

    func testFallbackSocketPathStableAcrossSymlinkedAncestorBeforeAndAfterCreate() throws {
        let fm = FileManager.default
        let baseDir = fm.temporaryDirectory.appendingPathComponent("aa-symlink-test-\(UUID().uuidString)", isDirectory: true)
        let realParent = baseDir.appendingPathComponent("real-parent", isDirectory: true)
        let symParent = baseDir.appendingPathComponent("sym-parent", isDirectory: true)
        try fm.createDirectory(at: realParent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symParent, withDestinationURL: realParent)
        defer { try? fm.removeItem(at: baseDir) }

        let longNestedRel = "level-one-segment/level-two-segment/" + String(repeating: "nested-seg-", count: 6) + "state-leaf"
        let symLeaf = symParent.appendingPathComponent(longNestedRel, isDirectory: true)
        let realLeaf = realParent.appendingPathComponent(longNestedRel, isDirectory: true)

        XCTAssertGreaterThanOrEqual(
            symLeaf.appendingPathComponent("agent-audio.sock").path.utf8.count,
            103,
            "Test fixture must exceed the 103-byte sun_path threshold"
        )
        XCTAssertFalse(fm.fileExists(atPath: symLeaf.path))

        let pathsViaSymBefore = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": symLeaf.path])
        let pathsViaRealBefore = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": realLeaf.path])

        XCTAssertTrue(pathsViaSymBefore.socketPath.hasPrefix("/tmp/aa-"))
        XCTAssertEqual(
            pathsViaSymBefore.socketPath,
            pathsViaRealBefore.socketPath,
            "Symlinked ancestor must resolve identically to real ancestor before leaf exists"
        )

        try pathsViaSymBefore.ensurePrivateStateDir()
        XCTAssertTrue(fm.fileExists(atPath: symLeaf.path))

        let pathsViaSymAfter = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": symLeaf.path])
        let pathsViaRealAfter = AgentAudioPaths(environment: ["AGENT_AUDIO_STATE_DIR": realLeaf.path])

        XCTAssertEqual(
            pathsViaSymBefore.socketPath,
            pathsViaSymAfter.socketPath,
            "Fallback socketPath must be identical before and after ensurePrivateStateDir()"
        )
        XCTAssertEqual(pathsViaSymAfter.socketPath, pathsViaRealAfter.socketPath)
    }

    // MARK: - Generation-Pinned Recording Stop Contract

    func testAudioRecorderStopExpectedGenerationProtectsNewRecording() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wav1 = tmpDir.appendingPathComponent("rec1.wav").path
        let wav2 = tmpDir.appendingPathComponent("rec2.wav").path

        let recorder = AudioRecorder()
        let gen1 = try recorder.start(path: wav1, sampleRate: 48_000, channels: 2, target: nil)
        let res1 = try XCTUnwrap(recorder.stop(expectedGeneration: gen1))
        XCTAssertTrue(res1.ok)

        let gen2 = try recorder.start(path: wav2, sampleRate: 48_000, channels: 2, target: nil)
        XCTAssertNotEqual(gen1, gen2)

        // A stale stop pinned to gen1 must NOT stop gen2.
        XCTAssertNil(recorder.stop(expectedGeneration: gen1))
        XCTAssertTrue(recorder.isRecording)

        let res2 = try XCTUnwrap(recorder.stop(expectedGeneration: gen2))
        XCTAssertTrue(res2.ok)
        XCTAssertEqual(res2.path, wav2)
        XCTAssertFalse(recorder.isRecording)
    }
}
