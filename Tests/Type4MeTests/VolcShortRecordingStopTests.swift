import XCTest
import os
@testable import Type4Me

/// Issue #428: a short dictation without any text one second after release was
/// treated as silence before the server had even been told the audio was over.
/// No microphone, network or credentials.
final class VolcShortRecordingStopTests: XCTestCase {

    override func setUp() {
        super.setUp()
        let saved = UserDefaults.standard.data(forKey: VolcRecognitionProfileStore.key)
        VolcRecognitionProfileStore.save(VolcRecognitionProfile(preset: .fast, custom: nil))
        addTeardownBlock { UserDefaults.standard.set(saved, forKey: VolcRecognitionProfileStore.key) }
    }

    func testTextArrivingAfterEndPacketIsKept() async throws {
        let result = try await stop(.text("好的", after: .milliseconds(300)))
        XCTAssertEqual(result.text, "好的")
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(1), "Must not wait for a final after the stream ended")
    }

    func testTextSlowerThanOneSecondIsKept() async throws {
        let result = try await stop(.text("好的", after: .milliseconds(1800)))
        XCTAssertEqual(result.text, "好的")
        XCTAssertEqual(result.retries, 0)
    }

    func testServerFindingNoSpeechEndsWithoutRetry() async throws {
        let result = try await stop(.noSpeech(after: .milliseconds(200)))
        XCTAssertNil(result.text)
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .milliseconds(900), "Silence must not get slower than the old 1 s wait")
        XCTAssertTrue(result.canStart)
    }

    func testEmptyAudioReplyIsSilenceNotAnError() async throws {
        let result = try await stop(.emptyAudioError)
        XCTAssertNil(result.text)
        XCTAssertEqual(result.retries, 0)
        XCTAssertFalse(result.showedError)
        XCTAssertTrue(result.canStart)
    }

    func testUnresponsiveServerIsGivenUpAfterThreeSeconds() async throws {
        let result = try await stop(.nothing)
        XCTAssertNil(result.text)
        XCTAssertEqual(result.retries, 0)
        XCTAssertLessThan(result.elapsed, .seconds(4))
    }

    func testFailedEndPacketRetriesTheRecording() async throws {
        let result = try await stop(.sendFailure)
        XCTAssertEqual(result.text, "整段重试")
        XCTAssertEqual(result.retries, 1)
    }

    /// Nothing has been sent by then, and `endAudio` returns without an error.
    func testReleaseBeforeTheConnectionIsUpRetriesAtOnce() async throws {
        let stepfun = try XCTUnwrap(StepFunASRConfig(credentials: ["apiKey": "test-not-used"]))
        for (provider, config) in [(ASRProvider.volcano, nil), (.stepfun, stepfun)] as [(ASRProvider, (any ASRProviderConfig)?)] {
            for short in [true, false] {
                let result = try await stop(.nothing, provider: provider, config: config, connected: false, short: short)
                XCTAssertEqual(result.text, "整段重试", "\(provider) short=\(short)")
                XCTAssertEqual(result.retries, 1)
                XCTAssertLessThan(result.elapsed, .seconds(1))
            }
        }
    }

    func testSilenceBeforeTheConnectionIsUpIsNotRetried() async throws {
        let result = try await stop(.nothing, connected: false, speechDetected: false)
        XCTAssertNil(result.text)
        XCTAssertEqual(result.retries, 0)
    }

    /// Both would otherwise answer for the previous recording's connection.
    func testNewRecordingForgetsThePreviousConnection() async throws {
        let session = RecognitionSession(audioEngine: MockAudioCaptureEngine())
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        await session.prepareRecordingStopForTesting(
            client: ShortRecordingStub(reply: .nothing), config: config, provider: .volcano, speechDetected: false
        ) { nil }
        await session.stopRecording()
        await session.ingestASREventForTesting(.completed)
        let before = await session.connectionStateForTesting()
        XCTAssertTrue(before.connected && before.completed)

        await session.setInjectedASRClientForTesting(ShortRecordingStub(reply: .nothing))
        await session.startRecording(mode: .direct)
        let after = await session.connectionStateForTesting()
        XCTAssertFalse(after.connected)
        XCTAssertFalse(after.completed)
        await session.cancelRecording()
    }

    /// Volcano gave up waiting for the next packet on a slow link.
    func testPacketTimeoutIsRetriedWithoutShowingAnError() async throws {
        let result = try await stop(.packetTimeoutError)
        XCTAssertEqual(result.text, "整段重试")
        XCTAssertEqual(result.retries, 1)
        XCTAssertFalse(result.showedError)
    }

    /// Other streaming providers keep their one second limit.
    func testOtherProvidersKeepTheOneSecondLimit() async throws {
        let config = try XCTUnwrap(StepFunASRConfig(credentials: ["apiKey": "test-not-used"]))
        let result = try await stop(.nothing, provider: .stepfun, config: config)
        XCTAssertNil(result.text)
        XCTAssertLessThan(result.elapsed, .seconds(2))
    }

    private struct Result {
        let text: String?, retries: Int, elapsed: Duration, showedError: Bool, canStart: Bool
    }

    private func stop(
        _ reply: ShortRecordingStub.Reply,
        provider: ASRProvider = .volcano,
        config: (any ASRProviderConfig)? = nil,
        connected: Bool = true, speechDetected: Bool = true, short: Bool = true
    ) async throws -> Result {
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let showedError = OSAllocatedUnfairLock(initialState: false)
        let volcano = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let session = RecognitionSession()
        await session.prepareRecordingStopForTesting(
            client: ShortRecordingStub(reply: reply), config: config ?? volcano, provider: provider,
            speechDetected: speechDetected, connected: connected
        ) {
            retries.withLock { $0 += 1 }
            return "整段重试"
        }
        // `.ready` restarts the recording clock, which makes it a short recording.
        if short { await session.ingestASREventForTesting(.ready) }
        await session.setOnASREvent { event in
            if case .error = event { showedError.withLock { $0 = true } }
        }
        let start = ContinuousClock.now
        await session.stopRecording()
        let elapsed = ContinuousClock.now - start
        return Result(
            text: await session.stoppedTextForTesting(),
            retries: retries.withLock { $0 },
            elapsed: elapsed,
            showedError: showedError.withLock { $0 },
            canStart: await session.canStartRecording
        )
    }
}

/// A server that answers only after the end packet, as with a slow connection.
private actor ShortRecordingStub: SpeechRecognizer {
    enum Reply: Sendable {
        case text(String, after: Duration)
        case noSpeech(after: Duration)
        case emptyAudioError
        case packetTimeoutError
        case nothing
        case sendFailure
    }

    private struct SendFailure: Error {}
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let reply: Reply

    init(reply: Reply) {
        (stream, continuation) = AsyncStream.makeStream()
        self.reply = reply
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        switch reply {
        case .text(let text, let delay):
            respond(after: delay, [.transcript(RecognitionTranscript(
                confirmedSegments: [text], partialText: "", authoritativeText: text, isFinal: true
            )), .completed])
        case .noSpeech(let delay):
            // The last response carries no text then.
            respond(after: delay, [.transcript(RecognitionTranscript(
                confirmedSegments: [], partialText: "", authoritativeText: "", isFinal: true
            )), .completed])
        case .emptyAudioError:
            respond(after: .milliseconds(100), [
                .error(VolcProtocolError.serverError(code: 45000002, message: "empty audio")), .completed,
            ])
        case .packetTimeoutError:
            respond(after: .milliseconds(100), [
                .error(VolcProtocolError.serverError(code: 45000081, message: "waiting next packet timeout")), .completed,
            ])
        case .nothing:
            break
        case .sendFailure:
            throw SendFailure()
        }
    }
    func disconnect() async { continuation.finish() }

    private func respond(after delay: Duration, _ events: [RecognitionEvent]) {
        Task { [continuation] in
            try? await Task.sleep(for: delay)
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }
}
