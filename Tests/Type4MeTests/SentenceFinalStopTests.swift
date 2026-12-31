import XCTest
import os
@testable import Type4Me

/// Some services mark every sentence as final. A final from before the release
/// was taken as the end of the text, so words spoken after a pause were lost
/// when the key was let go before they had been recognized. No microphone,
/// network or credentials.
final class SentenceFinalStopTests: XCTestCase {

    func testWordsAfterAPauseAreKept() async throws {
        let result = try await stop(replies: [["第一句。", "第二句。"]])
        XCTAssertEqual(result.text, "第一句。第二句。")
        XCTAssertEqual(result.retries, 0)
    }

    /// The first final after release may still belong to earlier audio.
    func testFinalAfterReleaseDoesNotEndTheWait() async throws {
        let result = try await stop(replies: [["第一句。", "第二句。"], ["第一句。", "第二句。", "第三句。"]])
        XCTAssertEqual(result.text, "第一句。第二句。第三句。")
        XCTAssertEqual(result.retries, 0)
    }

    /// The first text of a short recording arrives after release.
    func testShortRecordingKeepsEverySentence() async throws {
        let result = try await stop(replies: [["第一句。"], ["第一句。", "第二句。"]], short: true)
        XCTAssertEqual(result.text, "第一句。第二句。")
        XCTAssertEqual(result.retries, 0)
    }

    func testNothingNewReturnsWhenTheStreamEnds() async throws {
        let result = try await stop(replies: [])
        XCTAssertEqual(result.text, "第一句。")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(1))
    }

    func testServerThatNeverEndsKeepsTheText() async throws {
        let result = try await stop(replies: [], completes: false)
        XCTAssertEqual(result.text, "第一句。")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .milliseconds(8500)) // 2 s + 5 s drain
    }

    /// After Escape the wait for later words counts towards the 3 seconds that a
    /// cancelled recording has, and the next recording ends it at once.
    func testEscapeLimitsTheWaitForLaterWords() async throws {
        let words = try await stop(replies: [["第一句。", "第二句。"]], pressesEscape: true)
        XCTAssertEqual(words.text, "第一句。第二句。")
        XCTAssertLessThan(words.elapsed, .seconds(1))

        let silent = try await stop(replies: [], completes: false, pressesEscape: true)
        XCTAssertEqual(silent.text, "第一句。")
        XCTAssertEqual(silent.retries, 0)
        XCTAssertGreaterThan(silent.elapsed, .milliseconds(2900))
        XCTAssertLessThan(silent.elapsed, .milliseconds(3700))

        let next = try await stop(replies: [], completes: false, pressesEscape: true, nextRecordingAfter: .milliseconds(370))
        XCTAssertEqual(next.text, "第一句。")
        XCTAssertEqual(next.retries, 0)
        XCTAssertLessThan(next.elapsed, .milliseconds(870))
    }

    func testOtherClientsStillEndOnTheirFinal() async throws {
        let result = try await stop(replies: [], completes: false, marksEverySentenceFinal: false)
        XCTAssertEqual(result.text, "第一句。")
        XCTAssertLessThan(result.elapsed, .seconds(1))
    }

    func testClientsThatMarkEverySentenceFinal() {
        let affected: [any SpeechRecognizer] = [
            DeepgramASRClient(), BailianASRClient(), SonioxASRClient(),
            AssemblyAIASRClient(), BaiduASRClient(), CartesiaASRClient(),
        ]
        for client in affected {
            XCTAssertTrue(client.marksEverySentenceFinal, "\(type(of: client))")
        }
        XCTAssertFalse(VolcASRClient().marksEverySentenceFinal)
    }

    /// `replies` are the confirmed sentences of each final sent after the end packet.
    private func stop(
        replies: [[String]], completes: Bool = true, marksEverySentenceFinal: Bool = true, short: Bool = false,
        pressesEscape: Bool = false, nextRecordingAfter: Duration? = nil
    ) async throws -> (text: String?, retries: Int, elapsed: Duration) {
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let config = try XCTUnwrap(DeepgramASRConfig(credentials: ["apiKey": "test-not-used"]))
        let session = RecognitionSession()
        await session.prepareRecordingStopForTesting(
            client: SentenceFinalStub(
                replies: replies, completes: completes, marksEverySentenceFinal: marksEverySentenceFinal
            ),
            config: config, provider: .deepgram
        ) {
            retries.withLock { $0 += 1 }
            return nil
        }
        if short {
            // `.ready` restarts the recording clock, which makes it a short recording.
            await session.ingestASREventForTesting(.ready)
        } else {
            await session.ingestASREventForTesting(.transcript(.sentences(["第一句。"])))
        }
        let start = ContinuousClock.now
        if pressesEscape { await session.abortInjection() }
        if let nextRecordingAfter {
            Task {
                try await Task.sleep(for: nextRecordingAfter)
                await session.finishCancelledRecordingEarly()
            }
        }
        await session.stopRecording()
        let elapsed = ContinuousClock.now - start
        return (await session.stoppedTextForTesting(), retries.withLock { $0 }, elapsed)
    }
}

private extension RecognitionTranscript {
    static func sentences(_ sentences: [String]) -> RecognitionTranscript {
        RecognitionTranscript(
            confirmedSegments: sentences, partialText: "", authoritativeText: sentences.joined(), isFinal: true
        )
    }
}

/// Sends its finals 200 ms apart once the end packet is in, then ends the stream.
private actor SentenceFinalStub: SpeechRecognizer {
    nonisolated let marksEverySentenceFinal: Bool
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let replies: [[String]]
    private let completes: Bool

    init(replies: [[String]], completes: Bool, marksEverySentenceFinal: Bool) {
        (stream, continuation) = AsyncStream.makeStream()
        self.replies = replies
        self.completes = completes
        self.marksEverySentenceFinal = marksEverySentenceFinal
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        Task { [continuation, replies, completes] in
            for reply in replies {
                try? await Task.sleep(for: .milliseconds(200))
                continuation.yield(.transcript(.sentences(reply)))
            }
            guard completes else { return }
            try? await Task.sleep(for: .milliseconds(200))
            continuation.yield(.completed)
            continuation.finish()
        }
    }
    func disconnect() async { continuation.finish() }
}
