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

    func testRecordingWithoutTextFailsTheRetry() async throws {
        let text = try await retry([.completed])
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

    func testAudioIsSentInRecordingSizedPacketsWithoutLosingAByte() async throws {
        let audio = Data((0..<15_001).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let client = ScriptedASRStub(replies: [.completed], staysOpen: false, finishesWithoutFinalTranscript: true)
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        _ = await RecognitionSession.recognizeWholeRecording(audio, client: client, config: config)
        let packets = await client.packets
        XCTAssertEqual(packets.map(\.count), [6400, 6400, 2201])
        XCTAssertEqual(packets.reduce(Data(), +), audio)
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
            Data(count: 6400), client: client, config: config, quietLimit: .milliseconds(300), noAnswerLimit: noAnswerLimit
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
