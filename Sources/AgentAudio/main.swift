import AgentAudioCore
import Darwin
import Foundation
import os

// MARK: - Socket Client

func sendRequest(_ req: ControlRequest, paths: AgentAudioPaths, timeoutSeconds: Int = 5) -> Data? {
    signal(SIGPIPE, SIG_IGN)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    SocketIO.configureTimeouts(fd: fd, seconds: timeoutSeconds)

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let copied = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: 104) { dst in
            strlcpy(dst, paths.socketPath, 104)
        }
    }
    guard copied < 104 else { return nil }

    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard res == 0 else { return nil }

    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    guard var payload = try? enc.encode(req) else { return nil }
    payload.append(0x0A)
    guard SocketIO.writeAll(fd: fd, data: payload) else { return nil }
    shutdown(fd, SHUT_WR)

    let out = SocketIO.readAll(fd: fd)
    return out.isEmpty ? nil : out
}

func printResponse(_ data: Data) {
    if let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
        print(s)
    }
}

func runHeadlessDaemon(paths: AgentAudioPaths) -> Never {
    let daemon = AgentAudioDaemon(paths: paths)
    guard daemon.start() else {
        fputs("Failed to start agent-audio daemon (already running or state dir inaccessible)\n", stderr)
        exit(1)
    }
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    termSrc.setEventHandler { daemon.shutdown(); exit(0) }
    intSrc.setEventHandler { daemon.shutdown(); exit(0) }
    termSrc.resume()
    intSrc.resume()
    dispatchMain()
}

func printUsage() {
    print("""
    Agent Audio v\(AgentAudioDefaults.version) — silent CoreAudio sink & WAV recorder for AI agent browsers

    Usage:
      agent-audio status                              Show daemon state & muted agent browsers
      agent-audio list [--json]                       List all CoreAudio clients ([AGENT] vs [USER])
      agent-audio record <out.wav> [--seconds N] [--pid PID]
                                                      Record muted agent browser audio to WAV
      agent-audio record-start <out.wav> [--pid PID] [--max-seconds N]
                                                      Start background WAV capture
      agent-audio record-stop                         Stop capture & print WAV metrics JSON
      agent-audio pause | resume                      Temporarily allow/re-mute speaker output
      agent-audio add-pid <pid> | remove-pid <pid>    Explicitly mute/sink another PID
      agent-audio probe                               Check CoreAudio Process Tap API readiness
      agent-audio install [--headless]                Install & start macOS Login LaunchAgent
      agent-audio uninstall                           Stop & remove macOS Login LaunchAgent
      agent-audio daemon [--headless]                 Run menu bar app (or headless daemon)
      agent-audio version                             Print version
    """)
}

// MARK: - Entry Point

let paths = AgentAudioPaths()
// Strip macOS LaunchServices `-psn_*` argument if present.
let rawArgs = Array(CommandLine.arguments.dropFirst())
let launchedByFinder = rawArgs.contains(where: { $0.hasPrefix("-psn_") })
    || (rawArgs.isEmpty && isatty(STDIN_FILENO) == 0 && isatty(STDOUT_FILENO) == 0)
let args = rawArgs.filter { !$0.hasPrefix("-psn_") }

if launchedByFinder && args.isEmpty {
    runMenuBarApp(paths: paths)
}

guard let sub = args.first else {
    printUsage()
    exit(0)
}

switch sub {
case "daemon", "app":
    if args.contains("--headless") {
        runHeadlessDaemon(paths: paths)
    } else {
        runMenuBarApp(paths: paths)
    }

case "version", "--version", "-v":
    print("agent-audio \(AgentAudioDefaults.version)")

case "install":
    do {
        let plist = try LaunchAgentManager.install(headless: args.contains("--headless"))
        print("Installed LaunchAgent: \(plist)")
    } catch {
        fputs("Install failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "uninstall":
    do {
        let plist = try LaunchAgentManager.uninstall()
        print("Removed LaunchAgent: \(plist)")
    } catch {
        fputs("Uninstall failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "list":
    let clients: [AudioClientInfo]
    if let data = sendRequest(ControlRequest(command: "list"), paths: paths),
       let live = try? JSONDecoder().decode([AudioClientInfo].self, from: data) {
        clients = live
    } else {
        let inspector = ProcessInspector()
        clients = inspector.listAllClients(
            extraPatterns: inspector.loadExtraPatterns(from: paths.patternsFileURL),
            explicitPIDs: []
        )
    }

    if args.contains("--json") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(clients), let s = String(data: d, encoding: .utf8) {
            print(s)
        }
    } else {
        for c in clients {
            let tag = c.matchReason != nil ? "[AGENT:\(c.matchReason!)]" : "[USER]"
            let out = c.runningOutput ? "OUT" : "idle"
            let name = URL(fileURLWithPath: c.path).lastPathComponent
            print("\(tag.padding(toLength: 28, withPad: " ", startingAt: 0)) pid=\(c.pid) \(out.padding(toLength: 4, withPad: " ", startingAt: 0)) \(name)")
        }
    }

case "status":
    guard let data = sendRequest(ControlRequest(command: "status"), paths: paths) else {
        fputs("agent-audio daemon is not running (expected socket at \(paths.socketPath))\n", stderr)
        exit(1)
    }
    printResponse(data)

case "pause", "resume", "probe":
    let wire = sub == "probe" ? "probe-permission" : sub
    guard let data = sendRequest(ControlRequest(command: wire), paths: paths) else {
        fputs("agent-audio daemon is not running\n", stderr)
        exit(1)
    }
    printResponse(data)
    if let resp = try? JSONDecoder().decode(SimpleResponse.self, from: data), !resp.ok {
        exit(1)
    }

case "add-pid", "remove-pid":
    guard args.count >= 2 else {
        fputs("Usage: agent-audio \(sub) <pid>\n", stderr)
        exit(1)
    }
    let pid: Int32
    switch validatePID(args[1]) {
    case .success(let p): pid = p
    case .failure(let e):
        fputs("\(e.localizedDescription)\n", stderr)
        exit(1)
    }
    guard let data = sendRequest(ControlRequest(command: sub, pid: pid), paths: paths) else {
        fputs("agent-audio daemon is not running\n", stderr)
        exit(1)
    }
    printResponse(data)
    if let resp = try? JSONDecoder().decode(SimpleResponse.self, from: data), !resp.ok {
        exit(1)
    }

case "record-start":
    guard args.count >= 2 else {
        fputs("Usage: agent-audio record-start <out.wav> [--pid PID] [--max-seconds N]\n", stderr)
        exit(1)
    }
    let outPath: String
    switch validateOutputPath(args[1], allowRelative: true) {
    case .success(let p): outPath = p
    case .failure(let e):
        fputs("\(e.localizedDescription)\n", stderr)
        exit(1)
    }

    var targetPID: Int32? = nil
    if let i = args.firstIndex(of: "--pid") {
        guard i + 1 < args.count else {
            fputs("Missing value for --pid\n", stderr)
            exit(1)
        }
        switch validatePID(args[i + 1]) {
        case .success(let p): targetPID = p
        case .failure(let e):
            fputs("\(e.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    var maxSeconds: Double? = nil
    if let i = args.firstIndex(of: "--max-seconds") {
        guard i + 1 < args.count else {
            fputs("Missing value for --max-seconds\n", stderr)
            exit(1)
        }
        switch validateDuration(args[i + 1]) {
        case .success(let v): maxSeconds = v
        case .failure(let e):
            fputs("\(e.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    let req = ControlRequest(command: "record-start", pid: targetPID, path: outPath, maxSeconds: maxSeconds)
    guard let data = sendRequest(req, paths: paths) else {
        fputs("agent-audio daemon is not running\n", stderr)
        exit(1)
    }
    printResponse(data)
    if let resp = try? JSONDecoder().decode(SimpleResponse.self, from: data), !resp.ok {
        exit(1)
    }

case "record-stop":
    guard let data = sendRequest(ControlRequest(command: "record-stop"), paths: paths, timeoutSeconds: 30) else {
        fputs("agent-audio daemon is not running\n", stderr)
        exit(1)
    }
    printResponse(data)
    if let resp = try? JSONDecoder().decode(RecordingResult.self, from: data), !resp.ok {
        exit(1)
    }

case "record":
    guard args.count >= 2 else {
        fputs("Usage: agent-audio record <out.wav> [--seconds N] [--pid PID]\n", stderr)
        exit(1)
    }
    let outPath: String
    switch validateOutputPath(args[1], allowRelative: true) {
    case .success(let p): outPath = p
    case .failure(let e):
        fputs("\(e.localizedDescription)\n", stderr)
        exit(1)
    }

    var seconds: Double = 5.0
    if let i = args.firstIndex(of: "--seconds") {
        guard i + 1 < args.count else {
            fputs("Missing value for --seconds\n", stderr)
            exit(1)
        }
        switch validateDuration(args[i + 1]) {
        case .success(let v): seconds = v
        case .failure(let e):
            fputs("\(e.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    var targetPID: Int32? = nil
    if let i = args.firstIndex(of: "--pid") {
        guard i + 1 < args.count else {
            fputs("Missing value for --pid\n", stderr)
            exit(1)
        }
        switch validatePID(args[i + 1]) {
        case .success(let p): targetPID = p
        case .failure(let e):
            fputs("\(e.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    // Arm a server-side safety cap (seconds + 5s) so SIGKILL of this CLI can never leak an infinite WAV.
    let safetyCap = min(seconds + 5.0, AgentAudioDefaults.maxRecordingSeconds)
    let startReq = ControlRequest(command: "record-start", pid: targetPID, path: outPath, maxSeconds: safetyCap)
    guard let startData = sendRequest(startReq, paths: paths),
          let startResp = try? JSONDecoder().decode(SimpleResponse.self, from: startData)
    else {
        fputs("agent-audio daemon is not running\n", stderr)
        exit(1)
    }
    if !startResp.ok {
        printResponse(startData)
        exit(1)
    }

    let stopOnce = OSAllocatedUnfairLock(initialState: false)
    func finishRecording() -> Never {
        let already = stopOnce.withLock { v -> Bool in
            if v { return true }
            v = true
            return false
        }
        if !already {
            guard let stopData = sendRequest(ControlRequest(command: "record-stop"), paths: paths, timeoutSeconds: 30) else {
                print("{\"ok\":false,\"error\":\"daemon lost\"}")
                exit(1)
            }
            printResponse(stopData)
            if let res = try? JSONDecoder().decode(RecordingResult.self, from: stopData), res.ok {
                exit(0)
            }
            exit(1)
        }
        exit(0)
    }

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigInt.setEventHandler { finishRecording() }
    sigTerm.setEventHandler { finishRecording() }
    sigInt.resume()
    sigTerm.resume()

    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        finishRecording()
    }
    dispatchMain()

case "-h", "--help", "help":
    printUsage()

default:
    fputs("Unknown command: \(sub)\n", stderr)
    printUsage()
    exit(1)
}
