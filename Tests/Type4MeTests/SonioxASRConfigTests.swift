import XCTest
@testable import Type4Me

final class SonioxASRConfigTests: XCTestCase {

    func testInit_acceptsAPIKeyAndDefaultsModel() throws {
        let config = try XCTUnwrap(SonioxASRConfig(credentials: [
            "apiKey": "soniox_test_key"
        ]))

        XCTAssertEqual(config.apiKey, "soniox_test_key")
        XCTAssertEqual(config.model, SonioxASRConfig.defaultModel)
        XCTAssertEqual(config.endpointSensitivity, SonioxASRConfig.defaultEndpointSensitivity)
        XCTAssertTrue(config.isValid)
    }

    func testInit_rejectsMissingAPIKey() {
        XCTAssertNil(SonioxASRConfig(credentials: [:]))
    }

    func testToCredentials_roundTripsConfiguredValues() throws {
        let config = try XCTUnwrap(SonioxASRConfig(credentials: [
            "apiKey": "soniox_test_key",
            "model": "stt-rt-v6",
            "endpointSensitivity": "-0.5",
        ]))

        XCTAssertEqual(config.toCredentials()["apiKey"], "soniox_test_key")
        XCTAssertEqual(config.toCredentials()["model"], "stt-rt-v6")
        XCTAssertEqual(config.toCredentials()["endpointSensitivity"], "-0.5")
    }

    func testInit_invalidEndpointSensitivityFallsBackToDictationDefault() throws {
        for value in ["invalid", "1.1", "-1.1"] {
            let config = try XCTUnwrap(SonioxASRConfig(credentials: [
                "apiKey": "soniox_test_key",
                "endpointSensitivity": value,
            ]))

            XCTAssertEqual(config.endpointSensitivity, SonioxASRConfig.defaultEndpointSensitivity)
        }
    }

    func testInitMigratesLegacyRealtimeModelsToV6() throws {
        for legacyModel in ["stt-rt-v3", "stt-rt-v4", "stt-rt-v5"] {
            let config = try XCTUnwrap(SonioxASRConfig(credentials: [
                "apiKey": "soniox_test_key",
                "model": legacyModel,
            ]))

            XCTAssertEqual(config.model, "stt-rt-v6")
            XCTAssertTrue(config.isValid)
        }
    }

    func testLanguage_defaultsToChineseEnglishForLegacyAndInvalidValues() throws {
        for value in [nil, "", "  ", "中文", "toolong", "x-DE, 中文-CN, -, _US"] as [String?] {
            var credentials = ["apiKey": "soniox_test_key"]
            credentials["language"] = value
            let config = try XCTUnwrap(SonioxASRConfig(credentials: credentials))

            XCTAssertEqual(config.language, "zh,en", "input: \(value ?? "nil")")
            XCTAssertEqual(config.languageHints, ["zh", "en"])
        }
    }

    func testLanguage_autoSendsNoHints() throws {
        let config = try XCTUnwrap(SonioxASRConfig(credentials: [
            "apiKey": "soniox_test_key",
            "language": " AUTO ",
        ]))

        XCTAssertEqual(config.language, "auto")
        XCTAssertEqual(config.languageHints, [])
        XCTAssertEqual(config.toCredentials()["language"], "auto")
    }

    func testLanguage_normalizesCustomCodeLists() throws {
        let cases: [(String, String)] = [
            ("de", "de"),
            ("DE, en", "de,en"),
            ("de，fr  en", "de,fr,en"),
            ("de,de,en", "de,en"),
            ("de,中文,x", "de"),
        ]
        for (input, expected) in cases {
            let config = try XCTUnwrap(SonioxASRConfig(credentials: [
                "apiKey": "soniox_test_key",
                "language": input,
            ]))

            XCTAssertEqual(config.language, expected, "input: \(input)")
            XCTAssertEqual(config.toCredentials()["language"], expected)
        }
    }

    func testLanguage_readsRegionAndScriptCodesAsTheirLanguage() throws {
        let cases: [(String, [String])] = [
            ("de-DE", ["de"]),
            ("en_US", ["en"]),
            ("zh-Hans", ["zh"]),
            ("zh-Hant-TW", ["zh"]),
            ("fil-PH", ["fil"]),
        ]
        for (input, expected) in cases {
            let config = try XCTUnwrap(SonioxASRConfig(credentials: [
                "apiKey": "soniox_test_key",
                "language": input,
            ]))

            XCTAssertEqual(config.languageHints, expected, "input: \(input)")
            XCTAssertEqual(config.toCredentials()["language"], expected.joined(separator: ","))
        }
    }

    func testLanguage_dedupesRegionCodesAndKeepsTheirOrder() throws {
        let cases: [(String, [String])] = [
            ("de-DE, en, EN-us", ["de", "en"]),
            ("en_GB，zh-Hans en-US zh", ["en", "zh"]),
            ("toolong-DE, fr-CA, x-FR", ["fr"]),
        ]
        for (input, expected) in cases {
            let config = try XCTUnwrap(SonioxASRConfig(credentials: [
                "apiKey": "soniox_test_key",
                "language": input,
            ]))

            XCTAssertEqual(config.languageHints, expected, "input: \(input)")
        }
    }

    func testLanguageField_offersDefaultAutoAndEveryDocumentedLanguage() throws {
        let field = try XCTUnwrap(SonioxASRConfig.credentialFields.first { $0.key == "language" })
        let values = field.options.map(\.value)

        XCTAssertEqual(field.defaultValue, SonioxASRConfig.defaultLanguage)
        XCTAssertTrue(field.allowCustomInput)
        XCTAssertEqual(Array(values.prefix(2)), ["zh,en", "auto"])
        XCTAssertEqual(Array(values.dropFirst(2)), SonioxASRConfig.supportedLanguages)
        XCTAssertEqual(Set(SonioxASRConfig.supportedLanguages).count, SonioxASRConfig.supportedLanguages.count)
        XCTAssertTrue(values.contains("de"))
    }

    func testRegistry_exposesSonioxProvider() {
        let entry = ASRProviderRegistry.entry(for: .soniox)

        XCTAssertNotNil(entry)
        XCTAssertTrue(entry?.isAvailable ?? false)
        XCTAssertTrue(ASRProviderRegistry.configType(for: .soniox) == SonioxASRConfig.self)
        XCTAssertNotNil(ASRProviderRegistry.createClient(for: .soniox))
    }
}
