import Foundation

/// How long dictation waits for LLM post-processing before falling back to the
/// raw ASR text. The default matches the previous hard-coded 15 second budget.
enum LLMPostProcessTimeout {
    static let storageKey = "tf_llmPostProcessTimeout"
    static let defaultSeconds = 15
    static let minimumSeconds = 10
    static let maximumSeconds = 120
    static let selectableSeconds = [10, 15, 20, 30, 45, 60, 90, 120]

    /// Existing HTTP client floors. A shorter user wait must not raise them,
    /// and a longer wait must not be cut off by these older limits.
    static let defaultHTTPRequestTimeout: TimeInterval = 30
    static let defaultHTTPResourceTimeout: TimeInterval = 60
    static let defaultCodexInferenceSeconds = 14

    static func seconds(defaults: UserDefaults = .standard) -> Int {
        normalized(storedValue(in: defaults))
    }

    static func setSeconds(_ seconds: Int, defaults: UserDefaults = .standard) {
        defaults.set(normalized(seconds), forKey: storageKey)
    }

    static func normalized(_ raw: Int?) -> Int {
        guard let raw else { return defaultSeconds }
        return min(max(raw, minimumSeconds), maximumSeconds)
    }

    /// URLRequest idle timeout on the shared LLM HTTP clients. Also applies to
    /// non-dictation calls on those clients (Ask Anything, Revise, connection test).
    static var httpRequestTimeout: TimeInterval {
        max(defaultHTTPRequestTimeout, TimeInterval(seconds()))
    }

    /// URLSession resource timeout on the shared LLM HTTP clients. Same reach as
    /// `httpRequestTimeout` (Ask Anything, Revise, connection test included).
    static var httpResourceTimeout: TimeInterval {
        max(defaultHTTPResourceTimeout, TimeInterval(seconds()))
    }

    /// Codex CLI and App Server inference budget for all callers (including the
    /// connection test). Never shorter than the previous 14s.
    static var codexInferenceDuration: Duration {
        .seconds(max(defaultCodexInferenceSeconds, seconds()))
    }

    static var settingsCardTitle: String {
        L("超时", "Timeout")
    }

    static var settingsLabel: String {
        L("后处理超时", "Post-processing Timeout")
    }

    static var settingsSubtitle: String {
        L(
            "听写时每次等待大模型的最长时间，超时后使用原始识别文本；翻译会提示失败，且可能重试一次，总等待最长可达两倍。较长的设置也会延长随便问、改口和连接测试的超时。",
            "Longest wait for each model request during dictation. After that, the raw transcript is used; translation reports an error instead, and may retry once, for up to twice the total wait. Longer settings also extend timeouts for Ask Anything, Revise, and connection tests."
        )
    }

    static func optionLabel(for seconds: Int) -> String {
        if seconds == defaultSeconds {
            return L("\(seconds) 秒（默认）", "\(seconds) seconds (default)")
        }
        return L("\(seconds) 秒", "\(seconds) seconds")
    }

    static func pickerOptions(currentSeconds: Int) -> [(value: String, label: String)] {
        var values = selectableSeconds
        if !values.contains(currentSeconds) {
            values.append(currentSeconds)
            values.sort()
        }
        return values.map { (String($0), optionLabel(for: $0)) }
    }

    private static func storedValue(in defaults: UserDefaults) -> Int? {
        guard let stored = defaults.object(forKey: storageKey) else { return nil }
        if let value = stored as? Int { return value }
        if let value = stored as? NSNumber { return value.intValue }
        if let value = stored as? String { return Int(value) }
        return nil
    }
}
