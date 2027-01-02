import AgentAudioCore
import CoreAudio
import Darwin
import Foundation

// MARK: - Process Inspection (Cached argmax, Reused Scratch Buffer, Bounded Ancestor Walk)

final class ProcessInspector {
    private static let cachedArgMax: Int = {
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        if sysctl(&mib, 2, &argmax, &size, nil, 0) == 0, argmax > 0 {
            return Int(argmax)
        }
        return 1_048_576
    }()

    private var procArgsScratch: [UInt8] = []
    private let patternCache = PatternFileCache()

    init() {}

    func processPath(pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0, Int(len) < buf.count else { return "" }
        return String(cString: buf)
    }

    func processInfo(pid: pid_t) -> (ppid: pid_t, tracked: TrackedPID)? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let res = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard res == 0, size >= MemoryLayout<kinfo_proc>.size else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let tracked = TrackedPID(
            pid: pid,
            startTimeSec: start.tv_sec,
            startTimeUsec: start.tv_usec
        )
        return (info.kp_eproc.e_ppid, tracked)
    }

    func isTrackedProcessAlive(_ tracked: TrackedPID) -> Bool {
        guard let current = processInfo(pid: tracked.pid)?.tracked else { return false }
        return current == tracked
    }

    func processArgs(pid: pid_t) -> [String] {
        if procArgsScratch.isEmpty {
            procArgsScratch = [UInt8](repeating: 0, count: Self.cachedArgMax)
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = procArgsScratch.count
        let res = procArgsScratch.withUnsafeMutableBytes { raw -> Int32 in
            sysctl(&mib, 3, raw.baseAddress, &size, nil, 0)
        }
        guard res == 0, size > MemoryLayout<Int32>.size else { return [] }
        let actualSize = min(size, procArgsScratch.count)
        return procArgsScratch.withUnsafeBufferPointer { buf in
            let slice = UnsafeBufferPointer(rebasing: buf[0..<actualSize])
            return parseProcArgs2(slice)
        }
    }

    private func fetchProcessSnapshot(pid: pid_t) -> CachedProcessInfo {
        guard let info = processInfo(pid: pid) else {
            return CachedProcessInfo(ppid: 0, path: "", args: [])
        }
        return CachedProcessInfo(
            ppid: info.ppid,
            path: processPath(pid: pid),
            args: processArgs(pid: pid)
        )
    }

    /// Walks `[self, parent, grandparent, ...]` up to `maxDepth`, cycle-safe, stopping at PID <= 1.
    func ancestorChain(
        of pid: pid_t,
        maxDepth: Int = 8,
        cache: inout [pid_t: CachedProcessInfo]
    ) -> (ppid: pid_t, chain: [ProcessNode]) {
        resolveAncestorChain(
            of: pid,
            maxDepth: maxDepth,
            cache: &cache,
            fetch: { self.fetchProcessSnapshot(pid: $0) }
        )
    }

    func ancestorChain(of pid: pid_t, maxDepth: Int = 8) -> (ppid: pid_t, chain: [ProcessNode]) {
        var cache: [pid_t: CachedProcessInfo] = [:]
        return ancestorChain(of: pid, maxDepth: maxDepth, cache: &cache)
    }

    func loadExtraPatterns(from url: URL) -> [PatternRule] {
        patternCache.load(from: url)
    }

    func listAllClients(
        extraPatterns: [PatternRule],
        explicitPIDs: Set<Int32>
    ) -> [AudioClientInfo] {
        let myPID = getpid()
        let objects = getCoreAudioProcessObjects()
        guard !objects.isEmpty else { return [] }

        var pidCache: [pid_t: CachedProcessInfo] = [:]
        pidCache.reserveCapacity(objects.count * 4)

        return objects.compactMap { obj in
            let pid = getProcessPID(obj)
            guard pid > 0, pid != myPID else { return nil }

            let (ppid, chain) = ancestorChain(of: pid, cache: &pidCache)
            let selfPath = chain.first?.path ?? ""
            let selfArgs = chain.first?.args ?? []
            let classification = classifyAgentProcess(
                chain: chain,
                extraPatterns: extraPatterns,
                explicitPIDs: explicitPIDs
            )

            return AudioClientInfo(
                objectID: obj,
                pid: pid,
                ppid: ppid,
                runningOutput: getProcessIsRunningOutput(obj),
                bundleID: getProcessBundleID(obj),
                path: selfPath,
                commandLine: selfArgs.joined(separator: " "),
                matchReason: classification.reason,
                persistent: classification.persistent
            )
        }
    }
}

// MARK: - CoreAudio Process Query Helpers

func getCoreAudioProcessObjects() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
          size > 0
    else { return [] }
    let capacity = Int(size) / MemoryLayout<AudioObjectID>.size
    var objs = [AudioObjectID](repeating: 0, count: capacity)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &objs) == noErr
    else { return [] }
    let actualCount = min(capacity, Int(size) / MemoryLayout<AudioObjectID>.size)
    return Array(objs.prefix(actualCount)).filter { $0 != kAudioObjectUnknown }
}

func getProcessPID(_ obj: AudioObjectID) -> pid_t {
    var pid: pid_t = 0
    var size = UInt32(MemoryLayout<pid_t>.size)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyPID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid)
    return pid
}

func getProcessIsRunningOutput(_ obj: AudioObjectID) -> Bool {
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyIsRunningOutput,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let st = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &running)
    return st == noErr && running != 0
}

func getProcessBundleID(_ obj: AudioObjectID) -> String {
    var cfStr: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyBundleID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let st = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cfStr)
    guard st == noErr, let cf = cfStr else { return "" }
    return cf.takeRetainedValue() as String
}
