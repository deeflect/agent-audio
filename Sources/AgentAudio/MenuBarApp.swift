import AgentAudioCore
import AppKit
import Foundation

final class MenuBarController: NSObject, NSApplicationDelegate {
    private let daemon: AgentAudioDaemon
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var latestStatus: DaemonStatus?
    private var sigTermSrc: DispatchSourceSignal?
    private var sigIntSrc: DispatchSourceSignal?

    init(daemon: AgentAudioDaemon) {
        self.daemon = daemon
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        guard daemon.start() else {
            // Already running: exit quietly so double-clicking the app never spawns duplicates.
            NSApp.terminate(nil)
            return
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu
        self.statusItem = item

        daemon.onStatusChange = { [weak self] status in
            guard let self, status != self.latestStatus else { return }
            self.latestStatus = status
            self.refreshUI(status: status)
        }

        let initial = daemon.currentStatus()
        latestStatus = initial
        refreshUI(status: initial)

        installSignalHandlers()
    }

    func applicationWillTerminate(_ notification: Notification) {
        daemon.shutdown()
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        term.setEventHandler { NSApp.terminate(nil) }
        intr.setEventHandler { NSApp.terminate(nil) }
        term.resume()
        intr.resume()
        sigTermSrc = term
        sigIntSrc = intr
    }

    private func refreshUI(status: DaemonStatus) {
        updateStatusIcon(status: status)
        rebuildMenu(status: status)
    }

    private func updateStatusIcon(status: DaemonStatus) {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        let tooltip: String

        if status.recording {
            symbolName = "record.circle.fill"
            tooltip = "Agent Audio — Recording muted agent audio"
        } else if status.paused {
            symbolName = "speaker.wave.2"
            tooltip = "Agent Audio — Paused (speaker output allowed)"
        } else if !status.muted.isEmpty {
            symbolName = "speaker.slash.fill"
            tooltip = "Agent Audio — Muting \(status.muted.count) agent process(es)"
        } else {
            symbolName = "speaker.slash"
            tooltip = "Agent Audio — Idle (watching for agent browsers)"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip) {
            img.isTemplate = true
            button.image = img
        }
        button.title = status.muted.isEmpty ? "" : " \(status.muted.count)"
        button.toolTip = tooltip
    }

    private func rebuildMenu(status: DaemonStatus) {
        menu.removeAllItems()

        // Status header
        let stateText: String
        if status.recording {
            stateText = "Recording (\(status.muted.count) muted)"
        } else if status.paused {
            stateText = "Paused — Speaker Output Allowed"
        } else if !status.muted.isEmpty {
            stateText = "Muting \(status.muted.count) Agent Process\(status.muted.count == 1 ? "" : "es")"
        } else {
            stateText = "Idle — Watching Agent Browsers"
        }

        let header = NSMenuItem(title: "Agent Audio · \(stateText)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if let err = status.lastError, !err.isEmpty {
            let errItem = NSMenuItem(title: "Warning: \(err)", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        }

        if !status.muted.isEmpty {
            menu.addItem(.separator())
            for client in status.muted {
                let name = URL(fileURLWithPath: client.path).lastPathComponent
                let reason = client.matchReason ?? "agent"
                let row = NSMenuItem(
                    title: "Muted: \(name) (pid \(client.pid) · \(reason))",
                    action: nil,
                    keyEquivalent: ""
                )
                row.isEnabled = false
                menu.addItem(row)
            }
        }

        if !status.watchedPersistent.isEmpty {
            let unmutedWatched = status.watchedPersistent.filter { w in
                !status.muted.contains(where: { $0.pid == w.pid })
            }
            if !unmutedWatched.isEmpty {
                menu.addItem(.separator())
                for client in unmutedWatched {
                    let name = URL(fileURLWithPath: client.path).lastPathComponent
                    let row = NSMenuItem(
                        title: "Watching: \(name) (pid \(client.pid) · idle)",
                        action: nil,
                        keyEquivalent: ""
                    )
                    row.isEnabled = false
                    menu.addItem(row)
                }
            }
        }

        menu.addItem(.separator())

        let toggleTitle = status.paused ? "Resume Muting" : "Pause Muting"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(togglePause), keyEquivalent: "p")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let permItem = NSMenuItem(
            title: "System Audio Permission Settings…",
            action: #selector(openAudioPermissionSettings),
            keyEquivalent: ""
        )
        permItem.target = self
        menu.addItem(permItem)

        let launchTitle = LaunchAgentManager.isInstalled ? "Disable Start at Login" : "Enable Start at Login"
        let launchItem = NSMenuItem(title: launchTitle, action: #selector(toggleLoginAgent), keyEquivalent: "")
        launchItem.target = self
        menu.addItem(launchItem)

        menu.addItem(.separator())

        let verItem = NSMenuItem(title: "Version \(AgentAudioDefaults.version)", action: nil, keyEquivalent: "")
        verItem.isEnabled = false
        menu.addItem(verItem)

        let quitItem = NSMenuItem(title: "Quit Agent Audio", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func togglePause() {
        let wantPaused = !(latestStatus?.paused ?? daemon.isPaused)
        _ = daemon.setPaused(wantPaused)
        let st = daemon.currentStatus()
        latestStatus = st
        refreshUI(status: st)
    }

    @objc private func openAudioPermissionSettings() {
        _ = daemon.probePermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLoginAgent() {
        do {
            if LaunchAgentManager.isInstalled {
                _ = try LaunchAgentManager.uninstall()
            } else {
                // Already running in this process; write LaunchAgent plist for future logins without spawning a duplicate.
                _ = try LaunchAgentManager.install(headless: false, bootstrapNow: false)
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Login Item Error"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
        if let st = latestStatus {
            rebuildMenu(status: st)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

func runMenuBarApp(paths: AgentAudioPaths) -> Never {
    let app = NSApplication.shared
    let daemon = AgentAudioDaemon(paths: paths)
    let controller = MenuBarController(daemon: daemon)
    app.delegate = controller
    withExtendedLifetime(controller) {
        app.run()
    }
    exit(0)
}
