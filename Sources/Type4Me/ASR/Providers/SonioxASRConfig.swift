import Foundation

struct SonioxASRConfig: ASRProviderConfig, Sendable {

    static let provider = ASRProvider.soniox
    static let displayName = "Soniox"
    static let defaultModel = "stt-rt-v6"
    static let asyncModel = "stt-async-v6"
    static let defaultEndpointSensitivity = -0.3
    static let supportedModels = [
        "stt-rt-v6",
    ]

    /// Chinese and English with strict hints: the long-standing behavior,
    /// tuned for mixed Chinese-English dictation.
    static let defaultLanguage = "zh,en"
    /// No hints at all: Soniox identifies any supported language on its own.
    static let autoLanguage = "auto"
    /// Soniox's documented languages (ISO 639-1), in the order of
    /// https://soniox.com/docs/stt/concepts/supported-languages
    static let supportedLanguages = [
        "af", "sq", "ar", "az", "eu", "be", "bn", "bs", "bg", "ca",
        "zh", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "gl",
        "de", "el", "gu", "he", "hi", "hu", "is", "id", "it", "ja",
        "kn", "kk", "ko", "lv", "lt", "mk", "ms", "ml", "mr", "no",
        "fa", "pl", "pt", "pa", "ro", "ru", "sr", "sk", "sl", "es",
        "su", "sw", "sv", "tl", "ta", "te", "th", "tr", "uk", "ur",
        "uz", "vi", "cy",
    ]

    static var languageOptions: [FieldOption] {
        [
            FieldOption(value: defaultLanguage, label: L("中文 + 英文（默认）", "Chinese + English (default)")),
            FieldOption(value: autoLanguage, label: L("自动检测", "Auto-detect")),
        ] + supportedLanguages.map { FieldOption(value: $0, label: languageLabel($0)) }
    }

    /// Language name in the interface language, followed by its code.
    static func languageLabel(_ code: String) -> String {
        let locale = Locale(identifier: L("zh-Hans", "en"))
        let name = locale.localizedString(forLanguageCode: code) ?? code
        return "\(name) (\(code))"
    }

    static var credentialFields: [CredentialField] {[
        CredentialField(
            key: "apiKey",
            label: L("API Key (默认 \(defaultModel))", "API Key (uses \(defaultModel))"),
            placeholder: L("粘贴 API Key", "Paste your API Key"),
            isSecure: true,
            isOptional: false,
            defaultValue: ""
        ),
        CredentialField(
            key: "endpointSensitivity",
            label: L("断句灵敏度", "Endpoint sensitivity"),
            placeholder: "-0.3",
            isSecure: false,
            isOptional: false,
            defaultValue: "-0.3",
            options: [
                FieldOption(value: "-0.5", label: L("非常耐心（-0.5）", "Very patient (-0.5)")),
                FieldOption(value: "-0.3", label: L("听写推荐（-0.3）", "Recommended for dictation (-0.3)")),
                FieldOption(value: "0.0", label: L("标准（0.0）", "Standard (0.0)")),
                FieldOption(value: "0.3", label: L("灵敏（0.3）", "Responsive (0.3)")),
                FieldOption(value: "0.5", label: L("非常灵敏（0.5）", "Very responsive (0.5)")),
            ]
        ),
        CredentialField(
            key: "language",
            label: L("识别语言", "Language"),
            placeholder: defaultLanguage,
            isSecure: false,
            isOptional: true,
            defaultValue: defaultLanguage,
            options: languageOptions,
            allowCustomInput: true
        ),
    ]}

    let apiKey: String
    let model: String
    let endpointSensitivity: Double
    /// `auto`, or comma-separated language codes such as `zh,en` or `de`.
    let language: String

    /// The `language_hints` to send; empty means let Soniox detect the language.
    var languageHints: [String] {
        language == Self.autoLanguage ? [] : language.split(separator: ",").map(String.init)
    }

    init?(credentials: [String: String]) {
        guard let apiKey = Self.sanitized(credentials["apiKey"]) else {
            return nil
        }

        let rawModel = Self.sanitized(credentials["model"])?.lowercased() ?? ""
        self.apiKey = apiKey
        self.model = Self.supportedModels.contains(rawModel) ? rawModel : Self.defaultModel

        let sensitivity = Self.sanitized(credentials["endpointSensitivity"])
            .flatMap(Double.init) ?? Self.defaultEndpointSensitivity
        self.endpointSensitivity = (-1.0...1.0).contains(sensitivity)
            ? sensitivity
            : Self.defaultEndpointSensitivity

        self.language = Self.normalizedLanguage(credentials["language"])
    }

    /// Lowercases and dedupes codes separated by commas or spaces. Soniox takes
    /// plain language codes, so `de-DE` or `zh_Hans` counts as `de` or `zh`. Anything
    /// that isn't a 2-3 letter code is dropped, and nothing left means the default.
    static func normalizedLanguage(_ raw: String?) -> String {
        let value = sanitized(raw)?.lowercased() ?? ""
        if value == autoLanguage { return autoLanguage }
        var codes: [String] = []
        for part in value.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }) {
            let code = String(part.prefix { $0 != "-" && $0 != "_" })
            guard (2...3).contains(code.count),
                  code.allSatisfy({ ("a"..."z").contains($0) }),
                  !codes.contains(code)
            else { continue }
            codes.append(code)
        }
        return codes.isEmpty ? defaultLanguage : codes.joined(separator: ",")
    }

    func toCredentials() -> [String: String] {
        [
            "apiKey": apiKey,
            "model": model,
            "endpointSensitivity": String(endpointSensitivity),
            "language": language,
        ]
    }

    var isValid: Bool {
        !apiKey.isEmpty
            && Self.supportedModels.contains(model)
            && (-1.0...1.0).contains(endpointSensitivity)
    }

    private static func sanitized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }
}
