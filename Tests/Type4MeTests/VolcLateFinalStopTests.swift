import XCTest
import os
@testable import Type4Me

/// Issue #428: the fast preset gave up on the server's final result after 3 s
/// and delivered only the sentences confirmed so far. No microphone, network
/// or credentials.
final class VolcLateFinalStopTests: XCTestCase {

    override func setUp() {
        super.setUp()
        let saved = UserDefaults.standard.data(forKey: VolcRecognitionProfileStore.key)
        VolcRecognitionProfileStore.save(VolcRecognitionProfile(preset: .fast, custom: nil))
        addTeardownBlock { UserDefaults.standard.set(saved, forKey: VolcRecognitionProfileStore.key) }
    }

    func testFinalLaterThanThreeSecondsIsNotLost() async throws {
        let result = try await stop(finalAfter: .milliseconds(3500))
        XCTAssertEqual(result.text, "前半段后半段")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(5), "Must return as soon as the final arrives")
    }

    func testPromptFinalReturnsRightAway() async throws {
        let result = try await stop(finalAfter: .milliseconds(200))
        XCTAssertEqual(result.text, "前半段后半段")
        XCTAssertLessThan(result.elapsed, .milliseconds(1200))
    }

    func testMissingFinalStillCommitsCurrentTextAfterSevenSeconds() async throws {
        let result = try await stop(finalAfter: nil)
        XCTAssertEqual(result.text, "前半段")
        XCTAssertGreaterThan(result.elapsed, .milliseconds(6500))
        XCTAssertLessThan(result.elapsed, .milliseconds(8500))
    }

    /// The final cannot be complete when audio was left unsent, so the longer
    /// wait would only delay what comes next.
    func testUnsentAudioKeepsTheThreeSecondLimit() async throws {
        let sender = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        let result = try await stop(finalAfter: nil, sender: sender)
        XCTAssertLessThan(result.elapsed, .milliseconds(5500)) // 1 s upload window + 3 s
    }

    /// After the server has closed the stream no final can arrive.
    func testServerInitiatedStopKeepsTheThreeSecondLimit() async throws {
        let (session, _) = try await makeSession(finalAfter: nil)
        let start = ContinuousClock.now
        await session.ingestASREventForTesting(.completed)
        while await session.stoppedTextForTesting() == nil, ContinuousClock.now - start < .seconds(9) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(4500))
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "前半段")
    }

    private func stop(
        finalAfter: Duration?, sender: Task<Void, Never>? = nil
    ) async throws -> (text: String?, retries: Int, elapsed: Duration) {
        let (session, retries) = try await makeSession(finalAfter: finalAfter, sender: sender)
        let start = ContinuousClock.now
        await session.stopRecording()
        let elapsed = ContinuousClock.now - start
        return (await session.stoppedTextForTesting(), retries.withLock { $0 }, elapsed)
    }

    private func makeSession(
        finalAfter: Duration?, sender: Task<Void, Never>? = nil
    ) async throws -> (RecognitionSession, OSAllocatedUnfairLock<Int>) {
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let session = RecognitionSession()
        await session.prepareRecordingStopForTesting(
            client: LateFinalStub(finalAfter: finalAfter), config: config, provider: .volcano, audioSender: sender
        ) {
            retries.withLock { $0 += 1 }
            return nil
        }
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: ["前半段"], partialText: "", authoritativeText: "前半段", isFinal: false
        )))
        return (session, retries)
    }
}

/// Sends the complete text `finalAfter` the end packet, or never when nil.
private actor LateFinalStub: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let finalAfter: Duration?
    private var finalTask: Task<Void, Never>?

    init(finalAfter: Duration?) {
        (stream, continuation) = AsyncStream.makeStream()
        self.finalAfter = finalAfter
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        guard let finalAfter else { return }
        finalTask = Task { [continuation] in
            try? await Task.sleep(for: finalAfter)
            guard !Task.isCancelled else { return }
            continuation.yield(.transcript(RecognitionTranscript(
                confirmedSegments: ["前半段后半段"], partialText: "", authoritativeText: "前半段后半段", isFinal: true
            )))
            continuation.yield(.completed)
            continuation.finish()
        }
    }
    func disconnect() async {
        finalTask?.cancel()
        continuation.finish()
    }
}
