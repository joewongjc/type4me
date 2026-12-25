import SwiftUI

/// Global LLM post-processing settings shown above the selected provider.
struct LLMProcessingSettingsSection: View, SettingsCardHelpers {
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @AppStorage(LLMPostProcessTimeout.storageKey)
    private var storedTimeout = LLMPostProcessTimeout.defaultSeconds

    var body: some View {
        let currentSeconds = LLMPostProcessTimeout.normalized(storedTimeout)
        settingsGroupCard(LLMPostProcessTimeout.settingsCardTitle, icon: "timer") {
            settingsPickerField(
                LLMPostProcessTimeout.settingsLabel,
                subtitle: LLMPostProcessTimeout.settingsSubtitle,
                selection: Binding(
                    get: { String(currentSeconds) },
                    set: { raw in
                        guard let value = Int(raw) else { return }
                        storedTimeout = LLMPostProcessTimeout.normalized(value)
                    }
                ),
                options: LLMPostProcessTimeout.pickerOptions(currentSeconds: currentSeconds).map {
                    FieldOption(value: $0.value, label: $0.label)
                }
            )
        }
        .padding(.bottom, 14)
        .accessibilityElement(children: .contain)
        .id(language)
    }
}
