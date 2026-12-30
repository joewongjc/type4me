import XCTest
@testable import Type4Me

final class MistralASRConfigTests: XCTestCase {

    func testConfigDefaultsToStreamingAndMiniTranscribe3() throws {
        let config = try XCTUnwrap(MistralASRConfig(credentials: ["apiKey": " mistral_key "]))
        XCTAssertEqual(config.apiKey, "mistral_key")
        XCTAssertEqual(config.recognitionMode, .streaming)
        XCTAssertEqual(config.streamingDelayMs, 480)
        XCTAssertEqual(config.model, .miniTranscribe3)
        XCTAssertEqual(config.language, "")
        XCTAssertTrue(config.isValid)
    }

    func testConfigRejectsEmptyAPIKey() {
        XCTAssertNil(MistralASRConfig(credentials: ["apiKey": "   "]))
        XCTAssertNil(MistralASRConfig(credentials: [:]))
    }

    func testConfigFallsBackOnInvalidModel() throws {
        let config = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "model": "retired-model-2024",
            "language": "zh",
        ]))
        XCTAssertEqual(config.recognitionMode, .streaming)
        XCTAssertEqual(config.streamingDelayMs, 480)
        XCTAssertEqual(config.model, .miniTranscribe3)
        XCTAssertEqual(config.language, "zh")
    }

    func testConfigParsesSmallTranscribe3AndRoundTrips() throws {
        let config = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "recognitionMode": "batch",
            "model": "voxtral-small-transcribe-3-0",
            "language": "en",
        ]))
        XCTAssertEqual(config.recognitionMode, .batch)
        XCTAssertEqual(config.model, .smallTranscribe3)
        XCTAssertEqual(config.language, "en")

        let roundTripped = try XCTUnwrap(MistralASRConfig(credentials: config.toCredentials()))
        XCTAssertEqual(roundTripped.recognitionMode, .batch)
        XCTAssertEqual(roundTripped.model, .smallTranscribe3)
        XCTAssertEqual(roundTripped.language, "en")
    }

    func testLegacyVoxtral2ModelsMigrateToVoxtral3AndPreserveBatchMode() throws {
        let legacyMini = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "model": "voxtral-mini-2602",
        ]))
        XCTAssertEqual(legacyMini.recognitionMode, .batch)
        XCTAssertEqual(legacyMini.model, .miniTranscribe3)

        let legacySmall = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "model": "voxtral-small-2507",
        ]))
        XCTAssertEqual(legacySmall.recognitionMode, .batch)
        XCTAssertEqual(legacySmall.model, .smallTranscribe3)

        let explicitStreaming = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "recognitionMode": "streaming",
            "model": "voxtral-mini-2602",
        ]))
        XCTAssertEqual(explicitStreaming.recognitionMode, .streaming)
        XCTAssertEqual(explicitStreaming.model, .miniTranscribe3)
    }

    func testCompatibleASRCredentialsMigratesLegacyMistralConfigs() {
        let legacyMini = KeychainService.compatibleASRCredentials(
            for: .mistral,
            stored: ["apiKey": "key", "model": "voxtral-mini-2602"]
        )
        XCTAssertEqual(legacyMini[ASRRecognitionMode.credentialKey], ASRRecognitionMode.batch.rawValue)
        XCTAssertEqual(legacyMini["model"], MistralVoxtralModel.miniTranscribe3.rawValue)

        let legacySmall = KeychainService.compatibleASRCredentials(
            for: .mistral,
            stored: ["apiKey": "key", "model": "voxtral-small-2507"]
        )
        XCTAssertEqual(legacySmall[ASRRecognitionMode.credentialKey], ASRRecognitionMode.batch.rawValue)
        XCTAssertEqual(legacySmall["model"], MistralVoxtralModel.smallTranscribe3.rawValue)

        let fresh = KeychainService.compatibleASRCredentials(
            for: .mistral,
            stored: ["apiKey": "key"]
        )
        XCTAssertEqual(fresh[ASRRecognitionMode.credentialKey], ASRRecognitionMode.streaming.rawValue)
        XCTAssertEqual(fresh["model"], MistralVoxtralModel.miniTranscribe3.rawValue)
    }

    func testStreamingDelayValidationAndRoundTrip() throws {
        for value in ["240", "480", "640", "960", "1200", "2400"] {
            let config = try XCTUnwrap(MistralASRConfig(credentials: [
                "apiKey": "key",
                "streamingDelayMs": value,
            ]))
            XCTAssertEqual(config.streamingDelayMs, Int(value))
            let roundTripped = try XCTUnwrap(MistralASRConfig(credentials: config.toCredentials()))
            XCTAssertEqual(roundTripped.streamingDelayMs, Int(value))
        }

        for invalid in ["500", "0", "1280", "abc"] {
            let config = try XCTUnwrap(MistralASRConfig(credentials: [
                "apiKey": "key",
                "streamingDelayMs": invalid,
            ]))
            XCTAssertEqual(config.streamingDelayMs, 480, "Expected fallback for invalid delay: \(invalid)")
        }
    }

    func testDisplayedFieldsFollowRecognitionMode() {
        func keys(_ mode: ASRRecognitionMode) -> [String] {
            MistralASRConfig.displayedCredentialFields(for: ["recognitionMode": mode.rawValue]).map(\.key)
        }
        XCTAssertEqual(keys(.streaming), ["recognitionMode", "apiKey", "streamingDelayMs", "language", "contextBiasMode"])
        XCTAssertEqual(keys(.batch), ["recognitionMode", "apiKey", "model", "language", "contextBiasMode"])
    }

    func testChineseScriptNormalizationAndAPILanguageCode() throws {
        let simplified = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "language": "zh",
        ]))
        XCTAssertEqual(simplified.apiLanguageCode, "zh")
        XCTAssertEqual(simplified.normalizeChineseScript("繁體中文測試"), "繁体中文测试")

        let traditional = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "language": "zh-Hant",
        ]))
        XCTAssertEqual(traditional.apiLanguageCode, "zh")
        XCTAssertEqual(traditional.normalizeChineseScript("简体中文测试"), "簡體中文測試")

        let auto = try XCTUnwrap(MistralASRConfig(credentials: ["apiKey": "key"]))
        XCTAssertEqual(auto.normalizeChineseScript("語音識別", appLanguage: .zh), "语音识别")
        XCTAssertEqual(auto.normalizeChineseScript("東京に行きます", appLanguage: .zh), "東京に行きます")
        XCTAssertEqual(auto.normalizeChineseScript("東京", detectedLanguage: "ja", appLanguage: .zh), "東京")
    }

    func testContextBiasModes() {
        let hotwords = ["Type4Me", "Claude Code", "通义千问", "Qwen千问"]
        XCTAssertEqual(
            MistralBatchTranscriber.contextBias(from: hotwords, mode: .enabled, isCJKLanguage: true),
            hotwords
        )
        XCTAssertEqual(
            MistralBatchTranscriber.contextBias(from: hotwords, mode: .languageMatched, isCJKLanguage: true),
            ["通义千问", "Qwen千问"]
        )
        XCTAssertEqual(
            MistralBatchTranscriber.contextBias(from: hotwords, mode: .languageMatched, isCJKLanguage: false),
            hotwords
        )
        XCTAssertEqual(
            MistralBatchTranscriber.contextBias(from: hotwords, mode: .disabled, isCJKLanguage: true),
            []
        )
    }

    func testHistoryModelLabelFollowsRecognitionMode() throws {
        let name = ASRProvider.mistral.displayName
        let streaming = try XCTUnwrap(MistralASRConfig(credentials: ["apiKey": "key"]))
        XCTAssertEqual(
            RecognitionSession.asrModelLabel(for: .mistral, config: streaming),
            "\(name) · voxtral-mini-transcribe-realtime-3-0"
        )

        let batch = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "recognitionMode": "batch",
            "model": "voxtral-small-transcribe-3-0",
        ]))
        XCTAssertEqual(
            RecognitionSession.asrModelLabel(for: .mistral, config: batch),
            "\(name) · voxtral-small-transcribe-3-0"
        )
    }

    func testSupportedLanguagesValidation() throws {
        let validConfig = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "language": "fr",
        ]))
        XCTAssertEqual(validConfig.language, "fr")

        let expandedConfig = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "language": "vi",
        ]))
        XCTAssertEqual(expandedConfig.language, "vi")

        let invalidConfig = try XCTUnwrap(MistralASRConfig(credentials: [
            "apiKey": "key",
            "language": "unsupported-lang",
        ]))
        XCTAssertEqual(invalidConfig.language, "")
    }

    func testContextBiasPreservesMultiWordPhrasesAndDeduplicates() {
        let hotwords = [
            "Type4Me, Claude Code",
            "  Hugging   Face  ",
            "Voxtral-Mini",
            "  Apple, , Orange  ",
            "claude code", // duplicate (case-insensitive)
            String(repeating: "x", count: MistralBatchTranscriber.maxContextBiasTermLength + 1),
        ]
        let bias = MistralBatchTranscriber.contextBias(from: hotwords)
        XCTAssertEqual(bias, ["Type4Me", "Claude Code", "Hugging Face", "Voxtral-Mini", "Apple", "Orange"])

        let many = (0..<150).map { "term\($0)" }
        XCTAssertEqual(MistralBatchTranscriber.contextBias(from: many).count, MistralBatchTranscriber.maxContextBiasTerms)
    }
}
