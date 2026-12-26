import Foundation

enum MistralVoxtralModel: String, CaseIterable, Sendable {
    case miniTranscribe3 = "voxtral-mini-transcribe-3-0"
    case smallTranscribe3 = "voxtral-small-transcribe-3-0"

    var optionLabel: String {
        switch self {
        case .miniTranscribe3:  return "Voxtral Mini Transcribe 3 ($0.21/hr)"
        case .smallTranscribe3: return "Voxtral Small Transcribe 3 ($0.24/hr)"
        }
    }

    static func isLegacyBatchOnlyModel(_ rawValue: String?) -> Bool {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        return trimmed == "voxtral-mini-2602" || trimmed == "voxtral-small-2507"
    }

    static func resolve(_ rawValue: String?) -> MistralVoxtralModel? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if let exact = MistralVoxtralModel(rawValue: trimmed) {
            return exact
        }
        switch trimmed {
        case "voxtral-mini-2602", "voxtral-mini-latest", "voxtral-mini-transcribe-3", "voxtral-mini-transcribe-latest":
            return .miniTranscribe3
        case "voxtral-small-2507", "voxtral-small-latest", "voxtral-small-transcribe-3", "voxtral-small-transcribe-latest":
            return .smallTranscribe3
        default:
            return nil
        }
    }
}

enum MistralStreamingDelay: Int, CaseIterable, Sendable {
    case ms240 = 240
    case ms480 = 480
    case ms960 = 960
    case ms1200 = 1200
    case ms2400 = 2400

    var credentialValue: String { String(rawValue) }

    var optionLabel: String {
        switch self {
        case .ms240:  return L("240 ms（极低延迟，准确率较低）", "240 ms (Lowest latency, lower accuracy)")
        case .ms480:  return L("480 ms（均衡，官方推荐）", "480 ms (Balanced, recommended)")
        case .ms960:  return L("960 ms（较高准确率）", "960 ms (Higher accuracy)")
        case .ms1200: return L("1200 ms（高准确率）", "1200 ms (High accuracy)")
        case .ms2400: return L("2400 ms（最高准确率，延迟较高）", "2400 ms (Max accuracy, higher latency)")
        }
    }

    static func isValidTrainedDelay(_ value: Int) -> Bool {
        value == 2400 || (value >= 80 && value <= 1200 && value.isMultiple(of: 80))
    }

    static func resolve(_ rawValue: String?) -> Int {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let parsed = Int(trimmed),
              isValidTrainedDelay(parsed)
        else {
            return MistralASRConfig.defaultStreamingDelayMs
        }
        return parsed
    }
}

enum MistralContextBiasMode: String, CaseIterable, Sendable {
    case enabled = "enabled"
    case languageMatched = "languageMatched"
    case disabled = "disabled"

    var optionLabel: String {
        switch self {
        case .enabled:         return L("开启（全部热词）", "Enabled (All hotwords)")
        case .languageMatched: return L("按语言过滤（中文/日韩跳过纯英文词）", "Match language (Skip Latin-only in CJK)")
        case .disabled:        return L("关闭", "Disabled")
        }
    }

    static func resolve(_ rawValue: String?) -> MistralContextBiasMode {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let mode = MistralContextBiasMode(rawValue: trimmed)
        else {
            return MistralASRConfig.defaultContextBiasMode
        }
        return mode
    }
}

struct MistralASRConfig: ASRRecognitionModeConfigurable, Sendable {
    static let provider = ASRProvider.mistral
    static let displayName = "Mistral AI"
    static let streamingModel = "voxtral-mini-transcribe-realtime-3-0"
    static let defaultModel = MistralVoxtralModel.miniTranscribe3
    static let defaultStreamingDelayMs = MistralStreamingDelay.ms480.rawValue
    static let defaultContextBiasMode = MistralContextBiasMode.enabled

    /// ISO 639-1 language codes shared by Voxtral 3 Realtime (45 languages) and Batch (53 languages),
    /// plus `zh-Hant` which maps to API code `zh` and applies local Traditional Chinese conversion.
    static let supportedLanguages = [
        "",
        "zh", "zh-Hant", "en", "ja", "ko", "fr", "de", "es", "pt", "it", "nl", "ru", "ar", "hi",
        "id", "ms", "th", "vi", "tl", "tr", "pl", "sv", "uk", "cs", "da", "fi", "no",
        "ro", "el", "hu", "fa", "bn", "ca",
    ]

    static func languageLabel(_ code: String) -> String {
        switch code {
        case "":        return L("自动检测", "Auto-detect")
        case "zh":      return L("中文（简体）", "Chinese (Simplified)")
        case "zh-Hant": return L("中文（繁体）", "Chinese (Traditional)")
        case "en":      return L("英文", "English")
        case "ja":      return L("日语", "Japanese")
        case "ko":      return L("韩语", "Korean")
        default:        return code.uppercased()
        }
    }

    static var credentialFields: [CredentialField] {[
        ASRRecognitionMode.credentialField,
        CredentialField(
            key: "apiKey",
            label: "API Key",
            placeholder: L("Mistral API Key", "Mistral API key"),
            isSecure: true,
            isOptional: false,
            defaultValue: ""
        ),
        CredentialField(
            key: "streamingDelayMs",
            label: L("流式延迟", "Streaming Delay"),
            placeholder: String(defaultStreamingDelayMs),
            isSecure: false,
            isOptional: true,
            defaultValue: String(defaultStreamingDelayMs),
            options: MistralStreamingDelay.allCases.map { FieldOption(value: $0.credentialValue, label: $0.optionLabel) },
            visibleModes: [.streaming]
        ),
        CredentialField(
            key: "model",
            label: L("模型", "Model"),
            placeholder: defaultModel.rawValue,
            isSecure: false,
            isOptional: true,
            defaultValue: defaultModel.rawValue,
            options: MistralVoxtralModel.allCases.map { FieldOption(value: $0.rawValue, label: $0.optionLabel) },
            visibleModes: [.batch]
        ),
        CredentialField(
            key: "language",
            label: L("语言", "Language"),
            placeholder: "auto",
            isSecure: false,
            isOptional: true,
            defaultValue: "",
            options: supportedLanguages.map { FieldOption(value: $0, label: languageLabel($0)) }
        ),
        CredentialField(
            key: "contextBiasMode",
            label: L("热词增强", "Hotword Bias"),
            placeholder: defaultContextBiasMode.rawValue,
            isSecure: false,
            isOptional: true,
            defaultValue: defaultContextBiasMode.rawValue,
            options: MistralContextBiasMode.allCases.map { FieldOption(value: $0.rawValue, label: $0.optionLabel) }
        ),
    ]}

    let recognitionMode: ASRRecognitionMode
    let apiKey: String
    let streamingDelayMs: Int
    let model: MistralVoxtralModel
    let language: String
    let contextBiasMode: MistralContextBiasMode

    init?(credentials: [String: String]) {
        let key = credentials["apiKey"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { return nil }

        let rawMode = credentials[ASRRecognitionMode.credentialKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawModel = credentials["model"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        self.apiKey = key
        if rawMode.isEmpty && MistralVoxtralModel.isLegacyBatchOnlyModel(rawModel) {
            self.recognitionMode = .batch
        } else {
            self.recognitionMode = ASRRecognitionMode(credentialValue: rawMode)
        }
        self.streamingDelayMs = MistralStreamingDelay.resolve(credentials["streamingDelayMs"])
        self.model = MistralVoxtralModel.resolve(rawModel) ?? Self.defaultModel
        let lang = credentials["language"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.language = Self.supportedLanguages.contains(lang) ? lang : ""
        self.contextBiasMode = MistralContextBiasMode.resolve(credentials["contextBiasMode"])
    }

    func toCredentials() -> [String: String] {
        var creds: [String: String] = [
            ASRRecognitionMode.credentialKey: recognitionMode.rawValue,
            "apiKey": apiKey,
            "streamingDelayMs": String(streamingDelayMs),
            "model": model.rawValue,
            "contextBiasMode": contextBiasMode.rawValue,
        ]
        if !language.isEmpty {
            creds["language"] = language
        }
        return creds
    }

    /// Mistral only accepts 2-letter ISO 639-1 codes (`zh`), so `zh-Hant` maps to `zh`.
    var apiLanguageCode: String {
        language == "zh-Hant" ? "zh" : language
    }

    var isCJKLanguage: Bool {
        ["zh", "zh-Hant", "ja", "ko"].contains(language)
    }

    /// Normalizes Chinese output script locally because Mistral's `language` API parameter
    /// only accepts `"zh"` without distinguishing Simplified vs. Traditional characters.
    func normalizeChineseScript(
        _ text: String,
        detectedLanguage: String? = nil,
        appLanguage: AppLanguage = .current
    ) -> String {
        guard !text.isEmpty else { return text }

        if language == "zh" {
            return text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
        }
        if language == "zh-Hant" {
            return text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
        }
        if language.isEmpty && appLanguage == .zh {
            if let detected = detectedLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !detected.isEmpty {
                guard detected == "zh" || detected == "chinese" else { return text }
            } else if !Self.containsChineseWithoutKanaOrHangul(text) {
                return text
            }
            return text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
        }
        return text
    }

    private static func containsChineseWithoutKanaOrHangul(_ text: String) -> Bool {
        var hasCJK = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                return false
            }
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                hasCJK = true
            }
        }
        return hasCJK
    }

    var isValid: Bool {
        !apiKey.isEmpty
    }
}
