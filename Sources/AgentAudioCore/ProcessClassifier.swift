import Foundation

public struct ProcessNode: Equatable, Sendable {
    public let pid: Int32
    public let path: String
    public let args: [String]

    public init(pid: Int32, path: String, args: [String]) {
        self.pid = pid
        self.path = path
        self.args = args
    }
}

public struct PatternRule: Equatable, Sendable {
    public let pattern: String
    public let persistent: Bool

    public init(pattern: String, persistent: Bool = false) {
        self.pattern = pattern
        self.persistent = persistent
    }
}

public struct AudioClientInfo: Codable, Equatable, Sendable {
    public let objectID: UInt32
    public let pid: Int32
    public let ppid: Int32
    public let runningOutput: Bool
    public let bundleID: String
    public let path: String
    public let commandLine: String
    public let matchReason: String?
    public let persistent: Bool

    public init(
        objectID: UInt32,
        pid: Int32,
        ppid: Int32,
        runningOutput: Bool,
        bundleID: String,
        path: String,
        commandLine: String,
        matchReason: String?,
        persistent: Bool
    ) {
        self.objectID = objectID
        self.pid = pid
        self.ppid = ppid
        self.runningOutput = runningOutput
        self.bundleID = bundleID
        self.path = path
        self.commandLine = commandLine
        self.matchReason = matchReason
        self.persistent = persistent
    }
}

public struct ClassificationResult: Equatable, Sendable {
    public let reason: String?
    public let persistent: Bool

    public init(reason: String?, persistent: Bool) {
        self.reason = reason
        self.persistent = persistent
    }
}

/// Parses a raw Darwin `KERN_PROCARGS2` buffer into `argv` without leaking `envp` on empty arguments.
public func parseProcArgs2(_ bytes: UnsafeBufferPointer<UInt8>) -> [String] {
    guard bytes.count > MemoryLayout<Int32>.size, let base = bytes.baseAddress else {
        return []
    }
    let argc = UnsafeRawPointer(base).loadUnaligned(as: Int32.self)
    guard argc > 0, argc < 1_000_000 else { return [] }

    let size = bytes.count
    var idx = MemoryLayout<Int32>.size

    // Skip exec_path (NUL-terminated) and all padding NULs before argv[0].
    while idx < size && bytes[idx] != 0 { idx += 1 }
    while idx < size && bytes[idx] == 0 { idx += 1 }

    var args: [String] = []
    args.reserveCapacity(min(Int(argc), 64))
    var remaining = Int(argc)

    while idx < size && remaining > 0 {
        let start = idx
        while idx < size && bytes[idx] != 0 { idx += 1 }
        args.append(String(decoding: bytes[start..<idx], as: UTF8.self))
        remaining -= 1
        // Advance past exactly one NUL separator so empty arguments ("") never pull envp into argv.
        if idx < size { idx += 1 }
    }
    return args
}

/// Parses `~/.config/agent-audio/patterns.txt`.
/// Blank lines and `#` comments are ignored. Prefix a line with `persistent:` to tap only while outputting audio.
public func parsePatterns(_ text: String) -> [PatternRule] {
    var rules: [PatternRule] = []
    for rawLine in text.split(whereSeparator: \.isNewline) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
        if trimmed.lowercased().hasPrefix("persistent:") {
            let pat = String(trimmed.dropFirst("persistent:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !pat.isEmpty {
                rules.append(PatternRule(pattern: pat, persistent: true))
            }
        } else {
            rules.append(PatternRule(pattern: trimmed, persistent: false))
        }
    }
    return rules
}

private func isBrowserBinaryPath(_ path: String) -> Bool {
    let lower = path.lowercased()
    return lower.contains("chrome")
        || lower.contains("chromium")
        || lower.contains("brave")
        || lower.contains("webkit")
        || lower.contains("firefox")
        || lower.contains("playwright")
        || lower.contains("edge")
        || lower.contains("arc")
        || lower.contains("electron")
        || lower.contains("headless_shell")
}

private func isFirefoxBinaryPath(_ path: String) -> Bool {
    let lower = path.lowercased()
    return lower.contains("firefox") || lower.contains("nightly") || lower.contains("librewolf")
}

private func userDataDirValues(in args: [String]) -> [String] {
    var values: [String] = []
    for (i, arg) in args.enumerated() {
        if arg.hasPrefix("--user-data-dir=") {
            values.append(String(arg.dropFirst("--user-data-dir=".count)))
        } else if arg == "--user-data-dir", i + 1 < args.count {
            values.append(args[i + 1])
        }
    }
    return values
}

/// Classifies a CoreAudio client using its bounded ancestor chain `[self, parent, grandparent, ...]`.
public func classifyAgentProcess(
    chain: [ProcessNode],
    extraPatterns: [PatternRule],
    explicitPIDs: Set<Int32>
) -> ClassificationResult {
    guard !chain.isEmpty else { return ClassificationResult(reason: nil, persistent: false) }

    // 1. Explicit PIDs (set via `add-pid` or `record --pid`) match anywhere in the ancestor chain.
    for node in chain {
        if explicitPIDs.contains(node.pid) {
            return ClassificationResult(reason: "explicit-pid", persistent: false)
        }
    }

    // 2. Unambiguous automation browser binary paths anywhere in the bounded ancestor chain.
    for node in chain {
        if node.path.contains("/ms-playwright/") {
            return ClassificationResult(reason: "ms-playwright", persistent: false)
        }
        if node.path.contains("/.cache/puppeteer/") {
            return ClassificationResult(reason: "puppeteer-cache", persistent: false)
        }
        if node.path.contains("Chrome for Testing") || node.path.contains("chrome-headless-shell") {
            return ClassificationResult(reason: "chrome-for-testing", persistent: false)
        }
    }

    // 3. Browser-scoped flags & temp profiles on the client and immediate ancestors (depth <= 3).
    let nearChain = Array(chain.prefix(3))
    for node in nearChain {
        let userDataDirs = userDataDirValues(in: node.args)

        // Dedicated persistent Brave-Agent profile (tapped only while outputting audio or recording).
        if isBrowserBinaryPath(node.path) {
            for dir in userDataDirs {
                if dir.contains("BraveSoftware/Brave-Agent") || dir.hasSuffix("/Brave-Agent") || dir == "Brave-Agent" {
                    return ClassificationResult(reason: "brave-agent", persistent: true)
                }
                if dir.contains("agent-browser") {
                    return ClassificationResult(reason: "agent-browser", persistent: false)
                }
            }
            if node.path.contains("agent-browser") {
                return ClassificationResult(reason: "agent-browser", persistent: false)
            }
        }

        // Playwright / Puppeteer temp profiles (only in args, never plain URLs).
        for arg in node.args {
            if arg.contains("playwright_chromiumdev_profile") || arg.contains("playwright_firefoxdev_profile") {
                return ClassificationResult(reason: "playwright-profile", persistent: false)
            }
            if arg.contains("puppeteer_dev_chrome_profile") || arg.contains("puppeteer_dev_profile") {
                return ClassificationResult(reason: "puppeteer-profile", persistent: false)
            }
        }

        // Selenium / Marionette Firefox temp profile (restricted to Firefox binaries).
        if isFirefoxBinaryPath(node.path) {
            for arg in node.args {
                if arg.contains("rust_mozprofile") || arg == "-marionette" || arg == "--marionette" {
                    return ClassificationResult(reason: "selenium-firefox", persistent: false)
                }
            }
        }

        // Exact `--enable-automation` flag (never present in normal user browsers, won't match URLs).
        if node.args.contains("--enable-automation") {
            return ClassificationResult(reason: "enable-automation", persistent: false)
        }
    }

    // 4. User-configured patterns (~/.config/agent-audio/patterns.txt), checked on self + parent.
    let patternChain = Array(chain.prefix(2))
    for rule in extraPatterns {
        for node in patternChain {
            if node.path.range(of: rule.pattern, options: [.caseInsensitive, .literal]) != nil {
                return ClassificationResult(reason: "pattern:\(rule.pattern)", persistent: rule.persistent)
            }
            for arg in node.args {
                if arg.range(of: rule.pattern, options: [.caseInsensitive, .literal]) != nil {
                    return ClassificationResult(reason: "pattern:\(rule.pattern)", persistent: rule.persistent)
                }
            }
        }
    }

    return ClassificationResult(reason: nil, persistent: false)
}
