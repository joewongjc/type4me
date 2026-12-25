import XCTest
import os
@testable import Type4Me

/// Issue #428: a connection dropped after the end packet used to count as a
/// normal ending, which delivered half a sentence.
final class VolcConnectionLossStopTests: XCTestCase {

    override func setUp() {
        super.setUp()
        let saved = UserDefaults.standard.data(forKey: VolcRecognitionProfileStore.key)
        VolcRecognitionProfileStore.save(VolcRecognitionProfile(preset: .fast, custom: nil))
        addTeardownBlock { UserDefaults.standard.set(saved, forKey: VolcRecognitionProfileStore.key) }
    }

    func testConnectionLostAfterReleaseRetriesTheRecording() async throws {
        let result = try await stop(losesConnection: true, retryResult: "把链接发给我。")
        XCTAssertEqual(result.text, "把链接发给我。")
        XCTAssertEqual(result.retries, 1)
        XCTAssertFalse(result.showedError, "The error state would hide the recovered text")
    }

    /// Issue #465: the retry used to ask for the text without any hotwords.
    func testRetryAsksForTheSameAsTheLiveSession() async throws {
        let options = ASRRequestOptions(
            hotwords: ["顾聿珩", "砺芯通"], boostingTableID: "boost-123", bypassProxy: true
        )
        let result = try await stop(losesConnection: true, retryResult: "把链接发给我。", requestOptions: options)
        XCTAssertEqual(result.retries, 1)
        XCTAssertEqual(result.retryOptions, options)
    }

    func testStreamedTextIsKeptWhenTheRetryFailsToo() async throws {
        let result = try await stop(losesConnection: true, retryResult: nil)
        XCTAssertEqual(result.text, "把链接")
        XCTAssertEqual(result.retries, 1)
    }

    func testNormalCloseDoesNotRetry() async throws {
        let result = try await stop(losesConnection: false, retryResult: "重试")
        XCTAssertEqual(result.text, "把链接")
        XCTAssertEqual(result.retries, 0)
    }

    func testConnectionLostBeforeTheWaitStartsDoesNotRunIntoTheTimeout() async throws {
        let result = try await stop(losesConnection: true, retryResult: "把链接发给我。", beforeEndPacketReturns: true)
        XCTAssertEqual(result.text, "把链接发给我。")
        XCTAssertLessThan(result.elapsed, .seconds(2))
    }

    private struct Result {
        let text: String?, retries: Int, elapsed: Duration, showedError: Bool
        let retryOptions: ASRRequestOptions?
    }

    private func stop(
        losesConnection: Bool, retryResult: String?, beforeEndPacketReturns: Bool = false,
        requestOptions: ASRRequestOptions = ASRRequestOptions()
    ) async throws -> Result {
        let retries = OSAllocatedUnfairLock(initialState: 0)
        let showedError = OSAllocatedUnfairLock(initialState: false)
        let config = try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"]))
        let session = RecognitionSession()
        await session.prepareRecordingStopForTesting(
            client: ClosingStub(losesConnection: losesConnection, beforeEndPacketReturns: beforeEndPacketReturns),
            config: config, provider: .volcano, requestOptions: requestOptions
        ) {
            retries.withLock { $0 += 1 }
            return retryResult
        }
        await session.setOnASREvent { event in
            if case .error = event { showedError.withLock { $0 = true } }
        }
        await session.ingestASREventForTesting(.transcript(RecognitionTranscript(
            confirmedSegments: ["把链接"], partialText: "", authoritativeText: "把链接", isFinal: false
        )))
        let start = ContinuousClock.now
        await session.stopRecording()
        let elapsed = ContinuousClock.now - start
        return Result(
            text: await session.stoppedTextForTesting(), retries: retries.withLock { $0 },
            elapsed: elapsed, showedError: showedError.withLock { $0 },
            retryOptions: await session.batchFallbackOptionsForTesting
        )
    }
}

/// Ends the stream shortly after the end packet, or while it is being sent.
private actor ClosingStub: SpeechRecognizer {
    private let stream: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private let losesConnection: Bool
    private let beforeEndPacketReturns: Bool

    init(losesConnection: Bool, beforeEndPacketReturns: Bool) {
        (stream, continuation) = AsyncStream.makeStream()
        self.losesConnection = losesConnection
        self.beforeEndPacketReturns = beforeEndPacketReturns
    }

    var events: AsyncStream<RecognitionEvent> { stream }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {
        if beforeEndPacketReturns {
            end()
            try await Task.sleep(for: .milliseconds(200))
        } else {
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                end()
            }
        }
    }
    func disconnect() async { continuation.finish() }

    private func end() {
        if losesConnection { continuation.yield(.error(VolcASRError.connectionLost)) }
        continuation.yield(.completed)
        continuation.finish()
    }
}
