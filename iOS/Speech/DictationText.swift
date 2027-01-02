import Foundation
import Type4MeTransferCore

/// From the recognized words to the text to insert: snippets, the mode's
/// text model, then the Text Output settings. The app and the keyboard both
/// run it.
@MainActor
struct DictationText {
    var snippets: [Type4MeTransferPayload.Snippet]
    var llm: Type4MeTransferPayload.Endpoint?
    var log: @MainActor (String) -> Void

    func process(_ raw: String, mode: DictationMode, field: FieldContext?) async -> (text: String, note: String?) {
        // Snippets run before the mode, as on the Mac, so a model sees the
        // corrected words.
        let input = SnippetPattern.apply(snippets, to: raw)
        var output = input
        var note: String?
        let definition = mode.definition
        // The Mac's short-text skip: below the mode's threshold the words go
        // out as recognized, without a round trip to the text model.
        let threshold = definition?.shortTextExemption ?? 0
        let skipsLLM = mode.usesLLM && threshold > 0
            && input.trimmingCharacters(in: .whitespacesAndNewlines).count < threshold
        if skipsLLM {
            log(L("少于 \(threshold) 字，跳过\(mode.title)", "Under \(threshold) characters, so \(mode.title) was skipped"))
        }
        if mode.usesLLM, !skipsLLM {
            let intelliSense = mode.kind == .intelliSense
                ? PhoneIntelliSense.request(text: input, field: field)
                : nil
            if let endpoint = llm, let config = LLMEndpointConfig(endpoint: endpoint),
               let request = intelliSense?.prompt ?? ModePrompts.request(for: mode, text: input) {
                let started = Date()
                do {
                    let client = ChatClient(config: config)
                    output = try await client.complete(system: request.system, user: request.user)
                    if let intelliSense {
                        let checked = PhoneIntelliSense.check(output, input: input, request: intelliSense)
                        output = checked.text
                        if let rejection = checked.rejection {
                            log(L("智能感知结果没通过检查（\(rejection)），已用原文", "Intelli Sense output didn't pass the check (\(rejection)), so your words were used"))
                        }
                        log(L("智能感知场景：\(intelliSense.summary)", "Intelli Sense scene: \(intelliSense.summary)"))
                    }
                    if mode.kind == .translation {
                        let checked = try await checkTranslation(output, raw: input, mode: mode, client: client)
                        output = checked.text
                        note = checked.note
                    }
                    log(L("\(mode.title) 完成，用时 \(Int(Date().timeIntervalSince(started) * 1000)) ms", "\(mode.title) finished in \(Int(Date().timeIntervalSince(started) * 1000)) ms"))
                } catch {
                    note = L("处理失败，已用原文", "Processing failed, so your original words were used")
                    log(L("\(mode.title) 失败：\(error.localizedDescription)", "\(mode.title) failed: \(error.localizedDescription)"))
                }
            } else {
                note = L("没有配置处理模型，已用原文", "No text model is set up, so your original words were used")
            }
        }
        return (TextOutputSettings.format(output, mode: definition), note)
    }

    /// The Mac's rule: a reply confidently in the wrong language gets one
    /// retry with a stricter prompt; a second miss, or an unsafe reply, falls
    /// back to the original words instead of inserting it.
    private func checkTranslation(_ output: String, raw: String, mode: DictationMode, client: ChatClient) async throws -> (text: String, note: String?) {
        let target = ModePrompts.translationTarget(of: mode)
        let validator = TranslationOutputValidator.production
        var candidate = output
        var attempt = TranslationValidationAttempt.initial
        while true {
            switch TranslationValidationPolicy.action(for: validator.validate(candidate, target: target), attempt: attempt) {
            case .accept:
                return (candidate, nil)
            case .retry:
                log(L("翻译结果不是\(target.displayName)，重试一次", "The translation wasn't in \(target.displayName); retrying once"))
                let retry = ModePrompts.translationRetry(for: mode, text: raw)
                candidate = try await client.complete(system: retry.system, user: retry.user)
                attempt = .retry
            case .reject:
                log(L("翻译结果没通过检查（目标\(target.displayName)）", "The translation didn't pass the check (target \(target.displayName))"))
                return (raw, L("翻译结果不是\(target.displayName)，已用原文", "The translation wasn't in \(target.displayName), so your original words were used"))
            }
        }
    }
}
