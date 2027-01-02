import CryptoKit
import Darwin
import Foundation

public enum AgentAudioDefaults {
    public static let bundleID: String = {
        if let env = ProcessInfo.processInfo.environment["AGENT_AUDIO_BUNDLE_ID"], !env.isEmpty {
            return env
        }
        return Bundle.main.bundleIdentifier ?? "com.deeflect.agent-audio"
    }()

    public static let version = "1.1.0"
    public static let maxRecordingSeconds: Double = 86_400.0
    public static let minRecordingSeconds: Double = 0.2
    public static let watchdogIntervalSeconds: Double = 5.0
}

public struct AgentAudioPaths: Sendable {
    public let stateDir: URL
    public let pausedFlagURL: URL
    public let lockFileURL: URL
    public let socketPath: String
    public let patternsFileURL: URL

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let state: URL
        if let customState = environment["AGENT_AUDIO_STATE_DIR"], !customState.isEmpty {
            state = URL(fileURLWithPath: customState, isDirectory: true)
        } else {
            state = home.appendingPathComponent(".local/state/agent-audio", isDirectory: true)
        }

        let config: URL
        if let customCfg = environment["AGENT_AUDIO_CONFIG_DIR"], !customCfg.isEmpty {
            config = URL(fileURLWithPath: customCfg, isDirectory: true)
        } else {
            config = home.appendingPathComponent(".config/agent-audio", isDirectory: true)
        }

        self.stateDir = state
        self.pausedFlagURL = state.appendingPathComponent("paused")
        self.lockFileURL = state.appendingPathComponent("daemon.lock")
        self.patternsFileURL = config.appendingPathComponent("patterns.txt")

        let preferredSock = state.appendingPathComponent("agent-audio.sock").path
        // Darwin sockaddr_un.sun_path holds at most 104 bytes including the trailing NUL.
        if preferredSock.utf8.count < 103 {
            self.socketPath = preferredSock
        } else {
            let canonicalStatePath = Self.canonicalPathForHashing(state)
            let digest = SHA256.hash(data: Data(canonicalStatePath.utf8))
            let hashPrefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            self.socketPath = "/tmp/aa-\(hashPrefix).sock"
        }
    }

    private static func canonicalPathForHashing(_ url: URL) -> String {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailingComponents: [String] = []
        while current.path != "/", !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath()
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    public func ensurePrivateStateDir() throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: stateDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(stateDir.path, 0o700)
    }
}

// MARK: - Control Socket Protocol (Newline-Delimited JSON)

public struct ControlRequest: Codable, Equatable, Sendable {
    public let command: String
    public let pid: Int32?
    public let path: String?
    public let maxSeconds: Double?

    public init(command: String, pid: Int32? = nil, path: String? = nil, maxSeconds: Double? = nil) {
        self.command = command
        self.pid = pid
        self.path = path
        self.maxSeconds = maxSeconds
    }
}

public struct DaemonStatus: Codable, Equatable, Sendable {
    public let running: Bool
    public let paused: Bool
    public let tapActive: Bool
    public let recording: Bool
    public let lastError: String?
    public let muted: [AudioClientInfo]
    public let watchedPersistent: [AudioClientInfo]

    public init(
        running: Bool,
        paused: Bool,
        tapActive: Bool,
        recording: Bool,
        lastError: String?,
        muted: [AudioClientInfo],
        watchedPersistent: [AudioClientInfo]
    ) {
        self.running = running
        self.paused = paused
        self.tapActive = tapActive
        self.recording = recording
        self.lastError = lastError
        self.muted = muted
        self.watchedPersistent = watchedPersistent
    }
}

public struct SimpleResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let paused: Bool?
    public let pid: Int32?
    public let recording: Bool?
    public let path: String?
    public let permission: String?
    public let note: String?
    public let error: String?

    public init(
        ok: Bool,
        paused: Bool? = nil,
        pid: Int32? = nil,
        recording: Bool? = nil,
        path: String? = nil,
        permission: String? = nil,
        note: String? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.paused = paused
        self.pid = pid
        self.recording = recording
        self.path = path
        self.permission = permission
        self.note = note
        self.error = error
    }
}

// MARK: - Strict Input Validation

public enum ValidationError: Error, LocalizedError, Equatable {
    case invalidPID(String)
    case invalidDuration(String)
    case invalidOutputPath(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPID(let msg): return msg
        case .invalidDuration(let msg): return msg
        case .invalidOutputPath(let msg): return msg
        }
    }
}

public func validatePID(_ raw: String, selfPID: Int32 = getpid()) -> Result<Int32, ValidationError> {
    guard let p = Int32(raw), p > 1, p != selfPID else {
        return .failure(.invalidPID("Invalid PID '\(raw)': expected an integer > 1 and != daemon PID"))
    }
    return .success(p)
}

public func validateDuration(_ raw: String) -> Result<Double, ValidationError> {
    guard let v = Double(raw), v.isFinite,
          v >= AgentAudioDefaults.minRecordingSeconds,
          v <= AgentAudioDefaults.maxRecordingSeconds
    else {
        return .failure(.invalidDuration(
            "Invalid duration '\(raw)': expected finite seconds between \(AgentAudioDefaults.minRecordingSeconds) and \(Int(AgentAudioDefaults.maxRecordingSeconds))"
        ))
    }
    return .success(v)
}

public func validateOutputPath(_ raw: String, allowRelative: Bool = false) -> Result<String, ValidationError> {
    if raw.isEmpty || raw.contains("\0") || raw.contains("\n") || raw.contains("\r") || raw.contains("\t") {
        return .failure(.invalidOutputPath("Invalid output path: contains empty or control characters"))
    }
    let candidate: String
    if allowRelative {
        let expanded = (raw as NSString).expandingTildeInPath
        guard !expanded.isEmpty else {
            return .failure(.invalidOutputPath("Output path must resolve to an absolute path"))
        }
        if expanded.hasPrefix("/") {
            candidate = expanded
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            candidate = URL(fileURLWithPath: cwd, isDirectory: true)
                .appendingPathComponent(expanded)
                .path
        }
    } else {
        guard raw.hasPrefix("/") else {
            return .failure(.invalidOutputPath("Output path must be an absolute path"))
        }
        candidate = raw
    }
    let resolved = URL(fileURLWithPath: candidate).standardizedFileURL.path
    guard resolved.hasPrefix("/"), resolved != "/" else {
        return .failure(.invalidOutputPath("Output path must resolve to an absolute file path"))
    }
    return .success(resolved)
}

// MARK: - Reliable Unix Socket I/O Helpers

public enum SocketIO {
    public static func configureTimeouts(fd: Int32, seconds: Int = 5) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    @discardableResult
    public static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    public static func readLine(fd: Int32, maxBytes: Int = 65_536) -> Data? {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while out.count < maxBytes {
            let toRead = min(buf.count, maxBytes - out.count)
            let n = Darwin.read(fd, &buf, toRead)
            if n > 0 {
                if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                    out.append(contentsOf: buf[0..<nl])
                    return out
                }
                out.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                return out.isEmpty ? nil : out
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return out
    }

    public static func readAll(fd: Int32, maxBytes: Int = 4 * 1024 * 1024) -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while out.count < maxBytes {
            let n = Darwin.read(fd, &buf, min(buf.count, maxBytes - out.count))
            if n > 0 {
                out.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
        return out
    }
}
