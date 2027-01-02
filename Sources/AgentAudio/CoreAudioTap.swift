import AgentAudioCore
import CoreAudio
import Darwin
import Foundation
import os

private struct TapHandle {
    let tapID: AudioObjectID
    let tapUUID: UUID
    let aggregateDeviceID: AudioObjectID
    let ioProcID: AudioDeviceIOProcID
    let format: AudioStreamBasicDescription
    let formatListener: AudioObjectPropertyListenerBlock
}

final class AgentAudioDaemon {
    let paths: AgentAudioPaths
    var onStatusChange: ((DaemonStatus) -> Void)?

    private static let maxConcurrentClients = 16

    private struct ClientGateState {
        var started = false
        var shuttingDown = false
        var activeClients = 0
    }

    private enum RecordingState {
        case idle
        case starting
        case recording(generation: UInt64)
        case stopping(generation: UInt64)
    }

    private let queue = DispatchQueue(label: "com.deeflect.agent-audio.main")
    private let socketQueue = DispatchQueue(label: "com.deeflect.agent-audio.socket")
    private let clientQueue = DispatchQueue(label: "com.deeflect.agent-audio.clients", attributes: .concurrent)
    private let clientGate = OSAllocatedUnfairLock(initialState: ClientGateState())
    private let clientGroup = DispatchGroup()

    private let inspector = ProcessInspector()
    private let recorder = AudioRecorder()

    private var activeTap: TapHandle?
    private var tappedObjectIDs: Set<AudioObjectID> = []
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var persistentListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var persistentCooldownUntil: [AudioObjectID: Date] = [:]
    private var explicitPIDs: [Int32: TrackedPID] = [:]
    private var lastMutedClients: [AudioClientInfo] = []
    private var lastWatchedPersistent: [AudioClientInfo] = []
    private var lastError: String?
    private var lastNotifiedStatus: DaemonStatus?
    private var recordingState: RecordingState = .idle
    private var isShuttingDownOnQueue = false

    private var watchdogTimer: DispatchSourceTimer?
    private var recordAutoStopTimer: DispatchSourceTimer?
    private var acceptSource: DispatchSourceRead?
    private var lockFD: Int32 = -1

    init(paths: AgentAudioPaths = AgentAudioPaths()) {
        self.paths = paths
    }

    var isPaused: Bool {
        FileManager.default.fileExists(atPath: paths.pausedFlagURL.path)
    }

    @discardableResult
    func start() -> Bool {
        signal(SIGPIPE, SIG_IGN)
        do {
            try paths.ensurePrivateStateDir()
        } catch {
            log("Failed to create private state dir \(paths.stateDir.path): \(error.localizedDescription)")
            return false
        }

        guard acquireSingleInstanceLock() else {
            log("Another agent-audio daemon is already running (lock: \(paths.lockFileURL.path))")
            return false
        }

        clientGate.withLock { state in
            state.shuttingDown = false
        }
        queue.sync {
            self.isShuttingDownOnQueue = false
            self.recordingState = .idle
        }

        installProcessListListener()
        guard startControlSocket() else {
            clientGate.withLock { state in
                state.started = false
                state.shuttingDown = true
            }
            queue.sync {
                self.isShuttingDownOnQueue = true
                self.removeAllListeners()
                if let tap = self.activeTap {
                    self.teardownTap(tap)
                    self.activeTap = nil
                }
                self.tappedObjectIDs.removeAll()
            }
            releaseLock()
            return false
        }
        clientGate.withLock { state in
            state.started = true
        }
        queue.sync {
            if !self.isShuttingDownOnQueue {
                self.startWatchdogTimer()
            }
        }

        queue.async { [weak self] in
            self?.syncTap(reason: "startup")
        }
        log("agent-audio \(AgentAudioDefaults.version) started (pid=\(getpid()), socket=\(paths.socketPath))")
        return true
    }

    func shutdown() {
        let canShutdown = clientGate.withLock { state -> Bool in
            guard state.started, !state.shuttingDown else { return false }
            state.shuttingDown = true
            state.started = false
            return true
        }
        guard canShutdown else { return }

        // Stop accepting new control connections cleanly without EBADF spinning.
        socketQueue.sync {
            if let src = acceptSource {
                src.cancel()
                acceptSource = nil
            }
        }
        unlink(paths.socketPath)

        // Prevent queued handlers, listeners, or timers from starting recordings or recreating taps.
        queue.sync {
            self.isShuttingDownOnQueue = true
            watchdogTimer?.cancel()
            watchdogTimer = nil
            recordAutoStopTimer?.cancel()
            recordAutoStopTimer = nil
        }

        // Wait briefly for in-flight control-socket handlers and auto-stop drains to finish
        // before tearing down the tap and releasing the single-instance lock.
        if clientGroup.wait(timeout: .now() + .seconds(3)) == .timedOut {
            log("shutdown: timed out waiting for in-flight client handlers to drain")
        }

        var generationToStop: UInt64?
        queue.sync {
            if case .recording(let gen) = recordingState {
                recordingState = .stopping(generation: gen)
                generationToStop = gen
            }
            removeAllListeners()
            if let tap = activeTap {
                teardownTap(tap)
                activeTap = nil
            }
            tappedObjectIDs.removeAll()
        }

        if let gen = generationToStop {
            _ = recorder.stop(expectedGeneration: gen)
            queue.sync {
                if case .stopping(let stoppingGen) = recordingState, stoppingGen == gen {
                    recordingState = .idle
                }
            }
        }
        releaseLock()
        log("agent-audio daemon stopped")
    }

    // MARK: - Direct In-Process Controls (for Menu Bar UI)

    func currentStatus() -> DaemonStatus {
        queue.sync {
            self.syncTap(reason: "ui-status")
            return self.makeStatusLocked()
        }
    }

    func setPaused(_ paused: Bool) -> Result<Bool, Error> {
        queue.sync {
            guard !self.isShuttingDownOnQueue else {
                return .failure(NSError(
                    domain: "AgentAudio.Daemon",
                    code: Int(ECANCELED),
                    userInfo: [NSLocalizedDescriptionKey: "Daemon is shutting down"]
                ))
            }
            do {
                try paths.ensurePrivateStateDir()
                if paused {
                    try Data().write(to: paths.pausedFlagURL, options: .atomic)
                } else if FileManager.default.fileExists(atPath: paths.pausedFlagURL.path) {
                    try FileManager.default.removeItem(at: paths.pausedFlagURL)
                }
                self.syncTap(reason: paused ? "pause" : "resume")
                return .success(paused)
            } catch {
                return .failure(error)
            }
        }
    }

    func probePermission() -> SimpleResponse {
        queue.sync {
            guard !self.isShuttingDownOnQueue else {
                return SimpleResponse(ok: false, error: "Daemon is shutting down")
            }
            var myPID = getpid()
            var myObj: AudioObjectID = kAudioObjectUnknown
            var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
            var translateAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let tStatus = AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &translateAddr,
                UInt32(MemoryLayout<pid_t>.size),
                &myPID,
                &outSize,
                &myObj
            )

            // Build a private unmuted tap that never touches another user's apps.
            let desc: CATapDescription
            if tStatus == noErr, myObj != kAudioObjectUnknown {
                desc = CATapDescription(stereoMixdownOfProcesses: [myObj])
            } else {
                // Global tap excluding all current processes (exercises API without muting/capturing others).
                desc = CATapDescription(stereoGlobalTapButExcludeProcesses: getCoreAudioProcessObjects())
            }
            desc.name = "AgentAudioProbe"
            desc.isPrivate = true
            desc.muteBehavior = .unmuted

            var tid: AudioObjectID = kAudioObjectUnknown
            let st = AudioHardwareCreateProcessTap(desc, &tid)
            if st == noErr, tid != kAudioObjectUnknown {
                AudioHardwareDestroyProcessTap(tid)
                self.lastError = nil
                self.notifyStatusLocked()
                return SimpleResponse(
                    ok: true,
                    permission: "api-ready",
                    note: "CoreAudio Process Tap API succeeded. Note: macOS may still return silent zeros until System Audio Recording is approved in System Settings -> Privacy & Security."
                )
            }
            return SimpleResponse(
                ok: false,
                error: "AudioHardwareCreateProcessTap failed (OSStatus \(st))"
            )
        }
    }

    // MARK: - Single-Instance Lock

    private func acquireSingleInstanceLock() -> Bool {
        let fd = Darwin.open(paths.lockFileURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }

    private func releaseLock() {
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }

    private func log(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        fputs("[\(ts)] \(msg)\n", stderr)
        fflush(stderr)
    }

    private func makeStatusLocked() -> DaemonStatus {
        DaemonStatus(
            running: true,
            paused: isPaused,
            tapActive: activeTap != nil,
            recording: recorder.isRecording,
            lastError: lastError,
            muted: lastMutedClients,
            watchedPersistent: lastWatchedPersistent
        )
    }

    private func notifyStatusLocked() {
        guard let cb = onStatusChange else { return }
        let snap = makeStatusLocked()
        if snap == lastNotifiedStatus { return }
        lastNotifiedStatus = snap
        DispatchQueue.main.async {
            cb(snap)
        }
    }

    // MARK: - CoreAudio Listeners & Watchdog

    private func installProcessListListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.syncTap(reason: "process-list")
        }
        let st = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
        if st == noErr {
            processListListener = block
        } else {
            log("Failed to install process list listener (OSStatus \(st))")
        }
    }

    private func ensurePersistentListener(for obj: AudioObjectID) {
        guard persistentListeners[obj] == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.syncTap(reason: "running-output-\(obj)")
        }
        let st = AudioObjectAddPropertyListenerBlock(obj, &addr, queue, block)
        if st == noErr {
            persistentListeners[obj] = block
        }
    }

    private func removeStalePersistentListeners(liveObjSet: Set<AudioObjectID>) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for (obj, block) in persistentListeners where !liveObjSet.contains(obj) {
            _ = AudioObjectRemovePropertyListenerBlock(obj, &addr, queue, block)
            persistentListeners.removeValue(forKey: obj)
        }
    }

    private func removeAllListeners() {
        if let block = processListListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                queue,
                block
            )
            processListListener = nil
        }
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for (obj, block) in persistentListeners {
            _ = AudioObjectRemovePropertyListenerBlock(obj, &runAddr, queue, block)
        }
        persistentListeners.removeAll()
    }

    private func startWatchdogTimer() {
        let interval = AgentAudioDefaults.watchdogIntervalSeconds
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in
            self?.syncTap(reason: "tick")
        }
        t.resume()
        watchdogTimer = t
    }

    private func pruneDeadExplicitPIDsLocked() -> Set<Int32> {
        for (pid, tracked) in explicitPIDs {
            if !inspector.isTrackedProcessAlive(tracked) {
                explicitPIDs.removeValue(forKey: pid)
            }
        }
        var targetPIDs = Set(explicitPIDs.keys)
        if let recTarget = recorder.recordingTarget, inspector.isTrackedProcessAlive(recTarget) {
            targetPIDs.insert(recTarget.pid)
        }
        return targetPIDs
    }

    // MARK: - CoreAudio Tap Sync

    private func syncTap(reason: String, forceRecreate: Bool = false) {
        guard !isShuttingDownOnQueue else { return }
        let paused = isPaused
        let extra = inspector.loadExtraPatterns(from: paths.patternsFileURL)
        let targetPIDs = pruneDeadExplicitPIDsLocked()

        let clients = inspector.listAllClients(extraPatterns: extra, explicitPIDs: targetPIDs)
        let liveObjSet = Set(clients.map { $0.objectID })
        removeStalePersistentListeners(liveObjSet: liveObjSet)
        persistentCooldownUntil = persistentCooldownUntil.filter { liveObjSet.contains($0.key) }

        if paused && !recorder.isRecording {
            lastMutedClients = []
            lastWatchedPersistent = []
            if let tap = activeTap {
                teardownTap(tap)
                activeTap = nil
                tappedObjectIDs.removeAll()
                log("paused: tore down tap")
            }
            notifyStatusLocked()
            return
        }

        let now = Date()
        var shouldTap: [AudioClientInfo] = []
        var watched: [AudioClientInfo] = []

        for c in clients {
            guard c.matchReason != nil else { continue }
            if c.persistent {
                ensurePersistentListener(for: c.objectID)
                watched.append(c)
                if c.runningOutput {
                    persistentCooldownUntil[c.objectID] = now.addingTimeInterval(5.0)
                    shouldTap.append(c)
                } else if recorder.isRecording {
                    shouldTap.append(c)
                } else if let until = persistentCooldownUntil[c.objectID], until > now {
                    shouldTap.append(c)
                }
            } else {
                // Ephemeral agent browser — tap immediately for zero bleed.
                shouldTap.append(c)
            }
        }

        lastMutedClients = shouldTap
        lastWatchedPersistent = watched

        let desiredIDs = Set(shouldTap.map { $0.objectID })

        if desiredIDs.isEmpty {
            if let tap = activeTap {
                teardownTap(tap)
                activeTap = nil
                tappedObjectIDs.removeAll()
                log("idle (\(reason)): released tap")
            }
            notifyStatusLocked()
            return
        }

        if !forceRecreate && desiredIDs == tappedObjectIDs {
            if activeTap == nil {
                if let newTap = createTap(for: desiredIDs, clients: shouldTap) {
                    activeTap = newTap
                    tappedObjectIDs = desiredIDs
                }
            }
            if activeTap != nil {
                recorder.noteMutedPIDs(shouldTap.map { $0.pid })
            }
            notifyStatusLocked()
            return
        }

        // Try in-place tap description update (preserving existing tap UUID) for glitch-free transitions.
        if !forceRecreate, let tap = activeTap, updateTapProcesses(tap: tap, objectIDs: desiredIDs) {
            tappedObjectIDs = desiredIDs
            lastError = nil
            recorder.noteMutedPIDs(shouldTap.map { $0.pid })
            log("updated tap (\(reason)): muting \(describe(shouldTap))")
            notifyStatusLocked()
            return
        }

        // Zero-bleed, single-producer recreate: build new tap + aggregate device first,
        // stop old IOProc before starting new IOProc (preserving mute with zero concurrent SPSC writes),
        // then destroy the old tap & aggregate device.
        let oldTap = activeTap
        if let newTap = createTap(for: desiredIDs, clients: shouldTap, replacing: oldTap) {
            activeTap = newTap
            tappedObjectIDs = desiredIDs
            recorder.noteMutedPIDs(shouldTap.map { $0.pid })
            if let oldTap {
                destroyTapObjects(oldTap, ioAlreadyStopped: true)
            }
        }
        notifyStatusLocked()
    }

    private func describe(_ clients: [AudioClientInfo]) -> String {
        clients.map { "\($0.pid)(\($0.matchReason ?? "?"))" }.joined(separator: ", ")
    }

    private func updateTapProcesses(tap: TapHandle, objectIDs: Set<AudioObjectID>) -> Bool {
        let desc = CATapDescription(stereoMixdownOfProcesses: Array(objectIDs))
        desc.name = "AgentAudio"
        desc.uuid = tap.tapUUID
        desc.isPrivate = true
        desc.muteBehavior = .muted

        var unmanagedDesc: Unmanaged<CATapDescription>? = Unmanaged.passRetained(desc)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyDescription,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let st = AudioObjectSetPropertyData(
            tap.tapID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size),
            &unmanagedDesc
        )
        unmanagedDesc?.release()
        return st == noErr
    }

    private func createTap(
        for objectIDs: Set<AudioObjectID>,
        clients: [AudioClientInfo],
        replacing oldTap: TapHandle? = nil
    ) -> TapHandle? {
        let tapUUID = UUID()
        let desc = CATapDescription(stereoMixdownOfProcesses: Array(objectIDs))
        desc.name = "AgentAudio"
        desc.uuid = tapUUID
        desc.isPrivate = true
        // Private taps are destroyed automatically by coreaudiod on process exit,
        // so `.muted` avoids the first-playback bleed window of `.mutedWhenTapped`.
        desc.muteBehavior = .muted

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            let errMsg = "AudioHardwareCreateProcessTap failed (OSStatus \(tapStatus))"
            if lastError != errMsg {
                log(errMsg)
                lastError = errMsg
            }
            return nil
        }

        // Read tap UID.
        var uidCF: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let uidStatus = AudioObjectGetPropertyData(newTapID, &uidAddr, 0, nil, &uidSize, &uidCF)
        guard uidStatus == noErr, let tapUID = uidCF?.takeRetainedValue() as String? else {
            AudioHardwareDestroyProcessTap(newTapID)
            lastError = "Failed to read tap UID (OSStatus \(uidStatus))"
            log(lastError!)
            return nil
        }

        // Read & verify tap stream format.
        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(newTapID, &fmtAddr, 0, nil, &asbdSize, &asbd)
        guard fmtStatus == noErr,
              asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0,
              asbd.mChannelsPerFrame <= 64,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              asbd.mBitsPerChannel == 32
        else {
            AudioHardwareDestroyProcessTap(newTapID)
            lastError = "Unsupported or unreadable tap format (OSStatus \(fmtStatus), sr=\(asbd.mSampleRate), ch=\(asbd.mChannelsPerFrame), bits=\(asbd.mBitsPerChannel))"
            log(lastError!)
            return nil
        }

        let aggUID = "\(AgentAudioDefaults.bundleID).agg.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "AgentAudio",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapUID,
                    kAudioSubTapDriftCompensationKey as String: true,
                ]
            ],
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTapID)
            lastError = "AudioHardwareCreateAggregateDevice failed (OSStatus \(aggStatus))"
            log(lastError!)
            return nil
        }

        var newProcID: AudioDeviceIOProcID?
        let rec = self.recorder
        let capturedASBD = asbd
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggID, nil) { _, inInputData, _, _, _ in
            rec.consume(bufferList: inInputData, format: capturedASBD)
        }
        guard ioStatus == noErr, let procID = newProcID else {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            lastError = "AudioDeviceCreateIOProcIDWithBlock failed (OSStatus \(ioStatus))"
            log(lastError!)
            return nil
        }

        // Stop previous IOProc before starting the new one so only one RT producer writes to the SPSC ring.
        // The old tap remains muted until destroyed after AudioDeviceStart succeeds.
        if let oldTap {
            let stopSt = AudioDeviceStop(oldTap.aggregateDeviceID, oldTap.ioProcID)
            if stopSt != noErr { log("AudioDeviceStop warning during replace (OSStatus \(stopSt))") }
        }

        let startStatus = AudioDeviceStart(newAggID, procID)
        guard startStatus == noErr else {
            if let oldTap {
                _ = AudioDeviceStart(oldTap.aggregateDeviceID, oldTap.ioProcID)
            }
            AudioDeviceDestroyIOProcID(newAggID, procID)
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            lastError = "AudioDeviceStart failed (OSStatus \(startStatus))"
            log(lastError!)
            return nil
        }

        // Recreate tap cleanly if the system output sample rate / channel count changes.
        let formatListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.syncTap(reason: "tap-format-changed", forceRecreate: true)
        }
        _ = AudioObjectAddPropertyListenerBlock(newTapID, &fmtAddr, queue, formatListener)

        self.lastError = nil
        log("tap active (\(Int(asbd.mSampleRate))Hz \(asbd.mChannelsPerFrame)ch): muting \(describe(clients))")

        return TapHandle(
            tapID: newTapID,
            tapUUID: tapUUID,
            aggregateDeviceID: newAggID,
            ioProcID: procID,
            format: asbd,
            formatListener: formatListener
        )
    }

    private func teardownTap(_ tap: TapHandle) {
        destroyTapObjects(tap, ioAlreadyStopped: false)
    }

    private func destroyTapObjects(_ tap: TapHandle, ioAlreadyStopped: Bool) {
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(tap.tapID, &fmtAddr, queue, tap.formatListener)

        if !ioAlreadyStopped {
            let stopSt = AudioDeviceStop(tap.aggregateDeviceID, tap.ioProcID)
            if stopSt != noErr { log("AudioDeviceStop warning (OSStatus \(stopSt))") }
        }

        let destroyIOSt = AudioDeviceDestroyIOProcID(tap.aggregateDeviceID, tap.ioProcID)
        if destroyIOSt != noErr { log("AudioDeviceDestroyIOProcID warning (OSStatus \(destroyIOSt))") }

        let destroyAggSt = AudioHardwareDestroyAggregateDevice(tap.aggregateDeviceID)
        if destroyAggSt != noErr { log("AudioHardwareDestroyAggregateDevice warning (OSStatus \(destroyAggSt))") }

        let destroyTapSt = AudioHardwareDestroyProcessTap(tap.tapID)
        if destroyTapSt != noErr { log("AudioHardwareDestroyProcessTap warning (OSStatus \(destroyTapSt))") }
    }

    // MARK: - Unix Domain Control Socket (DispatchSourceRead, Private 0o700 Dir)

    private func startControlSocket() -> Bool {
        let sockPath = paths.socketPath
        guard sockPath.utf8.count < 103 else {
            log("Socket path exceeds 103-byte Unix socket limit: \(sockPath)")
            return false
        }

        unlink(sockPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("Failed to create control socket: \(String(cString: strerror(errno)))")
            return false
        }

        // Non-blocking listen socket so DispatchSourceRead never blocks or spins on shutdown.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let copied = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { dst in
                strlcpy(dst, sockPath, 104)
            }
        }
        guard copied < 104 else {
            close(fd)
            log("Socket path truncated during bind")
            return false
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            log("Failed to bind \(sockPath): \(err)")
            return false
        }
        guard chmod(sockPath, 0o600) == 0, listen(fd, 16) == 0 else {
            let err = String(cString: strerror(errno))
            close(fd)
            unlink(sockPath)
            log("Failed to chmod/listen on \(sockPath): \(err)")
            return false
        }

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: socketQueue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                let clientFD = accept(fd, nil, nil)
                if clientFD < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    if errno == EINTR { continue }
                    break
                }

                enum AcceptDecision {
                    case accepted
                    case overloaded
                    case shuttingDown
                }
                let decision: AcceptDecision = self.clientGate.withLock { state in
                    if state.shuttingDown {
                        return .shuttingDown
                    }
                    if state.activeClients >= Self.maxConcurrentClients {
                        return .overloaded
                    }
                    state.activeClients += 1
                    self.clientGroup.enter()
                    return .accepted
                }

                guard case .accepted = decision else {
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    let errText = decision == .shuttingDown
                        ? "Daemon is shutting down"
                        : "Too many concurrent control connections"
                    let payload = Data("{\"error\":\"\(errText)\",\"ok\":false}\n".utf8)
                    _ = payload.withUnsafeBytes { raw in
                        raw.baseAddress.map { Darwin.send(clientFD, $0, raw.count, MSG_DONTWAIT) }
                    }
                    close(clientFD)
                    continue
                }

                let cFlags = fcntl(clientFD, F_GETFL, 0)
                if cFlags >= 0 {
                    _ = fcntl(clientFD, F_SETFL, cFlags & ~O_NONBLOCK)
                }
                SocketIO.configureTimeouts(fd: clientFD, seconds: 5)
                self.clientQueue.async {
                    defer {
                        self.clientGate.withLock { $0.activeClients -= 1 }
                        self.clientGroup.leave()
                    }
                    self.handleClient(fd: clientFD)
                }
            }
        }
        src.setCancelHandler {
            close(fd)
        }
        src.resume()
        acceptSource = src
        return true
    }

    private func armRecordAutoStopLocked(seconds: Double, generation: UInt64) {
        recordAutoStopTimer?.cancel()
        let clamped = min(max(seconds, AgentAudioDefaults.minRecordingSeconds), AgentAudioDefaults.maxRecordingSeconds)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + clamped)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.recordAutoStopTimer?.cancel()
            self.recordAutoStopTimer = nil
            guard !self.isShuttingDownOnQueue,
                  case .recording(let activeGen) = self.recordingState,
                  activeGen == generation
            else {
                return
            }
            let entered = self.clientGate.withLock { state -> Bool in
                guard !state.shuttingDown else { return false }
                self.clientGroup.enter()
                return true
            }
            guard entered else { return }

            self.recordingState = .stopping(generation: generation)
            self.log("record auto-stop triggered after \(clamped)s (gen=\(generation))")
            DispatchQueue.global(qos: .utility).async {
                defer { self.clientGroup.leave() }
                let stopped = self.recorder.stop(expectedGeneration: generation) != nil
                self.queue.sync {
                    if case .stopping(let stoppingGen) = self.recordingState, stoppingGen == generation {
                        self.recordingState = .idle
                    }
                    if stopped && !self.isShuttingDownOnQueue {
                        self.syncTap(reason: "record-auto-stop")
                    }
                }
            }
        }
        t.resume()
        recordAutoStopTimer = t
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        guard let rawLine = SocketIO.readLine(fd: fd), !rawLine.isEmpty else { return }

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]

        func reply<T: Encodable>(_ value: T) {
            var data = (try? enc.encode(value)) ?? Data("{\"ok\":false,\"error\":\"encode failed\"}".utf8)
            data.append(0x0A)
            _ = SocketIO.writeAll(fd: fd, data: data)
        }

        guard let req = try? JSONDecoder().decode(ControlRequest.self, from: rawLine) else {
            reply(SimpleResponse(ok: false, error: "Malformed JSON request"))
            return
        }

        if clientGate.withLock({ $0.shuttingDown }) {
            reply(SimpleResponse(ok: false, error: "Daemon is shutting down"))
            return
        }

        switch req.command {
        case "status":
            let st: DaemonStatus = queue.sync {
                self.syncTap(reason: "status")
                return self.makeStatusLocked()
            }
            reply(st)

        case "list":
            let clients: [AudioClientInfo] = queue.sync {
                let extra = self.inspector.loadExtraPatterns(from: self.paths.patternsFileURL)
                let targetPIDs = self.pruneDeadExplicitPIDsLocked()
                return self.inspector.listAllClients(extraPatterns: extra, explicitPIDs: targetPIDs)
            }
            reply(clients)

        case "pause":
            switch setPaused(true) {
            case .success:
                reply(SimpleResponse(ok: true, paused: true))
            case .failure(let err):
                reply(SimpleResponse(ok: false, error: err.localizedDescription))
            }

        case "resume":
            switch setPaused(false) {
            case .success:
                reply(SimpleResponse(ok: true, paused: false))
            case .failure(let err):
                reply(SimpleResponse(ok: false, error: err.localizedDescription))
            }

        case "add-pid":
            guard let pid = req.pid, pid > 1, pid != getpid() else {
                reply(SimpleResponse(ok: false, error: "Invalid pid"))
                return
            }
            let errMsg: String? = queue.sync {
                if self.isShuttingDownOnQueue {
                    return "Daemon is shutting down"
                }
                guard let tracked = self.inspector.processInfo(pid: pid)?.tracked else {
                    return "Process \(pid) does not exist"
                }
                self.explicitPIDs[pid] = tracked
                self.syncTap(reason: "add-pid")
                return nil
            }
            if let errMsg {
                reply(SimpleResponse(ok: false, error: errMsg))
            } else {
                reply(SimpleResponse(ok: true, pid: pid))
            }

        case "remove-pid":
            guard let pid = req.pid, pid > 1, pid != getpid() else {
                reply(SimpleResponse(ok: false, error: "Invalid pid"))
                return
            }
            let shuttingDown: Bool = queue.sync {
                if self.isShuttingDownOnQueue {
                    return true
                }
                self.explicitPIDs.removeValue(forKey: pid)
                self.syncTap(reason: "remove-pid")
                return false
            }
            if shuttingDown {
                reply(SimpleResponse(ok: false, error: "Daemon is shutting down"))
            } else {
                reply(SimpleResponse(ok: true, pid: pid))
            }

        case "record-start":
            guard let rawPath = req.path else {
                reply(SimpleResponse(ok: false, error: "Missing output path"))
                return
            }
            let validPath: String
            switch validateOutputPath(rawPath) {
            case .success(let p): validPath = p
            case .failure(let e):
                reply(SimpleResponse(ok: false, error: e.localizedDescription))
                return
            }

            if let p = req.pid, (p <= 1 || p == getpid()) {
                reply(SimpleResponse(ok: false, error: "Invalid target pid \(p)"))
                return
            }
            if let maxSec = req.maxSeconds,
               (!maxSec.isFinite || maxSec < AgentAudioDefaults.minRecordingSeconds || maxSec > AgentAudioDefaults.maxRecordingSeconds) {
                reply(SimpleResponse(ok: false, error: "Invalid maxSeconds"))
                return
            }

            enum StartClaim {
                case failed(String)
                case claimed(sampleRate: Int, channels: Int, target: TrackedPID?)
            }
            let claim: StartClaim = queue.sync {
                if self.isShuttingDownOnQueue {
                    return .failed("Daemon is shutting down")
                }
                guard case .idle = self.recordingState, !self.recorder.isRecording else {
                    return .failed("Recording already in progress")
                }
                var target: TrackedPID? = nil
                if let p = req.pid {
                    guard let tracked = self.inspector.processInfo(pid: p)?.tracked else {
                        return .failed("Target process \(p) does not exist")
                    }
                    target = tracked
                }
                let sr = self.activeTap.map { Int($0.format.mSampleRate.rounded()) } ?? 48_000
                let ch = self.activeTap.map { Int($0.format.mChannelsPerFrame) } ?? 2
                self.recordingState = .starting
                return .claimed(sampleRate: sr, channels: ch, target: target)
            }

            let sampleRate: Int
            let channels: Int
            let target: TrackedPID?
            switch claim {
            case .failed(let msg):
                reply(SimpleResponse(ok: false, error: msg))
                return
            case .claimed(let sr, let ch, let t):
                sampleRate = sr
                channels = ch
                target = t
            }

            // Execute blocking directory creation and WAV file open outside `queue`
            // so CoreAudio property listeners are never stalled on filesystem I/O.
            let startedGen: UInt64
            do {
                startedGen = try self.recorder.start(
                    path: validPath,
                    sampleRate: sampleRate,
                    channels: channels,
                    target: target
                )
            } catch {
                queue.sync {
                    if case .starting = self.recordingState {
                        self.recordingState = .idle
                    }
                }
                reply(SimpleResponse(ok: false, error: error.localizedDescription))
                return
            }

            let abortForShutdown: Bool = queue.sync {
                if self.isShuttingDownOnQueue {
                    self.recordingState = .stopping(generation: startedGen)
                    return true
                }
                self.recordingState = .recording(generation: startedGen)
                if let maxSec = req.maxSeconds {
                    self.armRecordAutoStopLocked(seconds: maxSec, generation: startedGen)
                }
                self.syncTap(reason: "record-start")
                return false
            }

            if abortForShutdown {
                _ = self.recorder.stop(expectedGeneration: startedGen)
                queue.sync {
                    if case .stopping(let stoppingGen) = self.recordingState, stoppingGen == startedGen {
                        self.recordingState = .idle
                    }
                }
                reply(SimpleResponse(ok: false, error: "Daemon is shutting down"))
                return
            }

            reply(SimpleResponse(ok: true, recording: true, path: validPath))

        case "record-stop":
            // Atomically claim the active recording generation on `queue` so a concurrent
            // `record-stop` cannot race across a new `record-start` and stop an unrelated recording.
            enum StopClaim {
                case shuttingDown
                case noActiveRecording
                case claimed(UInt64)
            }
            let claim: StopClaim = queue.sync {
                if self.isShuttingDownOnQueue {
                    return .shuttingDown
                }
                guard case .recording(let gen) = self.recordingState else {
                    return .noActiveRecording
                }
                self.recordingState = .stopping(generation: gen)
                self.recordAutoStopTimer?.cancel()
                self.recordAutoStopTimer = nil
                return .claimed(gen)
            }

            switch claim {
            case .shuttingDown:
                reply(RecordingResult(
                    ok: false, path: "", durationSec: 0, sampleRate: 48_000, channels: 2,
                    frames: 0, peakDB: nil, rmsDB: nil, mutedPIDs: [], error: "Daemon is shutting down"
                ))
            case .noActiveRecording:
                reply(RecordingResult(
                    ok: false, path: "", durationSec: 0, sampleRate: 48_000, channels: 2,
                    frames: 0, peakDB: nil, rmsDB: nil, mutedPIDs: [], error: "No active recording"
                ))
            case .claimed(let gen):
                // Run blocking drain + fsync OUTSIDE `queue`, pinned to the claimed generation.
                let res = self.recorder.stop(expectedGeneration: gen) ?? RecordingResult(
                    ok: false, path: "", durationSec: 0, sampleRate: 48_000, channels: 2,
                    frames: 0, peakDB: nil, rmsDB: nil, mutedPIDs: [], error: "No active recording"
                )
                queue.sync {
                    if case .stopping(let stoppingGen) = self.recordingState, stoppingGen == gen {
                        self.recordingState = .idle
                    }
                    if !self.isShuttingDownOnQueue {
                        self.syncTap(reason: "record-stop")
                    }
                }
                reply(res)
            }

        case "probe-permission":
            reply(probePermission())

        default:
            reply(SimpleResponse(ok: false, error: "Unknown command '\(req.command)'"))
        }
    }
}
