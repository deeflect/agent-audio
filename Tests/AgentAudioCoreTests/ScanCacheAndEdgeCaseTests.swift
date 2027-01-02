import AgentAudioCore
import Darwin
import Foundation
import os
import XCTest

final class ScanCacheAndEdgeCaseTests: XCTestCase {

    // MARK: - Per-Scan PID Memoization

    func testResolveAncestorChainMemoizesSharedAncestorsAcrossScan() {
        // Simulate 4 Brave-Agent helper CoreAudio clients + 2 Playwright helper clients sharing ancestors:
        // Brave helpers: 4001..4004 -> 3000 (Brave Browser) -> 2000 (node) -> 1500 (zsh) -> 1000 (tmux) -> 1
        // Playwright helpers: 5001..5002 -> 2500 (ms-playwright) -> 2000 (node) -> 1500 (zsh) -> 1000 (tmux) -> 1
        let table: [pid_t: CachedProcessInfo] = [
            1000: CachedProcessInfo(ppid: 1, path: "/opt/homebrew/bin/tmux", args: ["tmux"]),
            1500: CachedProcessInfo(ppid: 1000, path: "/bin/zsh", args: ["-zsh"]),
            2000: CachedProcessInfo(ppid: 1500, path: "/opt/homebrew/bin/node", args: ["node", "runner.mjs"]),
            3000: CachedProcessInfo(
                ppid: 2000,
                path: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
                args: ["Brave Browser", "--user-data-dir=/Users/me/Library/Application Support/BraveSoftware/Brave-Agent"]
            ),
            4001: CachedProcessInfo(ppid: 3000, path: "/Applications/Brave Browser.app/Contents/Helpers/Brave Helper (Audio)", args: ["--type=utility"]),
            4002: CachedProcessInfo(ppid: 3000, path: "/Applications/Brave Browser.app/Contents/Helpers/Brave Helper (Renderer)", args: ["--type=renderer"]),
            4003: CachedProcessInfo(ppid: 3000, path: "/Applications/Brave Browser.app/Contents/Helpers/Brave Helper (Renderer)", args: ["--type=renderer"]),
            4004: CachedProcessInfo(ppid: 3000, path: "/Applications/Brave Browser.app/Contents/Helpers/Brave Helper (GPU)", args: ["--type=gpu-process"]),
            2500: CachedProcessInfo(
                ppid: 2000,
                path: "/Users/me/Library/Caches/ms-playwright/chromium-1140/chrome-mac/Chromium.app/Contents/MacOS/Chromium",
                args: ["Chromium"]
            ),
            5001: CachedProcessInfo(
                ppid: 2500,
                path: "/Users/me/Library/Caches/ms-playwright/chromium-1140/chrome-mac/Chromium.app/Contents/Helpers/Chromium Helper",
                args: ["--type=utility"]
            ),
            5002: CachedProcessInfo(
                ppid: 2500,
                path: "/Users/me/Library/Caches/ms-playwright/chromium-1140/chrome-mac/Chromium.app/Contents/Helpers/Chromium Helper",
                args: ["--type=renderer"]
            ),
        ]

        let clients: [pid_t] = [4001, 4002, 4003, 4004, 5001, 5002]

        // Baseline without cross-client cache: each of the 6 clients walks 5 ancestors = 30 lookups.
        var uncachedCalls = 0
        for clientPID in clients {
            var singleCache: [pid_t: CachedProcessInfo] = [:]
            _ = resolveAncestorChain(of: clientPID, cache: &singleCache) { pid in
                uncachedCalls += 1
                return table[pid] ?? CachedProcessInfo(ppid: 0, path: "", args: [])
            }
        }
        XCTAssertEqual(uncachedCalls, 30)

        // Per-scan shared cache: every unique PID in `table` (11 total) is queried at most once.
        var memoizedCalls = 0
        var perPIDCounts: [pid_t: Int] = [:]
        var scanCache: [pid_t: CachedProcessInfo] = [:]

        for clientPID in clients {
            let (ppid, chain) = resolveAncestorChain(of: clientPID, cache: &scanCache) { pid in
                memoizedCalls += 1
                perPIDCounts[pid, default: 0] += 1
                return table[pid] ?? CachedProcessInfo(ppid: 0, path: "", args: [])
            }
            XCTAssertEqual(chain.map(\.pid).first, clientPID)
            XCTAssertEqual(chain.count, 5)
            XCTAssertEqual(chain.last?.pid, 1000)

            let cls = classifyAgentProcess(chain: chain, extraPatterns: [], explicitPIDs: [])
            if clientPID < 5000 {
                XCTAssertEqual(ppid, 3000)
                XCTAssertEqual(cls, ClassificationResult(reason: "brave-agent", persistent: true))
            } else {
                XCTAssertEqual(ppid, 2500)
                XCTAssertEqual(cls, ClassificationResult(reason: "ms-playwright", persistent: false))
            }
        }

        XCTAssertEqual(memoizedCalls, 11, "Each unique PID in the tree must be fetched exactly once per scan")
        XCTAssertLessThan(memoizedCalls, uncachedCalls)
        XCTAssertTrue(perPIDCounts.values.allSatisfy { $0 == 1 })
    }

    func testResolveAncestorChainDepthIndependenceCyclesAndInvalidPIDs() {
        // Chain of 10 nodes: 109 -> 108 -> ... -> 101 -> 100 -> 1.
        var table: [pid_t: CachedProcessInfo] = [
            100: CachedProcessInfo(ppid: 1, path: "/sbin/root-anc", args: ["root-anc"]),
        ]
        for p: pid_t in 101...109 {
            table[p] = CachedProcessInfo(ppid: p - 1, path: "/bin/p\(p)", args: ["p\(p)"])
        }

        var cache: [pid_t: CachedProcessInfo] = [:]
        var fetches = 0

        // First walk starts at 109 with maxDepth=4 -> visits [109, 108, 107, 106].
        let (ppid109, chain109) = resolveAncestorChain(of: 109, maxDepth: 4, cache: &cache) { pid in
            fetches += 1
            return table[pid]!
        }
        XCTAssertEqual(ppid109, 108)
        XCTAssertEqual(chain109.map(\.pid), [109, 108, 107, 106])
        XCTAssertEqual(fetches, 4)

        // Second walk starts at 108 with maxDepth=4 -> must reuse [108, 107, 106] and still reach 105 (not truncated at 106!).
        let (ppid108, chain108) = resolveAncestorChain(of: 108, maxDepth: 4, cache: &cache) { pid in
            fetches += 1
            return table[pid]!
        }
        XCTAssertEqual(ppid108, 107)
        XCTAssertEqual(chain108.map(\.pid), [108, 107, 106, 105])
        XCTAssertEqual(fetches, 5, "Only PID 105 should require a new fetch")

        // Cycle safety: 700 <-> 701 must terminate without infinite loop or duplicate fetch.
        var cycleCache: [pid_t: CachedProcessInfo] = [:]
        var cycleFetches = 0
        let (_, cycleChain) = resolveAncestorChain(of: 700, maxDepth: 8, cache: &cycleCache) { pid in
            cycleFetches += 1
            return pid == 700
                ? CachedProcessInfo(ppid: 701, path: "/bin/a", args: [])
                : CachedProcessInfo(ppid: 700, path: "/bin/b", args: [])
        }
        XCTAssertEqual(cycleChain.map(\.pid), [700, 701])
        XCTAssertEqual(cycleFetches, 2)

        // Invalid PIDs (<= 1) and non-positive maxDepth must never invoke fetch.
        var emptyCache: [pid_t: CachedProcessInfo] = [:]
        var invalidFetches = 0
        for badPID: pid_t in [-10, 0, 1] {
            let (p, c) = resolveAncestorChain(of: badPID, maxDepth: 8, cache: &emptyCache) { _ in
                invalidFetches += 1
                return CachedProcessInfo(ppid: 0, path: "", args: [])
            }
            XCTAssertEqual(p, 0)
            XCTAssertTrue(c.isEmpty)
        }
        let (_, zeroDepth) = resolveAncestorChain(of: 500, maxDepth: 0, cache: &emptyCache) { _ in
            invalidFetches += 1
            return CachedProcessInfo(ppid: 0, path: "", args: [])
        }
        XCTAssertTrue(zeroDepth.isEmpty)
        XCTAssertEqual(invalidFetches, 0)
    }

    // MARK: - patterns.txt (mtime, size, ino) Cache

    func testPatternFileCacheHitsWhenUnchangedAndInvalidatesOnMtimeSizeInodeAndRemoval() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("aa-pattern-cache-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let patternsURL = tmpDir.appendingPathComponent("patterns.txt")
        let readCount = OSAllocatedUnfairLock(initialState: 0)
        let cache = PatternFileCache { url in
            readCount.withLock { $0 += 1 }
            return try? String(contentsOf: url, encoding: .utf8)
        }

        func setExactMtime(_ url: URL, sec: Int, nsec: Int) {
            let times = [
                timespec(tv_sec: sec, tv_nsec: nsec),
                timespec(tv_sec: sec, tv_nsec: nsec),
            ]
            let rc = url.path.withCString { cPath in
                times.withUnsafeBufferPointer { buf in
                    utimensat(AT_FDCWD, cPath, buf.baseAddress, 0)
                }
            }
            XCTAssertEqual(rc, 0, "utimensat failed with errno \(errno)")
        }

        // 1. Missing file returns empty without reading disk.
        XCTAssertEqual(cache.load(from: patternsURL), [])
        XCTAssertEqual(cache.load(from: patternsURL), [])
        XCTAssertEqual(readCount.withLock({ $0 }), 0)

        // 2. Initial creation loads once, subsequent unchanged ticks hit cache.
        try "AlphaAgent\n".write(to: patternsURL, atomically: false, encoding: .utf8)
        setExactMtime(patternsURL, sec: 1_700_000_000, nsec: 111_000_000)

        let expectedAlpha = [PatternRule(pattern: "AlphaAgent", persistent: false)]
        XCTAssertEqual(cache.load(from: patternsURL), expectedAlpha)
        XCTAssertEqual(readCount.withLock({ $0 }), 1)

        for _ in 0..<8 {
            XCTAssertEqual(cache.load(from: patternsURL), expectedAlpha)
        }
        XCTAssertEqual(readCount.withLock({ $0 }), 1, "Unchanged patterns.txt must not be re-read across ticks")

        // 3. In-place modification with SAME size ("AlphaAgent\n" -> "BravoAgent\n", both 11 bytes)
        //    and sub-second nanosecond mtime bump invalidates immediately.
        let fd = Darwin.open(patternsURL.path, O_WRONLY | O_TRUNC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        _ = "BravoAgent\n".withCString { ptr in Darwin.write(fd, ptr, 11) }
        Darwin.close(fd)
        setExactMtime(patternsURL, sec: 1_700_000_000, nsec: 222_000_000)

        let expectedBravo = [PatternRule(pattern: "BravoAgent", persistent: false)]
        XCTAssertEqual(cache.load(from: patternsURL), expectedBravo)
        XCTAssertEqual(readCount.withLock({ $0 }), 2)
        XCTAssertEqual(cache.load(from: patternsURL), expectedBravo)
        XCTAssertEqual(readCount.withLock({ $0 }), 2)

        // 4. In-place modification changing SIZE while preserving identical mtime & inode invalidates immediately.
        let fd2 = Darwin.open(patternsURL.path, O_WRONLY | O_TRUNC)
        XCTAssertGreaterThanOrEqual(fd2, 0)
        let persistentRuleText = "persistent: LongerAgentRule\n"
        _ = persistentRuleText.withCString { ptr in Darwin.write(fd2, ptr, persistentRuleText.utf8.count) }
        Darwin.close(fd2)
        setExactMtime(patternsURL, sec: 1_700_000_000, nsec: 222_000_000)

        let expectedLonger = [PatternRule(pattern: "LongerAgentRule", persistent: true)]
        XCTAssertEqual(cache.load(from: patternsURL), expectedLonger)
        XCTAssertEqual(readCount.withLock({ $0 }), 3)

        // 5. Atomic rename replacement with IDENTICAL size AND IDENTICAL mtime (only inode changes) invalidates immediately.
        let replacementURL = tmpDir.appendingPathComponent("patterns.txt.tmp")
        let sameLenReplacement = "persistent: SwappedInodeApp\n"
        XCTAssertEqual(sameLenReplacement.utf8.count, persistentRuleText.utf8.count)
        try sameLenReplacement.write(to: replacementURL, atomically: false, encoding: .utf8)
        setExactMtime(replacementURL, sec: 1_700_000_000, nsec: 222_000_000)
        XCTAssertEqual(Darwin.rename(replacementURL.path, patternsURL.path), 0)

        let expectedSwapped = [PatternRule(pattern: "SwappedInodeApp", persistent: true)]
        XCTAssertEqual(cache.load(from: patternsURL), expectedSwapped)
        XCTAssertEqual(readCount.withLock({ $0 }), 4)

        // 6. Removing patterns.txt immediately invalidates cache without reading, and recreating reloads.
        try fm.removeItem(at: patternsURL)
        XCTAssertEqual(cache.load(from: patternsURL), [])
        XCTAssertEqual(readCount.withLock({ $0 }), 4)

        try "RecreatedAgent\n".write(to: patternsURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(cache.load(from: patternsURL), [PatternRule(pattern: "RecreatedAgent", persistent: false)])
        XCTAssertEqual(readCount.withLock({ $0 }), 5)
    }

    // MARK: - F8 Edge Cases & Watchdog Interval

    func testArcBrowserMatchingDoesNotOvermatchArcSubstrings() {
        // Non-browser binaries whose paths contain "arc" ("research", "archive", "search", "parcel", "/bin/arc")
        // must never trigger browser-only `agent-browser` / `--user-data-dir` matching.
        let nonBrowserPaths = [
            "/Users/research/projects/agent-browser/tools/ffplay",
            "/Volumes/archive/agent-browser/bin/audio-check",
            "/usr/local/bin/search-worker",
            "/opt/homebrew/bin/parcel",
            "/usr/local/bin/arc",
        ]

        for path in nonBrowserPaths {
            let res = classifyAgentProcess(
                chain: [ProcessNode(
                    pid: 900,
                    path: path,
                    args: [
                        URL(fileURLWithPath: path).lastPathComponent,
                        "--user-data-dir=/tmp/agent-browser-profile",
                        "--user-data-dir=/Users/me/Library/Application Support/BraveSoftware/Brave-Agent",
                    ]
                )],
                extraPatterns: [],
                explicitPIDs: []
            )
            XCTAssertNil(res.reason, "Non-browser path falsely matched as browser: \(path) -> \(String(describing: res.reason))")
        }

        // Actual Arc Browser and Arc Helper binaries must still classify when launched with an agent profile.
        let arcMain = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 910,
                path: "/Applications/Arc.app/Contents/MacOS/Arc",
                args: ["Arc", "--user-data-dir=/tmp/agent-browser-arc"]
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(arcMain, ClassificationResult(reason: "agent-browser", persistent: false))

        let arcHelper = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 911,
                path: "/opt/browsers/Arc Helper (Audio)",
                args: ["Arc Helper (Audio)", "--user-data-dir=/tmp/agent-browser-arc"]
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(arcHelper, ClassificationResult(reason: "agent-browser", persistent: false))
    }

    func testValidateOutputPathRejectsRelativePathsOnDaemonAndResolvesOnCLI() throws {
        // Daemon-side default (`allowRelative == false`) must reject relative, tilde, and root paths.
        for rejected in ["clip.wav", "./clip.wav", "../clip.wav", "nested/dir/clip.wav", "~/clip.wav", "/", "/.."] {
            switch validateOutputPath(rejected) {
            case .success(let unexpected):
                XCTFail("Expected daemon validateOutputPath to reject '\(rejected)', got '\(unexpected)'")
            case .failure:
                break
            }
        }

        // Daemon-side accepts and standardizes absolute file paths.
        XCTAssertEqual(
            try validateOutputPath("/tmp/agent-audio-dir/../capture.wav").get(),
            "/tmp/capture.wav"
        )

        // CLI-side (`allowRelative == true`) resolves relative and tilde paths against CWD/home,
        // while still rejecting control characters and root "/".
        let cwd = FileManager.default.currentDirectoryPath
        let expectedRel = URL(fileURLWithPath: cwd, isDirectory: true)
            .appendingPathComponent("sub/clip.wav")
            .standardizedFileURL
            .path
        XCTAssertEqual(try validateOutputPath("sub/clip.wav", allowRelative: true).get(), expectedRel)

        let expectedHome = URL(
            fileURLWithPath: FileManager.default.homeDirectoryForCurrentUser.path,
            isDirectory: true
        ).appendingPathComponent("agent-audio-test.wav").standardizedFileURL.path
        XCTAssertEqual(try validateOutputPath("~/agent-audio-test.wav", allowRelative: true).get(), expectedHome)

        XCTAssertThrowsError(try validateOutputPath("bad\nrel.wav", allowRelative: true).get())
        XCTAssertThrowsError(try validateOutputPath("/", allowRelative: true).get())
    }

    func testWatchdogIntervalRelaxedToFiveSecondsOrMore() {
        XCTAssertGreaterThanOrEqual(AgentAudioDefaults.watchdogIntervalSeconds, 5.0)
        XCTAssertLessThanOrEqual(AgentAudioDefaults.watchdogIntervalSeconds, 10.0)
    }
}
