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

    func testOnlyVolcanoCanFinishWithoutFinalMarker() {
        XCTAssertTrue(VolcASRClient().finishesWithoutFinalTranscript)
        XCTAssertFalse(BailianASRClient().finishesWithoutFinalTranscript)
        XCTAssertFalse(DeepgramASRClient().finishesWithoutFinalTranscript)
    }

    private func retry(_ replies: [RecognitionEvent], finishesWithoutFinal: Bool = true) async throws -> String? {
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let client = ScriptedASRStub(replies: replies, finishesWithoutFinalTranscript: finishesWithoutFinal)
        let text = await RecognitionSession.recognizeWholeRecording(Data(count: 6400), client: client, config: config)
        let disconnects = await client.disconnects
        XCTAssertEqual(disconnects, 1)
        return text
    }
}

private extension RecognitionTranscript {
    static func partial(_ text: String) -> Self {
        .init(confirmedSegments: [], partialText: text, authoritativeText: text, isFinal: false)
    }
    static func confirmed(_ text: String) -> Self {
        .init(confirmedSegments: [text], partialText: "", authoritativeText: text, isFinal: false)
    }
}

/// Plays back `replies` after the end packet and then ends the stream.
private actor ScriptedASRStub: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let replies: [RecognitionEvent]
    nonisolated let finishesWithoutFinalTranscript: Bool
    private(set) var disconnects = 0

    init(replies: [RecognitionEvent], finishesWithoutFinalTranscript: Bool) {
        (stream, continuation) = AsyncStream.makeStream()
        self.replies = replies
        self.finishesWithoutFinalTranscript = finishesWithoutFinalTranscript
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        for reply in replies { continuation.yield(reply) }
        continuation.finish()
    }
    func disconnect() async {
        disconnects += 1
        continuation.finish()
    }
}
