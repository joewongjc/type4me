import Type4MeTransferCore
import XCTest

/// "Record in Keyboard": recognition without the app.
@MainActor
final class KeyboardDictationTests: XCTestCase {
    // MARK: - Recognition

    func testStreamingShowsTextAsItComesAndKeepsAudioFromBeforeTheConnection() async {
        let client = FakeClient(connectDelay: 0.1, onEnd: [.transcript(.make("你好世界", isFinal: true)), .completed])
        let run = SpeechRun(client: client, isStreaming: true)
        var shown: [String] = []
        run.onText = { shown.append($0) }
        run.start(config: FakeConfig(), options: ASRRequestOptions(hotwords: ["Type4Me"]))
        run.send(Data([1]))
        run.send(Data([2]))

        let outcome = await run.finish()

        XCTAssertEqual(outcome, .init(text: "你好世界", error: nil))
        XCTAssertEqual(shown, ["你好世界"])
        let received = await client.received
        XCTAssertEqual(received, [Data([1]), Data([2])])
        let hotwords = await client.hotwords
        XCTAssertEqual(hotwords, ["Type4Me"])
    }

    func testASentenceFinalDoesNotEndTheWaitWhenEverySentenceIsMarkedFinal() async {
        let client = FakeClient(
            onAudio: [.transcript(.make("第一句。", isFinal: true))],
            onEnd: [.transcript(.make("第一句。第二句。", isFinal: true)), .completed],
            onEndDelay: 0.2,
            marksEverySentenceFinal: true
        )
        let result = await outcome(client, isStreaming: true)
        XCTAssertEqual(result, .init(text: "第一句。第二句。", error: nil))
    }

    func testBatchUsesOnlyTheFinalResult() async {
        let placeholder = RecognitionEvent.transcript(.make("录音中 · 结束后识别", isFinal: false))
        let good = await outcome(FakeClient(onEnd: [placeholder, .transcript(.make("完整结果", isFinal: true)), .completed]), isStreaming: false)
        XCTAssertEqual(good, .init(text: "完整结果", error: nil))

        let silent = await outcome(FakeClient(onEnd: [placeholder, .completed]), isStreaming: false)
        XCTAssertEqual(silent, .init(text: "", error: nil), "nothing heard isn't an error")
    }

    func testAnErrorKeepsWhatWasAlreadyRecognized() async {
        let client = FakeClient(onAudio: [.transcript(.make("前半句", isFinal: false))], endError: FakeError())
        let result = await outcome(client, isStreaming: true)
        XCTAssertEqual(result.text, "前半句")
        XCTAssertNotNil(result.error)
    }

    func testAServiceThatCannotBeReachedIsAnError() async {
        let result = await outcome(FakeClient(connectError: FakeError()), isStreaming: true)
        XCTAssertEqual(result.text, "")
        XCTAssertNotNil(result.error)
    }

    func testAServiceThatNeverAnswersIsAnError() async {
        let client = FakeClient(connectDelay: 30)
        let result = await outcome(client, isStreaming: true, limits: .init(audioEnd: 0.1, final: 0.1))
        XCTAssertEqual(result.text, "")
        XCTAssertNotNil(result.error)
    }

    private func outcome(_ client: FakeClient, isStreaming: Bool, limits: SpeechRun.Limits? = nil) async -> SpeechRun.Outcome {
        let run = SpeechRun(client: client, isStreaming: isStreaming, limits: limits)
        run.start(config: FakeConfig(), options: ASRRequestOptions())
        run.send(Data([1]))
        return await run.finish()
    }

    // MARK: - Fallback

    func testAFailureGoesToTheAppOnlyWhenItCanTakeOver() {
        XCTAssertEqual(KeyboardRunPolicy.next(text: "好", error: nil, canHandOver: true), .use(isPartial: false))
        XCTAssertEqual(KeyboardRunPolicy.next(text: "", error: nil, canHandOver: true), .fail, "silence stays silence")
        XCTAssertEqual(KeyboardRunPolicy.next(text: "前半", error: "x", canHandOver: true), .handOver)
        XCTAssertEqual(KeyboardRunPolicy.next(text: "前半", error: "x", canHandOver: false), .use(isPartial: true))
        XCTAssertEqual(KeyboardRunPolicy.next(text: "", error: "x", canHandOver: false), .fail)
    }

    func testAFailedMicrophoneKeepsWhatWasRecorded() {
        XCTAssertEqual(KeyboardRunPolicy.afterCaptureFailure(chunks: 3, appReady: true), .finish)
        XCTAssertEqual(KeyboardRunPolicy.afterCaptureFailure(chunks: 0, appReady: true), .useApp)
        XCTAssertEqual(KeyboardRunPolicy.afterCaptureFailure(chunks: 0, appReady: false), .fail)
    }

    func testBatchRecordingsAreCappedForMemory() {
        XCTAssertNil(KeyboardRunPolicy.recordingLimit(isStreaming: true, service: nil))
        XCTAssertEqual(KeyboardRunPolicy.recordingLimit(isStreaming: true, service: 900), 900)
        XCTAssertEqual(KeyboardRunPolicy.recordingLimit(isStreaming: false, service: nil), 300)
        XCTAssertEqual(KeyboardRunPolicy.recordingLimit(isStreaming: false, service: 900), 300)
        XCTAssertEqual(KeyboardRunPolicy.recordingLimit(isStreaming: false, service: 60), 60)
        XCTAssertFalse(KeyboardRunPolicy.isLowOnMemory(availableMB: 0), "unknown in the simulator")
        XCTAssertTrue(KeyboardRunPolicy.isLowOnMemory(availableMB: 10))
    }

    // MARK: - Setup

    func testTheKeyboardGetsKeysOnlyWithTheSwitchAndConsent() {
        let asr = Type4MeTransferPayload.Endpoint(provider: "deepgram", fields: ["apiKey": "key"])
        func setup(enabled: Bool = true, consented: Bool = true, asr: Type4MeTransferPayload.Endpoint?) -> KeyboardSetup? {
            KeyboardSetup.allowed(enabled: enabled, consented: consented, asr: asr) {
                KeyboardSetup(asr: $0, textOutput: .init(cjkSpacing: nil, trailingPunctuation: nil, cornerQuotes: nil), asrUID: "id")
            }
        }
        XCTAssertEqual(setup(asr: asr)?.asr, asr)
        XCTAssertNil(setup(enabled: false, asr: asr))
        XCTAssertNil(setup(consented: false, asr: asr))
        XCTAssertNil(setup(asr: nil))
        XCTAssertNil(setup(asr: .init(provider: "deepgram", fields: [:])), "no usable service")
    }

    // MARK: - Inbox

    func testInboxHandsOverOnceInOrderAndKeepsTheNewest() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<(KeyboardInbox.limit + 2) {
            let item = KeyboardInbox.Item(hotword: "\(index)")
            XCTAssertTrue(KeyboardInbox.add(item, in: directory, at: start.addingTimeInterval(Double(index))))
        }
        let entry = HistoryEntry(mode: .quick, rawText: "原话", finalText: "结果", delivered: .inserted)
        XCTAssertTrue(KeyboardInbox.add(.init(entry: entry), in: directory, at: start.addingTimeInterval(1_000)))

        let items = KeyboardInbox.drain(in: directory)

        XCTAssertEqual(items.count, KeyboardInbox.limit)
        XCTAssertEqual(items.first?.hotword, "3")
        XCTAssertEqual(items.last?.entry?.finalText, "结果")
        XCTAssertTrue(KeyboardInbox.drain(in: directory).isEmpty)
    }
}

private struct FakeError: LocalizedError {
    var errorDescription: String? { "broken" }
}

private struct FakeConfig: ASRProviderConfig {
    static let provider = ASRProvider.custom
    static let displayName = "Fake"
    static let credentialFields: [CredentialField] = []
    init() {}
    init?(credentials: [String: String]) {}
    func toCredentials() -> [String: String] { [:] }
    var isValid: Bool { true }
}

private extension RecognitionTranscript {
    static func make(_ text: String, isFinal: Bool) -> RecognitionTranscript {
        RecognitionTranscript(confirmedSegments: [], partialText: "", authoritativeText: text, isFinal: isFinal)
    }
}

private actor FakeClient: SpeechRecognizer {
    private let connectDelay: Double
    private let connectError: FakeError?
    private let onAudio: [RecognitionEvent]
    private let onEnd: [RecognitionEvent]
    private let onEndDelay: Double
    private let endError: FakeError?
    nonisolated let marksEverySentenceFinal: Bool
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private(set) var received: [Data] = []
    private(set) var hotwords: [String] = []

    init(
        connectDelay: Double = 0, connectError: FakeError? = nil,
        onAudio: [RecognitionEvent] = [], onEnd: [RecognitionEvent] = [],
        onEndDelay: Double = 0, endError: FakeError? = nil, marksEverySentenceFinal: Bool = false
    ) {
        self.connectDelay = connectDelay
        self.connectError = connectError
        self.onAudio = onAudio
        self.onEnd = onEnd
        self.onEndDelay = onEndDelay
        self.endError = endError
        self.marksEverySentenceFinal = marksEverySentenceFinal
        (stream, continuation) = AsyncStream<RecognitionEvent>.makeStream()
    }

    var events: AsyncStream<RecognitionEvent> { stream }

    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {
        hotwords = options.hotwords
        if connectDelay > 0 { try await Task.sleep(for: .seconds(connectDelay)) }
        if let connectError { throw connectError }
    }

    func sendAudio(_ data: Data) async throws {
        received.append(data)
        onAudio.forEach { continuation.yield($0) }
        // Lets the reader see them before the audio ends.
        try await Task.sleep(for: .milliseconds(20))
    }

    func endAudio() async throws {
        if let endError { throw endError }
        guard onEndDelay > 0 else {
            onEnd.forEach { continuation.yield($0) }
            return
        }
        // Arrives after the client has taken all audio.
        Task {
            try? await Task.sleep(for: .seconds(onEndDelay))
            onEnd.forEach { continuation.yield($0) }
        }
    }

    func disconnect() async { continuation.finish() }
}
