import JavaScriptCore
import XCTest

final class KeyboardAudioTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - PCM

    func testPCMAcceptsOnlyWholeSamples() {
        XCTAssertEqual(KeyboardAudio.pcm(fromBase64: "AQACAA=="), Data([1, 0, 2, 0]))
        XCTAssertNil(KeyboardAudio.pcm(fromBase64: "AQAC"), "half a sample")
        XCTAssertNil(KeyboardAudio.pcm(fromBase64: ""))
        XCTAssertNil(KeyboardAudio.pcm(fromBase64: "not base64"))
    }

    func testLevelFollowsLoudness() {
        XCTAssertEqual(KeyboardAudio.level(of: samples(0, count: 1_600)), 0)
        XCTAssertEqual(KeyboardAudio.level(of: samples(.min, count: 1_600)), 1, accuracy: 0.001)
        // -20 dB on a scale that starts at -50.
        XCTAssertEqual(KeyboardAudio.level(of: samples(3_277, count: 1_600)), 0.6, accuracy: 0.001)
    }

    func testAudioArrivesInOrderAndIsDeletedOnceRead() throws {
        let id = UUID()
        var writer = try XCTUnwrap(KeyboardAudio.Writer(requestID: id, in: directory))
        var reader = try XCTUnwrap(KeyboardAudio.Reader(requestID: id, in: directory))
        // Past 10 a plain listing would sort by name.
        for value in 0..<12 { try writer.append(Data([UInt8(value), 0])) }
        var received: [UInt8] = []
        reader.drain { received.append($0[0]) }
        XCTAssertEqual(received, Array(0..<12))
        let folder = directory.appendingPathComponent(id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])

        try writer.append(Data([12, 0]))
        reader.drain { received.append($0[0]) }
        XCTAssertEqual(received.last, 12)
        XCTAssertEqual(reader.count, 13)
    }

    // MARK: - Fallback

    func testRecordsInKeyboardOnlyWhenOnAndNotFailed() {
        XCTAssertTrue(KeyboardCapturePolicy.recordsInKeyboard(enabled: true, failed: false))
        XCTAssertFalse(KeyboardCapturePolicy.recordsInKeyboard(enabled: false, failed: false))
        XCTAssertFalse(KeyboardCapturePolicy.recordsInKeyboard(enabled: true, failed: true))
    }

    func testCaptureFailsWithoutFirstAudioOrAfterAGap() {
        XCTAssertNil(KeyboardCapturePolicy.failure(startedAt: 100, lastAudioAt: nil, now: 102.4))
        XCTAssertEqual(KeyboardCapturePolicy.failure(startedAt: 100, lastAudioAt: nil, now: 102.6), .noStart)
        XCTAssertNil(KeyboardCapturePolicy.failure(startedAt: 100, lastAudioAt: 160, now: 161.9))
        XCTAssertEqual(KeyboardCapturePolicy.failure(startedAt: 100, lastAudioAt: 160, now: 162.1), .stalled)
    }

    func testStartCommandIsUnchangedWhileSwitchIsOff() throws {
        let command = KeyboardCommand(kind: .start, requestID: UUID(), mode: .quick)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(command), encoding: .utf8))
        XCTAssertFalse(json.contains("audioFromKeyboard"))
    }

    // MARK: - Resampler (JavaScript)

    func testResamplesToSixteenKilohertz() throws {
        XCTAssertEqual(try resample(rate: 48_000, count: 4_800), [1_600])
        // 44.1 kHz doesn't divide evenly; the tail comes with the flush.
        let sizes = try resample(rate: 44_100, count: 8_820)
        XCTAssertEqual(sizes.reduce(0, +), 3_200, accuracy: 1)
    }

    /// Bluetooth headsets may record at 8 kHz; the audio must not speed up.
    func testKeepsDurationWhenInputIsSlower() throws {
        XCTAssertEqual(try resample(rate: 8_000, count: 800), [1_600])
    }

    func testClipsInsteadOfWrapping() throws {
        let context = try makeContext()
        let result = context.evaluateScript("""
        const out = [];
        const r = makeResampler(16000, 16000, 3, s => out.push(...s));
        r.push([2, -2, 0.5]);
        out
        """)?.toArray() as? [Int]
        XCTAssertEqual(result, [32_767, -32_767, 16_383])
    }

    private func makeContext() throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "JavaScript error") }
        context.evaluateScript(WebAudioPage.resampler)
        return context
    }

    /// Chunk sizes for `count` input samples pushed 1024 at a time.
    private func resample(rate: Int, count: Int) throws -> [Int] {
        let result = try makeContext().evaluateScript("""
        const sizes = [];
        const r = makeResampler(\(rate), 16000, 1600, s => sizes.push(s.length));
        for (let left = \(count); left > 0; left -= 1024) r.push(new Float32Array(Math.min(left, 1024)).fill(0.5));
        r.flush();
        sizes
        """)
        return try XCTUnwrap(result?.toArray() as? [Int])
    }

    private func samples(_ value: Int16, count: Int) -> Data {
        [Int16](repeating: value, count: count).withUnsafeBytes { Data($0) }
    }
}
