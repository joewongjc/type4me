import XCTest
@testable import Type4Me

/// Issue #465: what a recording asks of the service is read when it starts, and
/// a retry after a lost connection asks for the same. Runs through
/// `startRecording`, with a scripted microphone and recognizer.
final class SessionRequestOptionsTests: XCTestCase {

    private static let tableID = "volcano-table-123"
    private static let hotwords = ["顾聿珩", "砺芯通"]

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        let provider = defaults.object(forKey: KeychainService.selectedASRProviderKey)
        let bias = ASRBiasSettingsStorage.load()
        let words = HotwordStorage.load()
        addTeardownBlock {
            defaults.set(provider, forKey: KeychainService.selectedASRProviderKey)
            ASRBiasSettingsStorage.save(bias)
            Self.storeHotwords(words)
        }
        ASRBiasSettingsStorage.save(ASRBiasSettings(boostingTableID: Self.tableID))
        Self.storeHotwords(Self.hotwords)
    }

    /// Writes the test profile's file. `HotwordStorage.save` would also start a
    /// cloud sync.
    private static func storeHotwords(_ words: [String]) {
        let url = HotwordStorage.userFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(words).write(to: url)
        HotwordStorage.invalidateCache()
    }

    func testRetryAsksForWhatWasSetWhenTheRecordingStarted() async throws {
        let options = try await optionsOfRetry(provider: .volcano)
        XCTAssertEqual(options.hotwords, Self.hotwords)
        XCTAssertEqual(options.boostingTableID, Self.tableID)
        XCTAssertTrue(options.enablePunc)
    }

    /// Bailian prefers the table ID in the options over its own and answers
    /// NotFound to an ID it does not know, so the retry failed as well.
    func testBailianRetryDoesNotNameTheVolcanoTable() async throws {
        let options = try await optionsOfRetry(provider: .bailian)
        XCTAssertEqual(options.hotwords, Self.hotwords)
        XCTAssertNil(options.boostingTableID)

        for own in ["", "bailian-table-456"] {
            let config = try XCTUnwrap(BailianASRConfig(credentials: ["apiKey": "sk-test-key", "vocabularyId": own]))
            let batch = try BailianBatchTranscriber()
                .makeRequest(pcmData: Data(count: 320), config: config, options: options)
            let batchBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(batch.httpBody)) as? [String: Any])
            let live = BailianProtocol.buildRunTaskMessage(config: config, options: options, taskID: "test")
            let liveBody = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(live.utf8)) as? [String: Any])

            for parameters in [batchBody["parameters"], (liveBody["payload"] as? [String: Any])?["parameters"]] {
                let parameters = try XCTUnwrap(parameters as? [String: Any])
                XCTAssertEqual(parameters["vocabulary_id"] as? String, own.isEmpty ? nil : own)
            }
        }
    }

    func testOnlyVolcanoGetsTheVolcanoTable() {
        for provider in ASRProvider.allCases {
            XCTAssertEqual(
                ASRBiasSettingsStorage.boostingTableID(for: provider), provider == .volcano ? Self.tableID : nil
            )
        }
    }

    /// Starts a recording, drops the connection while it is running, and returns
    /// what the retry was asked for.
    private func optionsOfRetry(provider: ASRProvider) async throws -> ASRRequestOptions {
        UserDefaults.standard.set(provider.rawValue, forKey: KeychainService.selectedASRProviderKey)
        let microphone = MockAudioCaptureEngine()
        microphone.recordedAudio = Data(count: 32_000)
        let session = RecognitionSession(audioEngine: microphone)
        let retried = expectation(description: "retry")

        // Scripts the retry, and leaves the options of an earlier recording behind.
        await session.prepareRecordingStopForTesting(
            client: SilentRecognizer(), config: try XCTUnwrap(VolcanoASRConfig(credentials: ["apiKey": "test-not-used"])),
            speechDetected: false, requestOptions: ASRRequestOptions(hotwords: ["上一次"], boostingTableID: "earlier")
        ) {
            retried.fulfill()
            return nil
        }
        await session.cancelRecording()

        await session.setInjectedASRClientForTesting(SilentRecognizer())
        await session.startRecording(mode: .direct)
        // Changes made while recording belong to the next one.
        Self.storeHotwords(["录音中途添加"])
        defer { Self.storeHotwords(Self.hotwords) }
        await session.ingestASREventForTesting(.error(URLError(.networkConnectionLost)))
        await fulfillment(of: [retried], timeout: 5)
        for _ in 0..<100 where await session.state != .idle { try await Task.sleep(for: .milliseconds(10)) }

        let options = await session.batchFallbackOptionsForTesting
        return try XCTUnwrap(options)
    }
}

private actor SilentRecognizer: SpeechRecognizer {
    var events: AsyncStream<RecognitionEvent> { AsyncStream { $0.finish() } }
    func connect(config: any ASRProviderConfig, options: ASRRequestOptions) async throws {}
    func sendAudio(_ data: Data) async throws {}
    func endAudio() async throws {}
    func disconnect() async {}
}
