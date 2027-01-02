import Foundation

/// Keeps the keyboard's copy of the setup in step with the app. Call after
/// anything in it changes: services, vocabulary, text output, the switch, or
/// the user's agreement.
@MainActor
enum KeyboardSetupMirror {
    static func refresh() {
        let setup = KeyboardSetup.allowed(
            enabled: SharedSettings.keyboardRecording,
            consented: AIConsent.isGranted,
            asr: ConfigStore.asr
        ) { asr in
            KeyboardSetup(
                asr: asr,
                llm: ConfigStore.llm,
                hotwords: VocabularyStore.shared.hotwords,
                snippets: VocabularyStore.shared.snippets,
                textOutput: TextOutputSettings.current,
                asrUID: ASRIdentityStore.loadOrCreateUID()
            )
        }
        guard let setup else {
            KeyboardSetupStore.remove()
            return
        }
        if KeyboardSetupStore.load() != setup, !KeyboardSetupStore.save(setup) {
            // Better none than one with outdated keys.
            KeyboardSetupStore.remove()
        }
    }

    /// The keyboard can dictate on its own, so it needs no voice session.
    static var isInPlace: Bool {
        SharedSettings.keyboardRecording && KeyboardSetupStore.load() != nil
    }
}
