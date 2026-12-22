import SwiftUI

struct LLMProviderDetailView: View, SettingsCardHelpers {
    let provider: LLMProvider
    let isDefault: Bool
    var draftCoordinator: SettingsDraftCoordinator? = nil
    let onSetAsDefault: (LLMProvider) -> Void
    /// Called with the round-trip time of a successful connection test.
    var onTestSucceeded: ((Duration) -> Void)? = nil

    @State private var llmCredentialValues: [String: String] = [:]
    @State private var savedLLMValues: [String: String] = [:]
    @State private var hasStoredCredentials = false
    @State private var customModeFields: Set<String> = []
    @State private var llmTestStatus: SettingsTestStatus = .idle
    @State private var testTask: Task<Void, Never>?
    @State private var disableThinking = false
    @State private var draftRegistration: SettingsDraftCoordinator.Registration?
    @State private var fetchedModelOptions: [FieldOption] = []
    @State private var isFetchingModels = false
    @StateObject private var magpieStatusModel = MagpieProviderStatusModel()
    private var isDirty: Bool {
        llmCredentialValues != savedLLMValues
    }

    private enum LLMCredentialItem: Identifiable {
        case credential(CredentialField)
        case thinkingMode

        var id: String {
            switch self {
            case .credential(let field): return field.key
            case .thinkingMode: return "thinkingMode"
            }
        }
    }

    private var currentLLMFields: [CredentialField] {
        LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
    }

    private var effectiveLLMValues: [String: String] {
        var result = llmCredentialValues
        if provider == .magpie {
            result["baseURL"] = magpieStatusModel.connection.baseURL.absoluteString
            result["apiKey"] = magpieStatusModel.connection.apiKey
            if (result["model"] == nil || result["model"]?.isEmpty == true) && !magpieStatusModel.connection.model.isEmpty {
                result["model"] = magpieStatusModel.connection.model
            }
            return result
        }
        let fields = currentLLMFields
        for field in fields where result[field.key] == nil && !field.defaultValue.isEmpty {
            result[field.key] = field.defaultValue
        }
        return result
    }

    private var hasLLMCredentials: Bool {
        if provider == .codexCLI {
            return true
        }
        if provider == .ollama {
            let model = (llmCredentialValues["model"] ?? savedLLMValues["model"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !model.isEmpty
        }
        if provider == .magpie {
            let model = (llmCredentialValues["model"] ?? savedLLMValues["model"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !model.isEmpty
        }
        let fields = currentLLMFields
        let required = fields.filter { !$0.isOptional }
        let effective = effectiveLLMValues
        return required.allSatisfy { field in
            !(effective[field.key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        }
    }

    private var selectedLLMModel: String {
        if let model = effectiveLLMValues["model"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty {
            return model
        }
        if let modelField = currentLLMFields.first(where: { $0.key == "model" }),
           !modelField.defaultValue.isEmpty {
            return modelField.defaultValue
        }
        return provider.modelOptions.first?.value ?? ""
    }

    private var selectedThinkingDisableField: ThinkingDisableField? {
        provider.thinkingDisableField(for: selectedLLMModel)
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            configurationSection
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .onAppear {
            loadCredentials()
            registerDraftParticipant()
            if provider == .magpie {
                magpieStatusModel.start()
            }
        }
        .onDisappear {
            draftCoordinator?.unregister(draftRegistration)
            if provider == .magpie {
                magpieStatusModel.stop()
            }
        }
        .onChange(of: provider) { _, newProvider in
            testTask?.cancel()
            llmTestStatus = .idle
            fetchedModelOptions = []
            loadCredentials()
            registerDraftParticipant()
            if newProvider == .magpie {
                magpieStatusModel.start()
            } else {
                magpieStatusModel.stop()
            }
        }
        .onChange(of: magpieStatusModel.connection) { prev, newConn in
            guard provider == .magpie else { return }
            if prev.mode != newConn.mode {
                savedLLMValues["model"] = newConn.model
                llmCredentialValues["model"] = newConn.model
                llmTestStatus = .idle
            }
        }
        .onChange(of: magpieStatusModel.externalModelChangedNotice) { _, newModel in
            guard provider == .magpie, let newModel else { return }
            if isDirty {
                savedLLMValues["model"] = newModel
                llmTestStatus = .notice(String(format: L("Magpie 中的模型已变为 %@", "Magpie switched the model to %@"), newModel))
            } else {
                savedLLMValues["model"] = newModel
                llmCredentialValues["model"] = newModel
            }
        }
    }
    private func registerDraftParticipant() {
        draftRegistration = draftCoordinator?.register(
            .llmCredentials,
            isDirty: { isDirty },
            save: { saveCredentials() },
            discard: { revertCredentials() }
        )
    }
    // MARK: - Header Section

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            BrandIconView(llm: provider, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(provider.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(TF.settingsText)

                    if provider.isLocal {
                        Text(L("本地", "Local"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsTextTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsCardAlt))
                    } else if provider == .codexCLI {
                        Text(L("本机运行时", "Local CLI"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsAccentBlue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsAccentBlue.opacity(0.1)))
                    } else if provider == .magpie {
                        Text(L("本机网关", "Local Gateway"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsAccentBlue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsAccentBlue.opacity(0.12)))
                    } else {
                        Text(L("云端大模型", "Cloud LLM"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TF.settingsTextTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(TF.settingsCardAlt))
                    }
                }
            }

            Spacer()

            // Set as Default Button / Active Badge
            if isDefault {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsAccentBlue)
                    Text(L("默认引擎", "Default Engine"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TF.settingsAccentBlue)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(TF.settingsAccentBlue.opacity(0.12)))
                .overlay(
                    Capsule()
                        .strokeBorder(TF.settingsAccentBlue.opacity(0.25), lineWidth: 0.5)
                )
            } else {
                Button {
                    handleSetAsDefault()
                } label: {
                    Label(L("设为默认", "Set as Default"), systemImage: "star")
                }
                .buttonStyle(.tf(.secondary, size: .small))
                .disabled(!hasLLMCredentials)
                .settingsTooltip(
                    L("请先完善凭据", "Configure credentials first"),
                    isEnabled: !hasLLMCredentials
                )
            }
        }
        .padding(.bottom, 4)
    }

    // MARK: - Configuration Section

    private var configurationSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroupCard(L("参数配置", "Parameters"), icon: "slider.horizontal.3") {
                if provider == .magpie {
                    MagpieProviderSection(
                        statusModel: magpieStatusModel,
                        draftModel: Binding(
                            get: { llmCredentialValues["model"] ?? "" },
                            set: { llmCredentialValues["model"] = $0 }
                        )
                    )
                } else {
                    if provider == .codexCLI {
                        codexRuntimeNotice
                        SettingsDivider()
                    }
                    dynamicCredentialFields
                }
            }

            // Integrated Action Bar
            HStack(alignment: .center, spacing: 8) {
                // Left: Feedback / Error message
                testStatusMessage(status: llmTestStatus)

                Spacer(minLength: 8)

                testResultIndicator(status: llmTestStatus)

                if provider == .magpie {
                    switch magpieStatusModel.state {
                    case .notInstalled:
                        primaryButton(L("下载 Magpie", "Download Magpie")) {
                            if let url = URL(string: "https://usemagpie.ai") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    case .installedNotRunning, .managedOffline:
                        primaryButton(L("打开 Magpie", "Open Magpie")) {
                            MagpieInstallation.openApp()
                        }
                    case .managedOnline:
                        secondaryButton(L("打开 Magpie", "Open Magpie")) {
                            MagpieInstallation.openApp()
                        }
                        if isDirty {
                            revertButton {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    revertCredentials()
                                }
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.95)))
                        }
                        testButton(
                            L("测试连接", "Test"),
                            status: llmTestStatus,
                            isEnabled: !(effectiveLLMValues["model"]?.isEmpty ?? true),
                            isProminent: !isDirty
                        ) { testLLMConnection() }
                        if isDirty {
                            primaryButton(L("保存", "Save"), isEnabled: true) {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    _ = saveCredentials()
                                }
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.95)))
                        }
                    case .directOnline:
                        if isDirty {
                            revertButton {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    revertCredentials()
                                }
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.95)))
                        }
                        testButton(
                            L("测试连接", "Test"),
                            status: llmTestStatus,
                            isEnabled: !(effectiveLLMValues["model"]?.isEmpty ?? true),
                            isProminent: !isDirty
                        ) { testLLMConnection() }
                        if isDirty {
                            primaryButton(L("保存", "Save"), isEnabled: true) {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    _ = saveCredentials()
                                }
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.95)))
                        }
                    }
                } else {
                    // Right: Action buttons with unified design language
                    if isDirty {
                        revertButton {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                revertCredentials()
                            }
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                    }

                    testButton(
                        L("测试连接", "Test"),
                        status: llmTestStatus,
                        isEnabled: hasLLMCredentials,
                        isProminent: !isDirty
                    ) { testLLMConnection() }

                    if isDirty {
                        primaryButton(L("保存", "Save"), isEnabled: true) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                _ = saveCredentials()
                            }
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                    }
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: llmTestStatus)
        }
    }

    private var codexRuntimeNotice: some View {
        Text(L(
            "使用本机已登录的 Codex CLI，无需单独配置 API Key。文本仍会发送到 OpenAI，并消耗 Codex 账号额度。",
            "Uses the Codex CLI already signed in on this Mac, with no separate API key configuration. Text is still sent to OpenAI and uses Codex account quota."
        ))
        .font(.system(size: 11))
        .foregroundStyle(TF.settingsTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }

    // MARK: - Dynamic Credential Fields

    private var dynamicCredentialFields: some View {
        let items: [LLMCredentialItem] = currentLLMFields.map { .credential($0) } +
            (thinkingToggleAvailable ? [.thinkingMode] : [])

        return VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { SettingsDivider() }
                switch item {
                case .credential(let field):
                    credentialFieldRow(field)
                case .thinkingMode:
                    thinkingModeRow
                }
            }
        }
    }

    @ViewBuilder
    private func credentialFieldRow(_ field: CredentialField) -> some View {
        if field.key == "model", provider.isOpenAICompatible {
            let options = fetchedModelOptions.isEmpty ? field.options : fetchedModelOptions
            let allOptions = options + [FieldOption(value: CredentialField.customValue, label: L("其他模型…", "Other model…"))]
            let pickerBinding = Binding<String>(
                get: {
                    if customModeFields.contains(field.key) {
                        return CredentialField.customValue
                    }
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: { newValue in
                    if newValue == CredentialField.customValue {
                        customModeFields.insert(field.key)
                        llmCredentialValues[field.key] = ""
                    } else {
                        customModeFields.remove(field.key)
                        llmCredentialValues[field.key] = newValue
                    }
                }
            )
            let customBinding = Binding<String>(
                get: { llmCredentialValues[field.key] ?? "" },
                set: { llmCredentialValues[field.key] = $0 }
            )
            settingsOptionRow(field.label, subtitle: field.hint, controlWidth: SettingsControlWidth.input) {
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 6) {
                        if isFetchingModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Button {
                                fetchModels()
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.tfIcon())
                            .settingsTooltip(L("从服务商拉取最新模型列表", "Fetch latest models from provider"))
                            .disabled(isFetchingModels || !hasLLMCredentials)
                        }
                        settingsDropdown(
                            selection: pickerBinding,
                            options: allOptions.map { ($0.value, $0.label) }
                        )
                    }
                    if customModeFields.contains(field.key) {
                        FixedWidthTextField(text: customBinding, placeholder: field.placeholder)
                            .padding(.horizontal, 12)
                            .frame(width: SettingsControlWidth.input, height: 36)
                            .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))
                    }
                }
            }
        } else if !field.options.isEmpty && field.allowCustomInput {
            let allOptions = field.options + [FieldOption(value: CredentialField.customValue, label: L("自定义…", "Custom…"))]
            let pickerBinding = Binding<String>(
                get: {
                    if customModeFields.contains(field.key) {
                        return CredentialField.customValue
                    }
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: { newValue in
                    if newValue == CredentialField.customValue {
                        customModeFields.insert(field.key)
                        llmCredentialValues[field.key] = ""
                    } else {
                        customModeFields.remove(field.key)
                        llmCredentialValues[field.key] = newValue
                    }
                }
            )
            let customBinding = Binding<String>(
                get: { llmCredentialValues[field.key] ?? "" },
                set: { llmCredentialValues[field.key] = $0 }
            )
            settingsOptionRow(field.label, subtitle: field.hint, controlWidth: SettingsControlWidth.input) {
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 6) {
                        if field.key == "model", provider.isOpenAICompatible {
                            if isFetchingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Button {
                                    fetchModels()
                                } label: {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.tfIcon())
                                .settingsTooltip(L("从服务商拉取最新模型列表", "Fetch latest models from provider"))
                                .disabled(isFetchingModels || !hasLLMCredentials)
                            }
                        }
                        settingsDropdown(
                            selection: pickerBinding,
                            options: allOptions.map { ($0.value, $0.label) }
                        )
                    }
                    if customModeFields.contains(field.key) {
                        FixedWidthTextField(text: customBinding, placeholder: field.placeholder)
                            .padding(.horizontal, 12)
                            .frame(width: SettingsControlWidth.input, height: 36)
                            .background(RoundedRectangle(cornerRadius: 8).fill(TF.settingsCardAlt))
                    }
                }
            }
        } else if !field.options.isEmpty {
            let pickerBinding = Binding<String>(
                get: {
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: {
                    llmCredentialValues[field.key] = $0
                }
            )
            settingsPickerField(field.label, subtitle: field.hint, selection: pickerBinding, options: field.options)
        } else if field.isSecure {
            let binding = Binding<String>(
                get: { llmCredentialValues[field.key] ?? "" },
                set: {
                    llmCredentialValues[field.key] = $0
                }
            )
            settingsSecureField(field.label, text: binding, prompt: field.placeholder)
        } else {
            let binding = Binding<String>(
                get: {
                    let val = llmCredentialValues[field.key] ?? ""
                    return val.isEmpty ? field.defaultValue : val
                },
                set: {
                    llmCredentialValues[field.key] = $0
                }
            )
            settingsField(field.label, subtitle: field.hint, text: binding, prompt: field.placeholder)
        }
    }

    // MARK: - Thinking Mode Row

    private var thinkingToggleAvailable: Bool {
        selectedThinkingDisableField != nil
    }

    private var thinkingModeBinding: Binding<Bool> {
        Binding(
            get: {
                thinkingToggleAvailable && disableThinking
            },
            set: { newValue in
                guard thinkingToggleAvailable else { return }
                disableThinking = newValue
                LLMThinkingPreference.setDisabled(disableThinking, for: provider)
            }
        )
    }

    private var thinkingToggleDescription: String {
        let model = selectedLLMModel.lowercased()
        if provider == .kimi, model.hasPrefix("kimi-k3") || model.hasPrefix("kimi-k2.7-code") {
            return L("该模型始终思考，不发送 thinking 参数", "This model always thinks; no thinking parameter is sent")
        }
        if provider == .zhipu, model.hasPrefix("glm-5.3") {
            return L("GLM-5.3 始终思考，不发送 thinking 参数", "GLM-5.3 always thinks; no thinking parameter is sent")
        }
        if provider == .claude {
            guard let type = LLMProvider.claudeThinkingOffType(for: selectedLLMModel) else {
                return L("该模型无法关闭思考，不发送 thinking 参数", "This model can't turn thinking off; no thinking parameter is sent")
            }
            return L("发送 thinking: \(type)", "Sends thinking: \(type)")
        }

        switch selectedThinkingDisableField {
        case .thinking:
            return L("发送 thinking: disabled", "Sends thinking: disabled")
        case .enableThinking:
            return L("发送 enable_thinking: false", "Sends enable_thinking: false")
        case .reasoningEffort:
            return L("发送 reasoning_effort: none", "Sends reasoning_effort: none")
        case .reasoning:
            return L("发送 reasoning.effort: none", "Sends reasoning.effort: none")
        case .think:
            return L("发送 think: false", "Sends think: false")
        case nil where provider.needsReasoningSplit:
            return L("不支持关闭，已自动分离 reasoning 内容", "Cannot disable; reasoning is separated")
        default:
            return L("暂无可靠关闭参数，仅隐藏返回中的 <think>", "No reliable disable parameter; hides returned <think>")
        }
    }

    private var thinkingModeRow: some View {
        settingsToggleRow(
            L("禁用思考", "Disable Thinking"),
            subtitle: thinkingToggleDescription,
            isOn: thinkingModeBinding,
            isEnabled: thinkingToggleAvailable
        )
    }

    // MARK: - Credential Loading & Save

    private func loadCredentials() {
        disableThinking = LLMThinkingPreference.isDisabled(for: provider)
        if let values = KeychainService.loadLLMCredentials(for: provider) {
            llmCredentialValues = values
            savedLLMValues = values
            hasStoredCredentials = true
        } else {
            var defaults: [String: String] = [:]
            let fields = LLMProviderRegistry.configType(for: provider)?.credentialFields ?? []
            for field in fields where !field.defaultValue.isEmpty {
                defaults[field.key] = field.defaultValue
            }
            llmCredentialValues = defaults
            savedLLMValues = defaults
            hasStoredCredentials = false
        }
        syncCustomModeFields()
    }

    private func syncCustomModeFields() {
        var custom: Set<String> = []
        for field in currentLLMFields where field.allowCustomInput && !field.options.isEmpty {
            let val = llmCredentialValues[field.key] ?? field.defaultValue
            if !val.isEmpty && !field.options.contains(where: { $0.value == val }) {
                custom.insert(field.key)
            }
        }
        customModeFields = custom
    }

    @discardableResult
    private func saveCredentials() -> Bool {
        let values = effectiveLLMValues
        if provider == .magpie && magpieStatusModel.connection.mode == .managed {
            let targetModel = effectiveLLMValues["model"] ?? ""
            do {
                try MagpieAgentModelWriter.writeModel(targetModel)
                savedLLMValues = llmCredentialValues
                hasStoredCredentials = true
                llmTestStatus = .saved
                return true
            } catch {
                NSLog("[LLMProviderDetailView] Magpie save failed: %@", String(describing: error))
                let msg: String
                if case .busy = (error as? MagpieAgentModelWriter.Failure) {
                    msg = L("Magpie 正在同步上一次修改，请稍后再保存", "Magpie is still syncing your last change. Try saving again in a moment.")
                } else {
                    msg = String(format: L("无法同步到 Magpie：%@ ", "Couldn't sync to Magpie: %@"), error.localizedDescription)
                }
                llmTestStatus = .failed(msg)
                return false
            }
        }
        do {
            try KeychainService.saveLLMCredentials(for: provider, values: values)
            savedLLMValues = llmCredentialValues
            hasStoredCredentials = true
            llmTestStatus = .saved
            return true
        } catch {
            NSLog("[LLMProviderDetailView] Save failed: %@", String(describing: error))
            llmTestStatus = .failed(L("保存失败", "Save failed"))
            return false
        }
    }

    private func revertCredentials() {
        llmCredentialValues = savedLLMValues
        syncCustomModeFields()
        llmTestStatus = .idle
    }

    private func handleSetAsDefault() {
        guard hasLLMCredentials else { return }
        if isDirty || !hasStoredCredentials {
            guard saveCredentials() else { return }
        }
        onSetAsDefault(provider)
    }

    // MARK: - Test Connection & Fetch Models

    private func testLLMConnection() {
        testTask?.cancel()
        llmTestStatus = .testing
        let testValues = effectiveLLMValues
        let currentProvider = provider
        testTask = Task {
            do {
                guard let configType = LLMProviderRegistry.configType(for: currentProvider),
                      let config = configType.init(credentials: testValues)
                else {
                    guard !Task.isCancelled else { return }
                    llmTestStatus = .failed(L("配置无效", "Invalid config"))
                    return
                }
                let llmConfig = config.toLLMConfig()
                let client = LLMClientFactory.make(for: currentProvider)
                let start = ContinuousClock.now
                let reply = try await client.process(
                    text: "hi",
                    prompt: "{text}",
                    config: llmConfig,
                    inputBoundary: .inline,
                    invocationContext: LLMInvocationContext(featureSource: .other, modeName: L("连接测试", "Connection Test"))
                )
                let latency = ContinuousClock.now - start
                guard !Task.isCancelled else { return }
                llmTestStatus = .success(latency)
                onTestSucceeded?(latency)
                NSLog("[LLMProviderDetailView] LLM test OK (%@): %d chars in %@", currentProvider.rawValue, reply.count, String(describing: latency))
            } catch {
                guard !Task.isCancelled else { return }
                NSLog("[LLMProviderDetailView] LLM test failed (%@): %@", currentProvider.rawValue, String(describing: error))
                llmTestStatus = .failed(error.localizedDescription)
            }
        }
    }

    private func fetchModels() {
        guard !isFetchingModels else { return }
        isFetchingModels = true
        let values = effectiveLLMValues
        let currentProvider = provider

        testTask = Task {
            defer { isFetchingModels = false }
            do {
                guard let configType = LLMProviderRegistry.configType(for: currentProvider),
                      let config = configType.init(credentials: values)
                else { return }
                let llmConfig = config.toLLMConfig()
                guard let url = URL(string: "\(llmConfig.baseURL)/models") else { return }
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue("Bearer \(llmConfig.apiKey)", forHTTPHeaderField: "Authorization")
                request.timeoutInterval = 10
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
                let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
                let models = decoded.data
                    .map { FieldOption(value: $0.id, label: $0.id) }
                    .sorted { $0.value < $1.value }
                guard !Task.isCancelled else { return }
                fetchedModelOptions = models
                NSLog("[LLMProviderDetailView] Fetched %d models for %@", models.count, currentProvider.rawValue)
            } catch {
                guard !Task.isCancelled else { return }
                NSLog("[LLMProviderDetailView] Model fetch failed (%@): %@", currentProvider.rawValue, String(describing: error))
            }
        }
    }
}

// MARK: - /v1/models Response

private struct ModelsResponse: Decodable {
    let data: [ModelEntry]
}

private struct ModelEntry: Decodable {
    let id: String
}
