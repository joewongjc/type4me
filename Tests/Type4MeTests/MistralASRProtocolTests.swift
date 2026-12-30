import XCTest
@testable import Type4Me

final class MistralASRProtocolTests: XCTestCase {

    private let pcm = Data(count: 3200)

    private func multipartFields(_ request: URLRequest) throws -> [(name: String, value: String)] {
        let body = try XCTUnwrap(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        let pattern = #"name="([^"]+)"(?:; filename="[^"]+"\r\nContent-Type: [^\r]+)?\r\n\r\n([^\r]*)\r\n"#
        let regex = try NSRegularExpression(pattern: pattern)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (
                String(text[Range(match.range(at: 1), in: text)!]),
                String(text[Range(match.range(at: 2), in: text)!])
            )
        }
    }

    private func jsonObject(_ string: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String: Any])
    }

    private func realtimeEvent(_ string: String) throws -> MistralRealtimeEvent {
        try MistralRealtimeProtocol.parseEvent(Data(string.utf8))
    }

    // MARK: - Batch (Voxtral 3)

    func testBatchMiniAndSmall_buildMultipartTranscriptionsRequest() throws {
        let transcriber = MistralBatchTranscriber()

        for modelID in ["voxtral-mini-transcribe-3-0", "voxtral-small-transcribe-3-0"] {
            let config = try XCTUnwrap(MistralASRConfig(credentials: [
                "apiKey": "test-key",
                "recognitionMode": "batch",
                "model": modelID,
                "language": "en",
            ]))
            let request = try transcriber.makeRequest(
                pcmData: pcm,
                config: config,
                options: ASRRequestOptions(hotwords: ["Type4Me", "Claude Code", "Hugging Face"])
            )

            XCTAssertEqual(request.url?.absoluteString, "https://api.mistral.ai/v1/audio/transcriptions")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")

            let fields = try multipartFields(request)
            let values = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
            XCTAssertEqual(values["model"], modelID)
            XCTAssertEqual(values["language"], "en")

            let biasTerms = fields.filter { $0.name == "context_bias" }.map(\.value)
            XCTAssertEqual(biasTerms, ["Type4Me", "Claude Code", "Hugging Face"])
            XCTAssertEqual(fields.last?.name, "file")
        }
    }

    func testBatch_omitsLanguageAndContextBiasWhenEmpty() throws {
        let config = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "test-key",
            "recognitionMode": "batch",
        ]))
        let transcriber = MistralBatchTranscriber()
        let request = try transcriber.makeRequest(pcmData: pcm, config: config, options: ASRRequestOptions())
        let fields = try multipartFields(request)

        XCTAssertFalse(fields.contains { $0.name == "language" })
        XCTAssertFalse(fields.contains { $0.name == "context_bias" })
    }

    func testBatch_parsesTranscriptAndRejectsInvalidResponse() throws {
        let transcriber = MistralBatchTranscriber()
        let config = try XCTUnwrap(MistralASRConfig(credentials: ["apiKey": "test-key", "recognitionMode": "batch"]))
        let json = #"{"text": "  Hello world from Mistral.  "}"#

        let text = try transcriber.parseTranscript(from: Data(json.utf8), config: config, options: ASRRequestOptions())
        XCTAssertEqual(text, "Hello world from Mistral.")

        XCTAssertThrowsError(try transcriber.parseTranscript(from: Data(#"{"error":"nope"}"#.utf8), config: config, options: ASRRequestOptions()))
    }

    // MARK: - Realtime (Voxtral 3 WebSocket)

    func testRealtimeRequest() throws {
        let config = try XCTUnwrap(MistralASRConfig(credentials: ["apiKey": "secret-key"]))
        let request = try MistralRealtimeProtocol.makeRequest(config: config)
        XCTAssertEqual(
            request.url?.absoluteString,
            "wss://api.mistral.ai/v1/audio/transcriptions/realtime?model=voxtral-mini-transcribe-realtime-3-0"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-key")
    }

    func testSessionUpdateMessage() throws {
        let minimalConfig = try XCTUnwrap(MistralASRConfig(credentials: ["apiKey": "secret-key"]))
        let minimal = try jsonObject(MistralRealtimeProtocol.sessionUpdateMessage(config: minimalConfig))
        XCTAssertEqual(minimal["type"] as? String, "session.update")
        let minimalSession = try XCTUnwrap(minimal["session"] as? [String: Any])
        let audioFormat = try XCTUnwrap(minimalSession["audio_format"] as? [String: Any])
        XCTAssertEqual(audioFormat["encoding"] as? String, "pcm_s16le")
        XCTAssertEqual(audioFormat["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(minimalSession["target_streaming_delay_ms"] as? Int, 480)
        XCTAssertNil(minimalSession["language"])
        XCTAssertNil(minimalSession["context_bias"])
        XCTAssertNil(minimalSession["turn_detection"])

        let fullConfig = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "secret-key",
            "streamingDelayMs": "1200",
            "language": "zh",
        ]))
        let full = try jsonObject(MistralRealtimeProtocol.sessionUpdateMessage(
            config: fullConfig,
            hotwords: ["Type4Me", "Claude Code", "claude code"]
        ))
        let fullSession = try XCTUnwrap(full["session"] as? [String: Any])
        XCTAssertEqual(fullSession["target_streaming_delay_ms"] as? Int, 1200)
        XCTAssertEqual(fullSession["language"] as? String, "zh")
        XCTAssertEqual(fullSession["context_bias"] as? [String], ["Type4Me", "Claude Code"])
        XCTAssertNil(fullSession["turn_detection"])
    }

    func testAppendAndEndAudioMessages() throws {
        let samplePCM = Data([0x01, 0x02, 0x03, 0x04])
        let append = try jsonObject(MistralRealtimeProtocol.appendMessage(pcmData: samplePCM))
        XCTAssertEqual(append["type"] as? String, "input_audio.append")
        XCTAssertEqual(append["audio"] as? String, samplePCM.base64EncodedString())
        XCTAssertEqual(try jsonObject(MistralRealtimeProtocol.endAudioMessage)["type"] as? String, "input_audio.end")
    }

    func testParsesRealtimeEvents() throws {
        XCTAssertEqual(try realtimeEvent(#"{"type":"session.created","session":{"id":"s1"}}"#), .sessionCreated)
        XCTAssertEqual(try realtimeEvent(#"{"type":"session.updated"}"#), .sessionUpdated)
        XCTAssertEqual(try realtimeEvent(#"{"type":"transcription.text.delta","text":" Hello"}"#), .delta(" Hello"))
        XCTAssertEqual(try realtimeEvent(#"{"type":"transcription.done","text":"Hello world","language":"en"}"#), .done(text: "Hello world", language: "en"))
        XCTAssertEqual(try realtimeEvent(#"{"type":"ping"}"#), .ignored)
        XCTAssertEqual(try realtimeEvent("not json"), .ignored)
    }

    func testParsesRealtimeServerErrors() {
        XCTAssertThrowsError(try realtimeEvent(#"{"type":"error","error":{"message":"Session fields cannot be changed after audio has started.","code":3051}}"#)) {
            XCTAssertEqual(
                $0 as? MistralRealtimeProtocolError,
                .serverError(code: "3051", message: "Session fields cannot be changed after audio has started.")
            )
        }
        XCTAssertThrowsError(try realtimeEvent(#"{"type":"error","error":{"code":"invalid_request","message":"Bad audio"}}"#)) {
            XCTAssertEqual(
                $0 as? MistralRealtimeProtocolError,
                .serverError(code: "invalid_request", message: "Bad audio")
            )
        }
    }

    func testTraditionalChineseMapsToZhAndBatchNormalizesScriptAndContextBias() throws {
        let batchConfig = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "test-key",
            "recognitionMode": "batch",
            "language": "zh-Hant",
            "contextBiasMode": "languageMatched",
        ]))
        let transcriber = MistralBatchTranscriber()
        let request = try transcriber.makeRequest(
            pcmData: pcm,
            config: batchConfig,
            options: ASRRequestOptions(hotwords: ["Claude Code", "通义千问"])
        )
        let fields = try multipartFields(request)
        let values = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["language"], "zh")
        XCTAssertEqual(fields.filter { $0.name == "context_bias" }.map(\.value), ["通义千问"])

        let realtimeConfig = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "test-key",
            "language": "zh-Hant",
            "contextBiasMode": "disabled",
        ]))
        let sessionUpdate = try jsonObject(MistralRealtimeProtocol.sessionUpdateMessage(
            config: realtimeConfig,
            hotwords: ["Claude Code", "通义千问"]
        ))
        let session = try XCTUnwrap(sessionUpdate["session"] as? [String: Any])
        XCTAssertEqual(session["language"] as? String, "zh")
        XCTAssertNil(session["context_bias"])

        let simplifiedConfig = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "test-key",
            "recognitionMode": "batch",
            "language": "zh",
        ]))
        let parsed = try transcriber.parseTranscript(
            from: Data(#"{"text":"繁體中文測試","language":"zh"}"#.utf8),
            config: simplifiedConfig,
            options: ASRRequestOptions()
        )
        XCTAssertEqual(parsed, "繁体中文测试")
    }

    func testRealtimeTerminalErrors() {
        func isTerminal(_ error: MistralRealtimeProtocolError) -> Bool {
            (error as Error as? TerminalASRError)?.isTerminalServerError == true
        }
        XCTAssertTrue(isTerminal(.handshakeFailed(statusCode: 400)))
        XCTAssertTrue(isTerminal(.handshakeFailed(statusCode: 401)))
        XCTAssertTrue(isTerminal(.handshakeFailed(statusCode: 403)))
        XCTAssertTrue(isTerminal(.handshakeFailed(statusCode: 404)))
        XCTAssertTrue(isTerminal(.handshakeFailed(statusCode: 422)))
        XCTAssertTrue(isTerminal(.handshakeFailed(statusCode: 429)))
        XCTAssertTrue(isTerminal(.serverError(code: "3051", message: "Locked")))
        XCTAssertTrue(isTerminal(.invalidConfig))

        XCTAssertFalse(isTerminal(.handshakeFailed(statusCode: 502)))
        XCTAssertFalse(isTerminal(.serverError(code: "server_error", message: "Internal error")))
        XCTAssertFalse(isTerminal(.validationTimedOut))
    }
}
