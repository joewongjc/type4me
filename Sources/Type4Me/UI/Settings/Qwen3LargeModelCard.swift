import SwiftUI

/// User-facing copy for the Qwen3-ASR 1.7B single-model option. Rendered at
/// display time so switching `tf_language` updates an open Settings window.
enum Qwen3LargeSettingsCopy {
    static var cardTitle: String { L("Qwen3-ASR 1.7B 单模型", "Qwen3-ASR 1.7B Single Model") }

    static var useToggleTitle: String { L("使用 1.7B 单模型", "Use 1.7B single model") }

    static var useToggleSubtitle: String {
        L("一个常驻的 1.7B 模型同时负责录音时的实时文字和停止后的整段精准识别，不加载 SenseVoice 和 0.6B。",
          "One resident 1.7B model provides live text while recording and re-transcribes the whole recording on stop, without SenseVoice or 0.6B.")
    }

    static var downloadTitle: String { L("下载模型", "Download model") }

    static func downloadSubtitle(sizeGB: String) -> String {
        L("单模型模式：一个 1.7B 模型同时提供录音时的实时文字和停止后的最终结果。官方未量化权重（约 \(sizeGB) GB），从 ModelScope 或 Hugging Face 下载到本机，逐个文件校验 SHA-256 后才能启用。",
          "Single-model mode: one 1.7B model gives both the live text while recording and the final result on stop. Official unquantized weights (about \(sizeGB) GB), downloaded to this Mac from ModelScope or Hugging Face. Each file is checked against its SHA-256 before the model can be used.")
    }

    static func downloadButton(sizeGB: String) -> String { L("下载 \(sizeGB) GB", "Download \(sizeGB) GB") }
    static var retryButton: String { L("重试", "Retry") }
    static var cancelButton: String { L("取消", "Cancel") }
    static var downloadingTitle: String { L("正在下载", "Downloading") }
    static var verifyingLabel: String { L("正在校验", "Verifying") }
    static var finishingLabel: String { L("正在完成安装", "Finishing installation") }
    static var failedFallback: String { L("下载失败，请重试", "Download failed. Please retry.") }

    static func progressDetail(doneGB: String, totalGB: String) -> String {
        L("已下载 \(doneGB) / \(totalGB) GB", "\(doneGB) of \(totalGB) GB")
    }

    static var modelFilesTitle: String { L("模型文件", "Model files") }
    static func modelFilesSubtitle(sizeGB: String) -> String {
        L("已安装并校验，约 \(sizeGB) GB", "Installed and verified, about \(sizeGB) GB")
    }
    static var deleteButton: String { L("删除", "Delete") }
    static var confirmDeleteButton: String { L("确认删除", "Confirm Delete") }

    static var standardEnginesInactive: String {
        L("1.7B 单模型已启用，以上引擎暂不使用。", "The 1.7B single model is on; the engines above are not used.")
    }

    static func gigabytes(_ bytes: Int64) -> String {
        String(format: "%.1f", Double(bytes) / 1_000_000_000)
    }

    /// Restart or stop the local server after an engine change when this Mac
    /// is using local ASR, or whenever a server is already running for another
    /// reason (local LLM, Qwen3 calibration).
    static func shouldRefreshServer(isLocalProviderDefault: Bool, isServerRunning: Bool) -> Bool {
        isLocalProviderDefault || isServerRunning
    }
}

/// Settings card that lets the user download, enable, and remove the
/// Qwen3-ASR 1.7B single-model engine. No download starts without a click.
struct Qwen3LargeModelCard: View, SettingsCardHelpers {
    /// Whether local ASR is the default provider (server lifecycle follows it).
    let isLocalProviderDefault: Bool

    @State private var installer = Qwen3LargeModelInstaller.shared
    @AppStorage(LocalASREngine.defaultsKey) private var selectedEngineRaw = LocalASREngine.standard.rawValue
    @State private var isSwitching = false
    @State private var switchError: Error?
    @State private var confirmingDelete = false

    private var isSelected: Bool { selectedEngineRaw == LocalASREngine.qwen3Large.rawValue }
    private var totalGB: String { Qwen3LargeSettingsCopy.gigabytes(Qwen3LargeModel.totalBytes) }

    var body: some View {
        settingsGroupCard(Qwen3LargeSettingsCopy.cardTitle, icon: "waveform.badge.magnifyingglass") {
            switch installer.state {
            case .installed:
                installedContent
            case .downloading(let progress):
                downloadingContent(progress)
            case .notInstalled:
                downloadRow(error: nil, isRetry: false)
            case .failed(let error):
                downloadRow(error: error, isRetry: true)
            }
        }
        .onAppear { installer.refresh() }
        .onChange(of: installer.state) { _, newState in
            if newState != .installed { confirmingDelete = false }
        }
    }

    // MARK: Installed

    @ViewBuilder
    private var installedContent: some View {
        settingsOptionRow(
            Qwen3LargeSettingsCopy.useToggleTitle,
            subtitle: Qwen3LargeSettingsCopy.useToggleSubtitle,
            controlWidth: isSwitching ? 110 : SettingsControlWidth.toggle
        ) {
            if isSwitching {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(isSelected ? L("启动中", "Starting") : L("停止中", "Stopping"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TF.settingsTextSecondary)
                }
            } else {
                Toggle("", isOn: Binding(get: { isSelected }, set: setEnabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(TF.settingsInk)
            }
        }
        if let switchError, !isSwitching {
            Text(switchError.localizedDescription)
                .font(.system(size: 10))
                .foregroundStyle(TF.settingsAccentRed)
                .lineLimit(3)
                .textSelection(.enabled)
                .padding(.bottom, 8)
        }

        SettingsDivider()

        settingsOptionRow(
            Qwen3LargeSettingsCopy.modelFilesTitle,
            subtitle: Qwen3LargeSettingsCopy.modelFilesSubtitle(sizeGB: totalGB),
            controlWidth: confirmingDelete ? 200 : SettingsControlWidth.toggle + 30
        ) {
            if confirmingDelete {
                HStack(spacing: 6) {
                    Button(Qwen3LargeSettingsCopy.cancelButton) { confirmingDelete = false }
                        .buttonStyle(.tf(.ghost, size: .small))
                    Button(Qwen3LargeSettingsCopy.confirmDeleteButton, action: deleteModel)
                        .buttonStyle(.tf(.destructive, size: .small))
                }
            } else {
                Button(Qwen3LargeSettingsCopy.deleteButton) { confirmingDelete = true }
                    .buttonStyle(.tf(.ghost, size: .small))
                    .disabled(isSwitching)
            }
        }
    }

    // MARK: Download

    @ViewBuilder
    private func downloadRow(error: Qwen3LargeModelError?, isRetry: Bool) -> some View {
        settingsOptionRow(
            Qwen3LargeSettingsCopy.downloadTitle,
            subtitle: Qwen3LargeSettingsCopy.downloadSubtitle(sizeGB: totalGB),
            controlWidth: 130
        ) {
            Button(isRetry ? Qwen3LargeSettingsCopy.retryButton : Qwen3LargeSettingsCopy.downloadButton(sizeGB: totalGB)) {
                installer.startDownload()
            }
            .buttonStyle(.tf(.secondary, size: .small))
        }
        if isRetry {
            Text(error?.localizedDescription ?? Qwen3LargeSettingsCopy.failedFallback)
                .font(.system(size: 10))
                .foregroundStyle(TF.settingsAccentRed)
                .lineLimit(3)
                .textSelection(.enabled)
                .padding(.bottom, 8)
        }
    }

    private func downloadingContent(_ progress: Qwen3LargeModelInstallJob.Progress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(phaseLabel(progress.phase))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(TF.settingsText)
                Spacer()
                Button(Qwen3LargeSettingsCopy.cancelButton) { installer.cancelDownload() }
                    .buttonStyle(.tf(.ghost, size: .small))
            }
            HStack {
                ProgressView(value: progress.fraction)
                    .progressViewStyle(.linear)
                Text("\(Int(progress.fraction * 100))%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(TF.settingsTextSecondary)
                    .frame(width: 36, alignment: .trailing)
            }
            Text(Qwen3LargeSettingsCopy.progressDetail(
                doneGB: Qwen3LargeSettingsCopy.gigabytes(progress.completedBytes),
                totalGB: Qwen3LargeSettingsCopy.gigabytes(progress.totalBytes)
            ))
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(TF.settingsTextTertiary)
        }
        .padding(.vertical, 10)
    }

    private func phaseLabel(_ phase: Qwen3LargeModelInstallJob.Phase) -> String {
        switch phase {
        case .downloading: return Qwen3LargeSettingsCopy.downloadingTitle
        case .verifying: return Qwen3LargeSettingsCopy.verifyingLabel
        case .finishing: return Qwen3LargeSettingsCopy.finishingLabel
        }
    }

    // MARK: Actions

    private func setEnabled(_ enabled: Bool) {
        selectedEngineRaw = (enabled ? LocalASREngine.qwen3Large : .standard).rawValue
        switchError = nil
        if isLocalProviderDefault {
            applyEngineChange(enabled: enabled)
            return
        }
        Task {
            let running = await SenseVoiceServerManager.shared.isRunning
            guard Qwen3LargeSettingsCopy.shouldRefreshServer(
                isLocalProviderDefault: false, isServerRunning: running
            ) else { return }
            applyEngineChange(enabled: enabled)
        }
    }

    /// Restart the local server with the model for the newly selected engine.
    private func applyEngineChange(enabled: Bool) {
        isSwitching = true
        Task {
            if enabled {
                #if HAS_SHERPA_ONNX
                SenseVoiceASRClient.releaseCachedModels()
                #endif
            }
            do {
                try await SenseVoiceServerManager.shared.start()
            } catch {
                if enabled {
                    selectedEngineRaw = LocalASREngine.standard.rawValue
                    try? await SenseVoiceServerManager.shared.start()
                }
                switchError = error
            }
            isSwitching = false
        }
    }

    private func deleteModel() {
        let wasActive = isSelected
        confirmingDelete = false
        installer.deleteModel()
        selectedEngineRaw = LocalASREngine.standard.rawValue
        if wasActive && isLocalProviderDefault {
            applyEngineChange(enabled: false)
            return
        }
        Task {
            let running = await SenseVoiceServerManager.shared.isRunning
            guard running else { return }
            applyEngineChange(enabled: false)
        }
    }
}
