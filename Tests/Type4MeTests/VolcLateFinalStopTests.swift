import XCTest
import os
@testable import Type4Me

/// Issue #428: the fast preset gave up on the server's final result after 3 s
/// and delivered only the sentences confirmed so far. Now only a server that has
/// gone quiet ends the wait, and the recording is recognized again. No microphone, network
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

    /// A 160 kbps link needed about 13 s. A retry would have taken 28 s more.
    func testSlowUploadIsAwaitedWhileTextKeepsArriving() async throws {
        let result = try await stop(finalAfter: .seconds(10), textEvery: .seconds(1))
        XCTAssertEqual(result.text, "前半段后半段")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(11))
    }

    func testQuietServerRetriesDespiteConfirmedText() async throws {
        let result = try await stop(finalAfter: nil, retryResult: "前半段后半段")
        XCTAssertEqual(result.text, "前半段后半段")
        XCTAssertEqual(result.retries, 1)
        XCTAssertGreaterThan(result.elapsed, .milliseconds(6500))
        XCTAssertLessThan(result.elapsed, .milliseconds(8500))
    }

    func testStreamedTextIsKeptWhenTheRetryFails() async throws {
        let result = try await stop(finalAfter: nil)
        XCTAssertEqual(result.text, "前半段")
        XCTAssertEqual(result.retries, 1)
    }

    /// Its first text arrives after release, and the final up to seconds later.
    func testShortRecordingIsAwaitedToo() async throws {
        let result = try await stop(finalAfter: .milliseconds(2500), textEvery: .milliseconds(300), short: true)
        XCTAssertEqual(result.text, "前半段后半段")
        XCTAssertEqual(result.retries, 0)
    }

    func testCustomSettingCanStillCommitOnTimeout() async throws {
        var custom = VolcTuningSettings.fast
        custom.finalWaitMs = 1000
        custom.commitOnFinalTimeout = true
        VolcRecognitionProfileStore.save(VolcRecognitionProfile(preset: .custom, custom: custom))
        let result = try await stop(finalAfter: nil, retryResult: "重试")
        XCTAssertEqual(result.text, "前半段")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(2))
    }

    /// The final cannot be complete when audio was left unsent, so the longer
    /// wait would only delay what comes next.
    func testUnsentAudioKeepsTheThreeSecondLimit() async throws {
        let sender = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        let result = try await stop(finalAfter: nil, sender: sender)
        XCTAssertLessThan(result.elapsed, .milliseconds(5500)) // 1 s upload window + 3 s
    }

    /// After the server has closed the stream no final can arrive.
    func testServerInitiatedStopDoesNotWait() async throws {
        let (session, _) = try await makeSession(finalAfter: nil)
        let start = ContinuousClock.now
        await session.ingestASREventForTesting(.completed)
        while await session.stoppedTextForTesting() == nil, ContinuousClock.now - start < .seconds(9) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(1500))
        let text = await session.stoppedTextForTesting()
        XCTAssertEqual(text, "前半段")
    }

    private func stop(
        finalAfter: Duration?, textEvery: Duration? = nil, retryResult: String? = nil,
        short: Bool = false, sender: Task<Void, Never>? = nil
    ) async throws -> (text: String?, retries: Int, elapsed: Duration) {
        let (session, retries) = try await makeSession(
            finalAfter: finalAfter, textEvery: textEvery, retryResult: retryResult, short: short, sender: sender
        )
        let start = ContinuousClock.now
        await session.stopRecording()
        let elapsed = ContinuousClock.now - start
        return (await session.stoppedTextForTesting(), retries.withLock { $0 }, elapsed)
    }

    private func makeSession(
        finalAfter: Duration?, textEvery: Duration? = nil, retryResult: String? = nil,
        short: Bool = false, sender: Task<Void, Never>? = nil
    ) async throws -> (RecognitionSession, OSAllocatedUnfairLock<Int>) {
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let session = RecognitionSession()
        await session.prepareRecordingStopForTesting(
            client: LateFinalStub(finalAfter: finalAfter, textEvery: textEvery), config: config, provider: .volcano, audioSender: sender
        ) {
            retries.withLock { $0 += 1 }
            return retryResult
        }
        // `.ready` restarts the recording clock, which makes it a short recording.
        if short {
            await session.ingestASREventForTesting(.ready)
            return (session, retries)
        }
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: ["前半段"], partialText: "", authoritativeText: "前半段", isFinal: false
        )))
        return (session, retries)
    }
}

/// Sends the complete text `finalAfter` the end packet, or never when nil, and
/// unfinished text every `textEvery` until then.
private actor LateFinalStub: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let finalAfter: Duration?
    private let textEvery: Duration?
    private var finalTask: Task<Void, Never>?
    private var textTask: Task<Void, Never>?

    init(finalAfter: Duration?, textEvery: Duration?) {
        self.textEvery = textEvery
        (stream, continuation) = AsyncStream.makeStream()
        self.finalAfter = finalAfter
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        guard let finalAfter else { return }
        if let textEvery {
            textTask = Task { [continuation] in
                while (try? await Task.sleep(for: textEvery)) != nil {
                    continuation.yield(.transcript(RecognitionTranscript(
                        confirmedSegments: ["前半段"], partialText: "后", authoritativeText: "前半段后", isFinal: false
                    )))
                }
            }
        }
        finalTask = Task { [continuation] in
            try? await Task.sleep(for: finalAfter)
            guard !Task.isCancelled else { return }
            await self.stopText()
            continuation.yield(.transcript(RecognitionTranscript(
                confirmedSegments: ["前半段后半段"], partialText: "", authoritativeText: "前半段后半段", isFinal: true
            )))
            continuation.yield(.completed)
            continuation.finish()
        }
    }
    /// Also waits for the task, which could otherwise still send its text after the final.
    private func stopText() async {
        textTask?.cancel()
        await textTask?.value
    }
    func disconnect() async {
        finalTask?.cancel()
        textTask?.cancel()
        continuation.finish()
    }
}
