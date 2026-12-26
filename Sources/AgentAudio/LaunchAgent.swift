import AgentAudioCore
import Darwin
import Foundation

enum LaunchAgentManager {
    static var label: String { AgentAudioDefaults.bundleID }

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AgentAudio.log")
    }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func resolveDaemonExecutablePath() -> String {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        return exe
    }

    static func install(headless: Bool = false, bootstrapNow: Bool = true) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let exePath = resolveDaemonExecutablePath()
        var progArgs = [exePath, "daemon"]
        if headless {
            progArgs.append("--headless")
        }

        let plistObj: [String: Any] = [
            "Label": label,
            "ProgramArguments": progArgs,
            "LimitLoadToSessionType": "Aqua",
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "StandardOutPath": logURL.path,
            "StandardErrorPath": logURL.path,
        ]

        let data = try PropertyListSerialization.data(fromPropertyList: plistObj, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)

        if bootstrapNow {
            let uid = getuid()
            _ = runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
            let status = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
            if status != 0 {
                throw NSError(
                    domain: "AgentAudio.LaunchAgent",
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap exited with code \(status)"]
                )
            }
        }
        return plistURL.path
    }

    static func uninstall() throws -> String {
        let uid = getuid()
        _ = runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
        return plistURL.path
    }

    @discardableResult
    private static func runLaunchctl(_ args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }
}
