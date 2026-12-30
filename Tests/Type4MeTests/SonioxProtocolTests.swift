import XCTest
@testable import Type4Me

final class SonioxProtocolTests: XCTestCase {

    func testBuildWebSocketURL_usesExpectedEndpoint() throws {
        let url = try SonioxProtocol.buildWebSocketURL()

        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(url.host, "stt-rt.soniox.com")
        XCTAssertEqual(url.path, "/transcribe-websocket")
    }

    func testBuildStartMessage_includesPCMConfigAndContextTerms() throws {
        let config = try XCTUnwrap(SonioxASRConfig(credentials: [
            "apiKey": "soniox_test_key",
            "model": "stt-rt-v6",
            "endpointSensitivity": "-0.5",
        ]))

        let message = try SonioxProtocol.buildStartMessage(
            config: config,
            options: ASRRequestOptions(
                hotwords: [" Type4Me ", "soniox", ""],
                boostingTableID: "ignored"
            )
        )
        let payload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
        )

        XCTAssertNil(payload["api_key"], "the key travels in the Authorization header")
        XCTAssertEqual(payload["model"] as? String, "stt-rt-v6")
        XCTAssertEqual(payload["audio_format"] as? String, "pcm_s16le")
        XCTAssertEqual(payload["sample_rate"] as? Int, 16000)
        XCTAssertEqual(payload["num_channels"] as? Int, 1)
        XCTAssertEqual(payload["enable_endpoint_detection"] as? Bool, true)
        XCTAssertEqual(payload["endpoint_sensitivity"] as? Double, -0.5)
        XCTAssertEqual(payload["max_endpoint_delay_ms"] as? Int, 2000)

        // Language hints
        let hints = try XCTUnwrap(payload["language_hints"] as? [String])
        XCTAssertEqual(hints, ["zh", "en"])
        XCTAssertEqual(payload["language_hints_strict"] as? Bool, true)

        let context = try XCTUnwrap(payload["context"] as? [String: Any])
        let terms = try XCTUnwrap(context["terms"] as? [String])
        XCTAssertEqual(terms, ["Type4Me", "soniox"])
    }

    func testBuildWebSocketRequest_sendsKeyInAuthorizationHeader() throws {
        let config = try XCTUnwrap(SonioxASRConfig(credentials: ["apiKey": "snx_test_key"]))

        let request = try SonioxProtocol.buildWebSocketRequest(config: config, options: ASRRequestOptions())

        XCTAssertEqual(request.url?.absoluteString, "wss://stt-rt.soniox.com/transcribe-websocket")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer snx_test_key")
    }

    func testBuildWebSocketRequest_cloudProxyGetsNoUserKey() throws {
        let config = try XCTUnwrap(SonioxASRConfig(credentials: ["apiKey": "snx_test_key"]))
        var options = ASRRequestOptions()
        options.cloudProxyURL = "wss://proxy.example.com/soniox"

        let request = try SonioxProtocol.buildWebSocketRequest(config: config, options: options)
        let message = try SonioxProtocol.buildStartMessage(config: config, options: options)

        XCTAssertEqual(request.url?.host, "proxy.example.com")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(message.contains("snx_test_key"))
    }

    func testRegistry_validatesSonioxCredentialsWithServerRoundTrip() {
        XCTAssertNotNil(ASRProviderRegistry.entry(for: .soniox)?.validator(mode: .streaming))
    }

    func testBuildStartMessage_usesConfiguredLanguageHints() throws {
        let german = try XCTUnwrap(SonioxASRConfig(credentials: [
            "apiKey": "soniox_test_key",
            "language": "de",
        ]))
        let germanPayload = try startPayload(for: german)
        XCTAssertEqual(germanPayload["language_hints"] as? [String], ["de"])
        XCTAssertEqual(germanPayload["language_hints_strict"] as? Bool, true)

        let auto = try XCTUnwrap(SonioxASRConfig(credentials: [
            "apiKey": "soniox_test_key",
            "language": "auto",
        ]))
        let autoPayload = try startPayload(for: auto)
        XCTAssertNil(autoPayload["language_hints"])
        XCTAssertNil(autoPayload["language_hints_strict"])
    }

    func testBuildStartMessage_isUnchangedForConfigsSavedWithoutALanguage() throws {
        let legacy = try XCTUnwrap(SonioxASRConfig(credentials: [
            "apiKey": "soniox_test_key",
            "endpointSensitivity": "-0.5",
        ]))

        XCTAssertEqual(try startPayload(for: legacy) as NSDictionary, [
            "model": "stt-rt-v6",
            "audio_format": "pcm_s16le",
            "sample_rate": 16000,
            "num_channels": 1,
            "enable_endpoint_detection": true,
            "endpoint_sensitivity": -0.5,
            "max_endpoint_delay_ms": 2000,
            "language_hints": ["zh", "en"],
            "language_hints_strict": true,
        ] as NSDictionary)
    }

    func testLanguageParameters_emptyHintsSendNothing() {
        XCTAssertTrue(SonioxProtocol.languageParameters(hints: []).isEmpty)

        let parameters = SonioxProtocol.languageParameters(hints: ["de", "en"])
        XCTAssertEqual(parameters["language_hints"] as? [String], ["de", "en"])
        XCTAssertEqual(parameters["language_hints_strict"] as? Bool, true)
    }

    private func startPayload(for config: SonioxASRConfig) throws -> [String: Any] {
        let message = try SonioxProtocol.buildStartMessage(config: config, options: ASRRequestOptions())
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
        )
    }

    func testParseServerMessage_buildsTranscriptUpdateAndIgnoresMarkers() throws {
        let json = """
        {
          "tokens": [
            { "text": "Hello", "is_final": true },
            { "text": " ", "is_final": true },
            { "text": "world", "is_final": true },
            { "text": "<end>", "is_final": true },
            { "text": " ", "is_final": false },
            { "text": "aga", "is_final": false },
            { "text": "in", "is_final": false }
          ],
          "final_audio_proc_ms": 1100,
          "total_audio_proc_ms": 1450
        }
        """

        let result = try SonioxProtocol.parseServerMessage(from: Data(json.utf8))

        XCTAssertEqual(result.transcript?.finalizedText, "Hello world")
        XCTAssertEqual(result.transcript?.partialText, " again")
        XCTAssertFalse(result.isFinished)
        XCTAssertNil(result.error)
    }

    func testParseServerMessage_parsesFinishedResponse() throws {
        let json = """
        {
          "tokens": [],
          "final_audio_proc_ms": 1560,
          "total_audio_proc_ms": 1680,
          "finished": true
        }
        """

        let result = try SonioxProtocol.parseServerMessage(from: Data(json.utf8))

        XCTAssertNil(result.transcript)
        XCTAssertTrue(result.isFinished)
        XCTAssertNil(result.error)
    }

    func testParseServerMessage_returnsTranscriptAndFinishedTogether() throws {
        let json = """
        {
          "tokens": [
            { "text": "done", "is_final": true }
          ],
          "finished": true
        }
        """

        let result = try SonioxProtocol.parseServerMessage(from: Data(json.utf8))

        XCTAssertEqual(result.transcript?.finalizedText, "done")
        XCTAssertEqual(result.transcript?.partialText, "")
        XCTAssertTrue(result.isFinished)
        XCTAssertNil(result.error)
    }

    func testParseServerMessage_parsesErrorResponse() throws {
        let json = """
        {
          "tokens": [],
          "error_code": 401,
          "error_message": "Invalid API key."
        }
        """

        let result = try SonioxProtocol.parseServerMessage(from: Data(json.utf8))

        XCTAssertNil(result.transcript)
        XCTAssertFalse(result.isFinished)
        XCTAssertEqual(result.error, SonioxServerError(code: 401, message: "Invalid API key."))
    }

    func testParseServerMessage_throwsForInvalidJSON() {
        XCTAssertThrowsError(
            try SonioxProtocol.parseServerMessage(from: Data("{".utf8))
        )
    }
}
