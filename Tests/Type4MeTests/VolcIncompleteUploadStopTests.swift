import XCTest
import os
@testable import Type4Me

/// Issue #428: audio still queued when the post-release upload window closes is
/// never recognized, so the stop flow has to re-recognize the whole recording.
/// No microphone, network or credentials.
final class VolcIncompleteUploadStopTests: XCTestCase {

    override func setUp() {
        super.setUp()
        let saved = UserDefaults.standard.data(forKey: VolcRecognitionProfileStore.key)
        VolcRecognitionProfileStore.save(VolcRecognitionProfile(preset: .fast, custom: nil))
        addTeardownBlock { UserDefaults.standard.set(saved, forKey: VolcRecognitionProfileStore.key) }
    }

    func testUnsentAudioRetriesWholeRecordingDespiteConfirmedText() async throws {
        let result = try await stop(uploadTime: .seconds(30), confirmed: "前半段", retryResult: "前半段后半段")
        XCTAssertEqual(result.retries, 1)
        XCTAssertEqual(result.text, "前半段后半段")
    }

    func testUnsentAudioKeepsStreamedTextWhenRetryFails() async throws {
        let result = try await stop(uploadTime: .seconds(30), confirmed: "前半段", retryResult: nil)
        XCTAssertEqual(result.retries, 1)
        XCTAssertEqual(result.text, "前半段")
    }

    func testShortRecordingWithUnsentAudioIsRetriedInsteadOfTreatedAsSilence() async throws {
        let result = try await stop(
            uploadTime: .seconds(30), confirmed: nil, retryResult: "好的", shortRecording: true
        )
        XCTAssertEqual(result.retries, 1)
        XCTAssertEqual(result.text, "好的")
    }

    func testAudioSentWithinTheWindowDoesNotRetry() async throws {
        let result = try await stop(uploadTime: .milliseconds(300), confirmed: "前半段", retryResult: "重试")
        XCTAssertEqual(result.retries, 0)
        XCTAssertEqual(result.text, "前半段")
    }

    private func stop(
        uploadTime: Duration, confirmed: String?, retryResult: String?, shortRecording: Bool = false
    ) async throws -> (text: String?, retries: Int) {
        let sender = Task<Void, Never> { try? await Task.sleep(for: uploadTime) }
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let session = RecognitionSession()
        // The server can only finalize the audio it received.
        await session.prepareRecordingStopForTesting(
            client: ReceivedAudioStub(finalText: confirmed), config: config, provider: .volcano, audioSender: sender
        ) {
            retries.withLock { $0 += 1 }
            return retryResult
        }
        // `.ready` restarts the recording clock, which makes it a short recording.
        if shortRecording { await session.ingestASREventForTesting(.ready) }
        if let confirmed {
            await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
                confirmedSegments: [confirmed], partialText: "", authoritativeText: confirmed, isFinal: false
            )))
        }
        await session.stopRecording()
        return (await session.stoppedTextForTesting(), retries.withLock { $0 })
    }
}

/// Answers the end packet right away with whatever the server had received.
private actor ReceivedAudioStub: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let finalText: String?

    init(finalText: String?) {
        (stream, continuation) = AsyncStream.makeStream()
        self.finalText = finalText
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        if let finalText {
            continuation.yield(.transcript(RecognitionTranscript(
                confirmedSegments: [finalText], partialText: "", authoritativeText: finalText, isFinal: true
            )))
        }
        continuation.yield(.completed)
        continuation.finish()
    }
    func disconnect() async { continuation.finish() }
}
