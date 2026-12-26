import XCTest
@testable import Type4Me

/// Issue #428: a retried recording must deliver the text a client returned, and
/// only when it is complete.
/// No microphone, network or credentials.
final class WholeRecordingRetryTests: XCTestCase {

    func testUnmarkedTextIsReturnedWhenTheStreamCompletes() async throws {
        let text = try await retry([
            .transcript(.partial("把链接")), .transcript(.confirmed("把链接发给我。")), .completed,
        ])
        XCTAssertEqual(text, "把链接发给我。")
    }

    func testStreamEndingWithoutCompletedEventIsAlsoComplete() async throws {
        let text = try await retry([.transcript(.confirmed("把链接发给我。"))])
        XCTAssertEqual(text, "把链接发给我。")
    }

    func testBlankUpdateDoesNotEraseTheText() async throws {
        let text = try await retry([.transcript(.confirmed("把链接发给我。")), .transcript(.empty), .completed])
        XCTAssertEqual(text, "把链接发给我。")
    }

    func testErrorStillFailsTheRetry() async throws {
        let text = try await retry([
            .transcript(.partial("把链接")), .error(URLError(.networkConnectionLost)), .completed,
        ])
        XCTAssertNil(text)
    }

    /// Nothing said is an answer, unlike a failure. A new attempt would not change it.
    func testRecordingWithoutSpeechReturnsAnEmptyText() async throws {
        let emptyAudio = RecognitionEvent.error(VolcProtocolError.serverError(code: VolcProtocolError.emptyAudioCode, message: nil))
        for replies in [[.completed], [.transcript(.final([])), .completed], [emptyAudio, .completed]] {
            let text = try await retry(replies)
            XCTAssertEqual(text, "")
        }
        // The service heard something, or it cannot tell a lost connection from the end.
        for replies in [[.transcript(.partial("把链接")), .transcript(.final([])), .completed],
                        [.transcript(.partial("把链接")), emptyAudio, .completed]] {
            let text = try await retry(replies)
            XCTAssertNil(text)
        }
        let text = try await retry([.completed], finishesWithoutFinal: false)
        XCTAssertNil(text)
    }

    /// Deepgram and Bailian can send an empty sentence for the silence before the speech.
    func testEmptySentenceBeforeTheConnectionHangsIsNotSilence() async throws {
        let ended = try await retry([.transcript(.final([])), .completed], finishesWithoutFinal: false)
        XCTAssertEqual(ended, "")
        let hanging = try await retry([.transcript(.final([]))], finishesWithoutFinal: false, staysOpen: true)
        XCTAssertNil(hanging)
    }

    /// Volcano reports it as well when no audio arrives for a while.
    func testEmptyAudioDuringTheUploadIsNotSilence() async throws {
        let emptyAudio = RecognitionEvent.error(VolcProtocolError.serverError(code: VolcProtocolError.emptyAudioCode, message: nil))
        let text = try await retry(SlowUploadStub(duringUpload: { $0 == 2 ? emptyAudio : nil }, atEnd: []))
        XCTAssertNil(text)
    }

    /// Several other clients emit `.completed` after a lost connection too.
    func testOtherClientsStillNeedAFinalMarker() async throws {
        let cut = try await retry([.transcript(.partial("把链接")), .completed], finishesWithoutFinal: false)
        XCTAssertNil(cut)
        let final = RecognitionTranscript(
            confirmedSegments: ["把链接发给我。"], partialText: "", authoritativeText: "把链接发给我。", isFinal: true
        )
        let text = try await retry([.transcript(final), .completed], finishesWithoutFinal: false)
        XCTAssertEqual(text, "把链接发给我。")
    }

    /// Bailian, Baidu, Deepgram and AssemblyAI mark every sentence as final.
    func testAllSentencesAreReturnedWhenEachOneIsFinal() async throws {
        let text = try await retry([
            .transcript(.final(["第一句。"])),
            .transcript(.final(["第一句。", "第二句。"])),
            .transcript(.final(["第一句。", "第二句。", "第三句。"])),
            .completed,
        ], finishesWithoutFinal: false)
        XCTAssertEqual(text, "第一句。第二句。第三句。")
    }

    func testErrorAfterTheFirstSentenceFailsTheRetry() async throws {
        let text = try await retry([
            .transcript(.final(["第一句。"])), .error(URLError(.networkConnectionLost)), .completed,
        ], finishesWithoutFinal: false)
        XCTAssertNil(text)
    }

    func testFinalTextIsReturnedWhenTheStreamNeverCompletes() async throws {
        let start = ContinuousClock.now
        let text = try await retry(
            [.transcript(.final(["第一句。"]))], finishesWithoutFinal: false, staysOpen: true
        )
        XCTAssertEqual(text, "第一句。")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    /// Offline, a retry used to keep the user waiting for 90 s.
    func testRetryWithoutAnswerGivesUpAndReturnsNoHalfText() async throws {
        for replies in [[], [.transcript(.partial("把链接"))]] as [[RecognitionEvent]] {
            let start = ContinuousClock.now
            let text = try await retry(replies, staysOpen: true, noAnswerLimit: .milliseconds(300))
            XCTAssertNil(text)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        }
    }

    /// A long recording on a slow link takes longer to send than the limit.
    func testUploadLongerThanTheLimitIsKeptAliveByArrivingText() async throws {
        let client = SlowUploadStub(duringUpload: { .transcript(.partial("第\($0)段")) }, atEnd: [.transcript(.final(["完整"])), .completed])
        let text = try await retry(client, noAnswerLimit: .milliseconds(500))
        XCTAssertEqual(text, "完整")
        let sent = await client.sent
        XCTAssertEqual(sent, 40)
    }

    func testUploadWithoutAnyTextStillGivesUp() async throws {
        let client = SlowUploadStub(duringUpload: { _ in nil }, atEnd: [.transcript(.final(["完整"])), .completed])
        let text = try await retry(client, noAnswerLimit: .milliseconds(300))
        XCTAssertNil(text)
        let sent = await client.sent
        XCTAssertLessThan(sent, 40)
    }

    /// The quiet time after a final sentence only counts once all audio is out.
    func testSentenceFinalDuringUploadDoesNotCutTheRest() async throws {
        let client = SlowUploadStub(
            duringUpload: { $0 == 1 ? .transcript(.final(["第一句。"])) : nil },
            atEnd: [.transcript(.final(["第一句。", "第二句。"]))]
        )
        let text = try await retry(client)
        XCTAssertEqual(text, "第一句。第二句。")
    }

    func testFinalBeforeTheUploadEndsIsReturnedWhenNothingFollows() async throws {
        let client = SlowUploadStub(duringUpload: { $0 == 1 ? .transcript(.final(["第一句。"])) : nil }, atEnd: [])
        let start = ContinuousClock.now
        let text = try await retry(client)
        XCTAssertEqual(text, "第一句。")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
    }

    func testStreamEndingDuringTheUploadIsNotComplete() async throws {
        for text in [RecognitionTranscript.partial("前半"), .final(["前半。"])] {
            let client = SlowUploadStub(
                duringUpload: { $0 == 1 ? .transcript(text) : $0 == 2 ? .completed : nil }, atEnd: []
            )
            let result = try await retry(client)
            XCTAssertNil(result)
            let sent = await client.sent
            XCTAssertLessThan(sent, 40, "Must stop sending as well")
        }
    }

    func testFailedSendFailsTheRetryAtOnce() async throws {
        let client = SlowUploadStub(
            duringUpload: { $0 == 1 ? .transcript(.final(["第一句。"])) : nil }, atEnd: [], failsAtPacket: 3
        )
        let start = ContinuousClock.now
        let text = try await retry(client)
        XCTAssertNil(text)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    func testCancellationStopsTheUpload() async throws {
        let client = SlowUploadStub(duringUpload: { .transcript(.partial("第\($0)段")) }, atEnd: [])
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let task = Task {
            await RecognitionSession.recognizeWholeRecording(Data(count: 6400 * 40), client: client, config: config, options: ASRRequestOptions(), noAnswerLimit: nil)
        }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let text = await task.value
        XCTAssertNil(text)
        let sent = await client.sent
        XCTAssertLessThan(sent, 40)
    }

    /// 40 packets at 25 ms each, so the upload takes at least a second.
    private func retry(_ client: SlowUploadStub, noAnswerLimit: Duration? = nil) async throws -> String? {
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        return await RecognitionSession.recognizeWholeRecording(
            Data(count: 6400 * 40), client: client, config: config, options: ASRRequestOptions(),
            quietLimit: .milliseconds(300), noAnswerLimit: noAnswerLimit
        )
    }

    func testAudioIsSentInRecordingSizedPacketsWithoutLosingAByte() async throws {
        let audio = Data((0..<15_001).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let client = ScriptedASRStub(replies: [.completed], staysOpen: false, finishesWithoutFinalTranscript: true)
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        _ = await RecognitionSession.recognizeWholeRecording(audio, client: client, config: config, options: ASRRequestOptions(), noAnswerLimit: nil)
        let packets = await client.packets
        XCTAssertEqual(packets.map(\.count), [6400, 6400, 2201])
        XCTAssertEqual(packets.reduce(Data(), +), audio)
    }

    func testOnlyVolcanoGivesUpWithoutAnAnswer() {
        for provider in ASRProvider.allCases {
            XCTAssertEqual(RecognitionSession.retryNoAnswerLimit(for: provider), provider == .volcano ? .seconds(30) : nil)
        }
    }

    func testOnlyVolcanoCanFinishWithoutFinalMarker() {
        XCTAssertTrue(VolcASRClient().finishesWithoutFinalTranscript)
        XCTAssertFalse(BailianASRClient().finishesWithoutFinalTranscript)
        XCTAssertFalse(DeepgramASRClient().finishesWithoutFinalTranscript)
    }

    private func retry(
        _ replies: [RecognitionEvent], finishesWithoutFinal: Bool = true, staysOpen: Bool = false,
        noAnswerLimit: Duration? = nil
    ) async throws -> String? {
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let client = ScriptedASRStub(
            replies: replies, staysOpen: staysOpen, finishesWithoutFinalTranscript: finishesWithoutFinal
        )
        let text = await RecognitionSession.recognizeWholeRecording(
            Data(count: 6400), client: client, config: config, options: ASRRequestOptions(),
            quietLimit: .milliseconds(300), noAnswerLimit: noAnswerLimit
        )
        let disconnects = await client.disconnects
        XCTAssertGreaterThanOrEqual(disconnects, 1)
        return text
    }
}

private extension RecognitionTranscript {
    static func final(_ sentences: [String]) -> Self {
        .init(confirmedSegments: sentences, partialText: "", authoritativeText: sentences.joined(), isFinal: true)
    }
    static func partial(_ text: String) -> Self {
        .init(confirmedSegments: [], partialText: text, authoritativeText: text, isFinal: false)
    }
    static func confirmed(_ text: String) -> Self {
        .init(confirmedSegments: [text], partialText: "", authoritativeText: text, isFinal: false)
    }
}

/// Plays back `replies` after the end packet and then ends the stream, unless
/// `staysOpen` is set.
private actor ScriptedASRStub: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let replies: [RecognitionEvent]
    private let staysOpen: Bool
    nonisolated let finishesWithoutFinalTranscript: Bool
    private(set) var disconnects = 0
    private(set) var packets: [Data] = []

    init(replies: [RecognitionEvent], staysOpen: Bool, finishesWithoutFinalTranscript: Bool) {
        (stream, continuation) = AsyncStream.makeStream()
        self.replies = replies
        self.staysOpen = staysOpen
        self.finishesWithoutFinalTranscript = finishesWithoutFinalTranscript
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws { packets.append(data) }
    func endAudio() async throws {
        for reply in replies { continuation.yield(reply) }
        if !staysOpen { continuation.finish() }
    }
    func disconnect() async {
        disconnects += 1
        continuation.finish()
    }
}

/// Takes 25 ms per packet and answers while it is still receiving audio.
private actor SlowUploadStub: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let duringUpload: @Sendable (Int) -> RecognitionEvent?
    private let atEnd: [RecognitionEvent]
    private let failsAtPacket: Int?
    nonisolated let finishesWithoutFinalTranscript = true
    private var disconnected = false
    private(set) var sent = 0

    init(
        duringUpload: @escaping @Sendable (Int) -> RecognitionEvent?, atEnd: [RecognitionEvent], failsAtPacket: Int? = nil
    ) {
        (stream, continuation) = AsyncStream.makeStream()
        self.duringUpload = duringUpload
        self.atEnd = atEnd
        self.failsAtPacket = failsAtPacket
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {
        try? await Task.sleep(for: .milliseconds(25))
        // Like the real clients, which send nothing once disconnected.
        guard !disconnected else { return }
        sent += 1
        if sent == failsAtPacket { throw URLError(.networkConnectionLost) }
        guard let event = duringUpload(sent) else { return }
        continuation.yield(event)
        if case .completed = event { continuation.finish() }
    }
    func endAudio() async throws {
        for event in atEnd { continuation.yield(event) }
    }
    func disconnect() async {
        disconnected = true
        continuation.finish()
    }
}
