import AgentAudioCore
import CoreAudio
import CRingBuffer
import Foundation
import XCTest

final class AgentAudioCoreTests: XCTestCase {

    // MARK: - KERN_PROCARGS2 Parsing (Regression: Empty Arg envp Leak)

    func testParseProcArgs2DoesNotLeakEnvpOnEmptyArg() {
        // Construct a synthetic KERN_PROCARGS2 buffer:
        // argc = 3, exec_path = "/usr/bin/mytool", padding NULs,
        // argv = ["mytool", "", "tail"], envp = ["AGENT_SENTINEL=Brave-Agent"]
        var buf = Data()
        var argc: Int32 = 3
        withUnsafeBytes(of: &argc) { buf.append(contentsOf: $0) }
        buf.append(contentsOf: "/usr/bin/mytool\0\0\0".utf8)
        buf.append(contentsOf: "mytool\0\0tail\0".utf8)
        buf.append(contentsOf: "AGENT_SENTINEL=Brave-Agent\0".utf8)

        let args = buf.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            return parseProcArgs2(ptr)
        }
        XCTAssertEqual(args, ["mytool", "", "tail"])
        XCTAssertFalse(args.contains(where: { $0.contains("Brave-Agent") }))
    }

    func testParseProcArgs2PreservesInvalidUTF8Args() {
        var buf = Data()
        var argc: Int32 = 2
        withUnsafeBytes(of: &argc) { buf.append(contentsOf: $0) }
        buf.append(contentsOf: "/bin/app\0".utf8)
        buf.append(contentsOf: "app\0".utf8)
        buf.append(contentsOf: "--user-data-dir=/tmp/".utf8)
        buf.append(contentsOf: [0xFF, 0xFE])
        buf.append(contentsOf: "/playwright_chromiumdev_profile\0".utf8)

        let args = buf.withUnsafeBytes { raw in
            parseProcArgs2(raw.bindMemory(to: UInt8.self))
        }
        XCTAssertEqual(args.count, 2)
        XCTAssertTrue(args[1].contains("playwright_chromiumdev_profile"))
    }

    func testParseProcArgs2RejectsInvalidArgc() {
        var buf = Data()
        var argc: Int32 = -5
        withUnsafeBytes(of: &argc) { buf.append(contentsOf: $0) }
        buf.append(contentsOf: "/bin/app\0app\0".utf8)

        let args = buf.withUnsafeBytes { raw in
            parseProcArgs2(raw.bindMemory(to: UInt8.self))
        }
        XCTAssertEqual(args, [])
    }

    // MARK: - Pattern Parsing

    func testParsePatternsHandlesCommentsCRLFAndPersistentPrefix() {
        let text = """
        # Comment line
        \r
          MyCustomAgentBrowser  \r
        persistent: BraveSoftware/Custom-Agent
        PERSISTENT:   DedicatedChrome
        # Another comment
        persistent:
        """
        let rules = parsePatterns(text)
        XCTAssertEqual(rules, [
            PatternRule(pattern: "MyCustomAgentBrowser", persistent: false),
            PatternRule(pattern: "BraveSoftware/Custom-Agent", persistent: true),
            PatternRule(pattern: "DedicatedChrome", persistent: true),
        ])
    }

    // MARK: - Process Classification (Positives & Strict Negatives)

    func testClassifyMatchesPlaywrightAndPuppeteerAndSelenium() {
        let pw = classifyAgentProcess(
            chain: [ProcessNode(pid: 200, path: "/Users/me/Library/Caches/ms-playwright/webkit-2000/WebKit.GPU", args: [])],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(pw, ClassificationResult(reason: "ms-playwright", persistent: false))

        let cft = classifyAgentProcess(
            chain: [ProcessNode(pid: 201, path: "/tmp/Chrome for Testing.app/Contents/MacOS/Chrome for Testing", args: [])],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(cft, ClassificationResult(reason: "chrome-for-testing", persistent: false))

        let pup = classifyAgentProcess(
            chain: [ProcessNode(pid: 202, path: "/Users/me/.cache/puppeteer/chrome/mac/Google Chrome", args: [])],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(pup, ClassificationResult(reason: "puppeteer-cache", persistent: false))

        let ff = classifyAgentProcess(
            chain: [ProcessNode(pid: 203, path: "/Applications/Firefox.app/Contents/MacOS/firefox", args: ["-profile", "/tmp/rust_mozprofile123"])],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(ff, ClassificationResult(reason: "selenium-firefox", persistent: false))
    }

    func testClassifyMatchesGrandchildViaExplicitPID() {
        let chain = [
            ProcessNode(pid: 500, path: "/Applications/Google Chrome.app/Contents/Helpers/Helper", args: ["--type=utility"]),
            ProcessNode(pid: 400, path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", args: []),
            ProcessNode(pid: 300, path: "/usr/local/bin/node", args: ["node", "run-test.mjs"]),
        ]
        let res = classifyAgentProcess(chain: chain, extraPatterns: [], explicitPIDs: [300])
        XCTAssertEqual(res, ClassificationResult(reason: "explicit-pid", persistent: false))
    }

    func testClassifyExactEnableAutomationDoesNotMatchURL() {
        let userChromeWithURL = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 600,
                path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                args: ["Google Chrome", "https://example.com/search?q=--enable-automation"]
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertNil(userChromeWithURL.reason)

        let automatedChrome = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 601,
                path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                args: ["Google Chrome", "--enable-automation", "https://example.com"]
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(automatedChrome.reason, "enable-automation")
    }

    func testClassifyNeverFalseMutesPersonalAppsOrAgentBrowserPathInPlayer() {
        let ffplayOnRepo = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 700,
                path: "/opt/homebrew/bin/ffplay",
                args: ["ffplay", "/Users/me/code/agent-browser/demo.mp4"]
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertNil(ffplayOnRepo.reason)

        let personalChrome = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 701,
                path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                args: ["Google Chrome", "https://github.com/org/agent-browser"]
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertNil(personalChrome.reason)

        let safariWebKit = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 702,
                path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU",
                args: []
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertNil(safariWebKit.reason)
    }

    func testClassifyBraveAgentPersistentProfile() {
        let braveAgent = classifyAgentProcess(
            chain: [ProcessNode(
                pid: 800,
                path: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
                args: ["Brave Browser", "--user-data-dir=/Users/me/Library/Application Support/BraveSoftware/Brave-Agent"]
            )],
            extraPatterns: [],
            explicitPIDs: []
        )
        XCTAssertEqual(braveAgent, ClassificationResult(reason: "brave-agent", persistent: true))
    }

    // MARK: - WAV Header & RIFF Bounds

    func testWAVHeaderLayoutAndRIFFLimit() throws {
        let header = try makeWAVHeader(dataBytes: 192_000, sampleRate: 48_000, channels: 2)
        XCTAssertEqual(header.count, 44)
        XCTAssertEqual(String(data: header[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: header[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: header[12..<16], encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: header[36..<40], encoding: .ascii), "data")

        let riffSize = header[4..<8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        XCTAssertEqual(riffSize, 36 + 192_000)

        XCTAssertThrowsError(try makeWAVHeader(dataBytes: UInt32.max, sampleRate: 48_000, channels: 2)) { err in
            XCTAssertEqual(err as? WAVError, .dataSizeOverflow(UInt64(UInt32.max)))
        }
        XCTAssertThrowsError(try makeWAVHeader(dataBytes: 0, sampleRate: 0, channels: 2))
        XCTAssertThrowsError(try makeWAVHeader(dataBytes: 0, sampleRate: 48_000, channels: 0))
    }

    // MARK: - Lock-Free Ring Buffer & Float32 -> PCM16 Sanitization

    func testFloat32ToPCM16SanitizesNaNAndInfAndRounds() {
        XCTAssertEqual(aa_float32_to_pcm16(.nan), 0)
        XCTAssertEqual(aa_float32_to_pcm16(.infinity), 0)
        XCTAssertEqual(aa_float32_to_pcm16(-.infinity), 0)
        XCTAssertEqual(aa_float32_to_pcm16(1.5), 32767)
        XCTAssertEqual(aa_float32_to_pcm16(-1.5), -32767)
        XCTAssertEqual(aa_float32_to_pcm16(0.5), 16384)
        XCTAssertEqual(aa_float32_to_pcm16(-0.5), -16384)
    }

    func testRingBufferWraparoundAndFormatChangeDetection() {
        guard let ring = aa_ring_create(1024) else {
            XCTFail("ring create failed")
            return
        }
        defer { aa_ring_destroy(ring) }

        aa_ring_reset(ring, true)
        XCTAssertTrue(aa_ring_check_or_set_format(ring, 48_000, 2))
        XCTAssertTrue(aa_ring_check_or_set_format(ring, 48_000, 2))
        XCTAssertFalse(aa_ring_check_or_set_format(ring, 44_100, 2))
        XCTAssertTrue(aa_ring_format_changed(ring))

        // Wraparound test across 1024-sample ring.
        aa_ring_reset(ring, true)
        let chunk: [Float] = (0..<600).map { Float($0 % 2 == 0 ? 0.25 : -0.25) }
        let pushed1 = chunk.withUnsafeBufferPointer { buf in
            aa_ring_push_float32_interleaved(ring, buf.baseAddress, 300, 2)
        }
        XCTAssertEqual(pushed1, 300)

        var out = [Int16](repeating: 0, count: 400)
        let popped1 = out.withUnsafeMutableBufferPointer { buf in
            aa_ring_pop_pcm16(ring, buf.baseAddress, 400)
        }
        XCTAssertEqual(popped1, 400)

        // Second push wraps around end of ring buffer.
        let pushed2 = chunk.withUnsafeBufferPointer { buf in
            aa_ring_push_float32_interleaved(ring, buf.baseAddress, 300, 2)
        }
        XCTAssertEqual(pushed2, 300)

        var out2 = [Int16](repeating: 0, count: 800)
        let popped2 = out2.withUnsafeMutableBufferPointer { buf in
            aa_ring_pop_pcm16(ring, buf.baseAddress, 800)
        }
        XCTAssertEqual(popped2, 800)
        XCTAssertEqual(out2[0], 8192)
        XCTAssertEqual(out2[1], -8192)
    }

    func testAudioRecorderEndToEndWAVAndNaNSafety() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wavURL = tmpDir.appendingPathComponent("tone.wav")
        let recorder = AudioRecorder()
        try recorder.start(path: wavURL.path, sampleRate: 48_000, channels: 2, target: nil)
        recorder.noteMutedPIDs([4242])

        // Synthesize 4800 frames (0.1s) of 0.1 amplitude interleaved stereo with injected NaN and +Inf.
        var samples = [Float](repeating: 0.1, count: 4800 * 2)
        samples[10] = .nan
        samples[11] = .infinity
        samples[12] = -.infinity

        let asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        samples.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            withUnsafePointer(to: &abl) { ptr in
                recorder.consume(bufferList: ptr, format: asbd)
            }
        }

        let res = try XCTUnwrap(recorder.stop())
        XCTAssertTrue(res.ok, "Unexpected error: \(res.error ?? "")")
        XCTAssertEqual(res.frames, 4800)
        XCTAssertEqual(res.sampleRate, 48_000)
        XCTAssertEqual(res.channels, 2)
        XCTAssertEqual(res.mutedPIDs, [4242])
        XCTAssertNotNil(res.peakDB)
        XCTAssertNotNil(res.rmsDB)
        // 0.1 amplitude is -20.0 dB.
        XCTAssertEqual(res.peakDB ?? 0, -20.0, accuracy: 0.2)
        XCTAssertEqual(res.rmsDB ?? 0, -20.0, accuracy: 0.2)

        let fileData = try Data(contentsOf: wavURL)
        XCTAssertEqual(fileData.count, 44 + 4800 * 2 * 2)
    }

    // MARK: - Input Validation & Protocol

    func testValidatorsRejectBadPIDDurationAndPaths() {
        XCTAssertThrowsError(try validatePID("0", selfPID: 999).get())
        XCTAssertThrowsError(try validatePID("1", selfPID: 999).get())
        XCTAssertThrowsError(try validatePID("-42", selfPID: 999).get())
        XCTAssertThrowsError(try validatePID("999", selfPID: 999).get())
        XCTAssertThrowsError(try validatePID("abc", selfPID: 999).get())
        XCTAssertEqual(try? validatePID("1234", selfPID: 999).get(), 1234)

        XCTAssertThrowsError(try validateDuration("inf").get())
        XCTAssertThrowsError(try validateDuration("nan").get())
        XCTAssertThrowsError(try validateDuration("-1").get())
        XCTAssertThrowsError(try validateDuration("0.05").get())
        XCTAssertThrowsError(try validateDuration("999999").get())
        XCTAssertEqual(try? validateDuration("3.5").get(), 3.5)

        XCTAssertThrowsError(try validateOutputPath("").get())
        XCTAssertThrowsError(try validateOutputPath("/tmp/bad\tpath.wav").get())
        XCTAssertThrowsError(try validateOutputPath("/tmp/bad\npath.wav").get())
        XCTAssertEqual(try? validateOutputPath("/tmp/ok.wav").get(), "/tmp/ok.wav")
    }

    func testControlRequestJSONRoundTrip() throws {
        let req = ControlRequest(command: "record-start", pid: 4321, path: "/tmp/my clip.wav", maxSeconds: 10.0)
        let data = try JSONEncoder().encode(req)
        let decoded = try JSONDecoder().decode(ControlRequest.self, from: data)
        XCTAssertEqual(decoded, req)
    }
}
