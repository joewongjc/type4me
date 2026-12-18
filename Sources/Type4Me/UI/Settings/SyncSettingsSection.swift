import SwiftUI

/// General › Sync Between Macs.
struct SyncSettingsSection: View, SettingsCardHelpers {
    /// Redraws the card when the interface language changes.
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @AppStorage(SyncController.credentialsKey) private var includesCredentials = true

    @State private var controller = SyncController.shared
    @State private var showsSetup = false
    @State private var confirmation: Confirmation?
    @State private var actionError: SyncError?

    private enum Confirmation: Identifiable {
        case disconnect
        case delete
        var id: Self { self }
    }

    var body: some View {
        settingsGroupCard(L("多台 Mac 同步", "Sync Between Macs"), icon: "arrow.triangle.2.circlepath.icloud") {
            if !SyncController.isSupported {
                settingsOptionRow(
                    L("iCloud 同步", "iCloud Sync"),
                    subtitle: L("开发版不参与同步，请在正式版中开启", "Off in developer builds. Turn it on in the release app.")
                ) { EmptyView() }
            } else if controller.status == .notSetUp {
                setupRow
            } else {
                statusRow
                SettingsDivider()
                credentialsRow
                if !controller.devices.isEmpty {
                    SettingsDivider()
                    devicesRow
                }
                SettingsDivider()
                manageRow
            }
        }
        .sheet(isPresented: $showsSetup) {
            SyncSetupSheet { showsSetup = false }
        }
        .alert(item: $confirmation, content: confirmationAlert)
    }

    // MARK: - Rows

    private var setupRow: some View {
        settingsOptionRow(
            L("iCloud 同步", "iCloud Sync"),
            subtitle: L(
                "让多台 Mac 的历史记录和设置保持一致。数据存在你自己的 iCloud 里，不经过 Type4Me 服务器。",
                "Keeps history and settings the same on all your Macs. Data is stored in your own iCloud, never on a Type4Me server."
            )
        ) {
            Button(L("开启", "Set Up")) { showsSetup = true }
                .buttonStyle(.tf(.secondary, size: .small))
        }
    }

    private var statusRow: some View {
        settingsToggleRow(
            L("iCloud 同步", "iCloud Sync"),
            subtitle: SyncStatusText.status(controller.status, lastSync: controller.lastSync),
            isOn: Binding(
                get: { controller.status != .paused },
                set: { controller.setEnabled($0) }
            )
        )
    }

    private var credentialsRow: some View {
        settingsToggleRow(
            L("同步 API Key", "Sync API Keys"),
            subtitle: SyncStatusText.credentials(controller.credentialStatus),
            isOn: Binding(
                get: { includesCredentials && controller.credentialStatus != .unsupported },
                set: { controller.setIncludesCredentials($0) }
            ),
            isEnabled: controller.status != .paused && controller.credentialStatus != .unsupported
        )
    }

    private var devicesRow: some View {
        settingsOptionRow(L("已连接的 Mac", "Connected Macs"), controlWidth: SettingsControlWidth.input) {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(controller.devices) { device in
                    Text(SyncStatusText.device(device))
                        .font(.system(size: 11))
                        .foregroundStyle(TF.settingsTextSecondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var manageRow: some View {
        settingsOptionRow(
            L("管理同步", "Manage Sync"),
            subtitle: actionError.map(SyncStatusText.error),
            controlWidth: SettingsControlWidth.input
        ) {
            HStack(spacing: 8) {
                Button(L("删除同步数据", "Delete Synced Data")) { confirmation = .delete }
                    .buttonStyle(.tf(.destructive, size: .small))
                Button(L("断开这台 Mac", "Disconnect This Mac")) { confirmation = .disconnect }
                    .buttonStyle(.tf(.ghost, size: .small))
                Button(L("立即同步", "Sync Now")) { controller.syncNow() }
                    .buttonStyle(.tf(.secondary, size: .small))
                    .disabled(controller.status == .paused || controller.status == .syncing)
            }
        }
    }

    private func confirmationAlert(_ confirmation: Confirmation) -> Alert {
        switch confirmation {
        case .disconnect:
            Alert(
                title: Text(L("断开这台 Mac？", "Disconnect this Mac?")),
                message: Text(L(
                    "这台 Mac 上的数据会保留，以后不再同步。可以随时重新连接。",
                    "Data on this Mac stays, but it stops syncing. You can reconnect at any time."
                )),
                primaryButton: .destructive(Text(L("断开", "Disconnect"))) {
                    Task { await controller.disconnect() }
                },
                secondaryButton: .cancel(Text(L("取消", "Cancel")))
            )
        case .delete:
            Alert(
                title: Text(L("删除 iCloud 里的同步数据？", "Delete the synced data in iCloud?")),
                message: Text(L(
                    "所有 Mac 都会停止同步，但各自的历史记录和设置都会保留。此操作无法撤销。",
                    "All your Macs stop syncing, but each keeps its own history and settings. This cannot be undone."
                )),
                primaryButton: .destructive(Text(L("删除", "Delete"))) {
                    Task {
                        do {
                            try await controller.deleteSharedData()
                            actionError = nil
                        } catch { actionError = SyncController.syncError(error) }
                    }
                },
                secondaryButton: .cancel(Text(L("取消", "Cancel")))
            )
        }
    }
}

/// Text is built when shown, so it follows a language change.
enum SyncStatusText {
    static func status(_ status: SyncController.Status, lastSync: Date?) -> String {
        switch status {
        case .notSetUp: return L("未开启", "Off")
        case .paused: return L("已暂停", "Paused")
        case .syncing: return L("正在同步…", "Syncing…")
        case .waitingForDownload(let count):
            return L("正在等 iCloud 下载 \(count) 个文件", "Waiting for iCloud to download \(count) files")
        case .incomplete:
            return L("有部分内容没同步成功，会自动重试", "Some items did not sync and will be retried")
        case .failed(let error): return Self.error(error)
        case .idle:
            guard let lastSync else { return L("已开启", "On") }
            let time = lastSync.formatted(
                Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)
            )
            return L("最近检查 \(time)", "Last checked at \(time)")
        }
    }

    static func credentials(_ status: SyncController.CredentialStatus) -> String {
        switch status {
        case .ready:
            L("加密后同步，密钥由 iCloud 钥匙串保管", "Encrypted with a key kept in iCloud Keychain")
        case .waitingForKeychain:
            L("正在等 iCloud 钥匙串。请在每台 Mac 的“系统设置 › Apple 账户 › iCloud”里打开“密码与钥匙串”。",
              "Waiting for iCloud Keychain. On each Mac, turn on Passwords & Keychain in System Settings › Apple Account › iCloud.")
        case .unsupported:
            L("自行编译的版本不能同步 API Key，请在每台 Mac 上分别填写",
              "Self-built copies cannot sync API keys. Enter them on each Mac.")
        }
    }

    static func device(_ device: SyncEngine.Device) -> String {
        if device.isThisMac { return L("\(device.name)（这台）", "\(device.name) (this Mac)") }
        guard let date = device.lastChange else { return device.name }
        let formatted = date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
        )
        return L("\(device.name)，最近更新 \(formatted)", "\(device.name), last update \(formatted)")
    }

    static func error(_ error: SyncError) -> String {
        switch error {
        case .folderUnavailable:
            L("找不到 iCloud 云盘。请在系统设置里登录 Apple 账户并打开 iCloud 云盘。",
              "iCloud Drive was not found. Sign in to your Apple Account in System Settings and turn on iCloud Drive.")
        case .accessDenied:
            L("没有权限访问 iCloud 云盘。请在“系统设置 › 隐私与安全性 › 文件与文件夹”里允许 Type4Me。",
              "Type4Me cannot access iCloud Drive. Allow it in System Settings › Privacy & Security › Files & Folders.")
        case .vaultMissing:
            L("iCloud 里的同步数据不见了。可以断开后重新设置。",
              "The synced data is no longer in iCloud. Disconnect, then set up sync again.")
        case .vaultChanged:
            L("iCloud 里换成了另一份同步数据。请断开后重新连接。",
              "iCloud now holds different synced data. Disconnect, then connect again.")
        case .vaultAlreadyExists:
            L("iCloud 里已经有同步数据了，请改为连接。", "iCloud already has synced data. Connect to it instead.")
        case .vaultDownloading:
            L("iCloud 还在下载同步数据，请稍后再试。", "iCloud is still downloading the synced data. Try again shortly.")
        case .unsupportedVersion:
            L("同步数据来自更新版本的 Type4Me，请先更新这台 Mac 上的应用。",
              "The synced data comes from a newer Type4Me. Update the app on this Mac first.")
        case .keychainUnavailable:
            L("无法把密钥存进 iCloud 钥匙串，请稍后再试。",
              "The key could not be saved to iCloud Keychain. Try again later.")
        case .backupFailed:
            L("本地备份没有成功，为了安全没有开始同步。", "The local backup failed, so sync was not started.")
        case .stateUnavailable:
            L("无法读写本机的同步记录。", "The sync state on this Mac cannot be read or written.")
        case .corruptData(let detail):
            L("同步出错，会自动重试（\(detail)）", "Sync failed and will be retried (\(detail))")
        }
    }

    private static var locale: Locale { Locale(identifier: AppLanguage.current == .zh ? "zh_CN" : "en_US") }
}

// MARK: - Setup

struct SyncSetupSheet: View, SettingsCardHelpers {
    let onClose: () -> Void

    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @State private var probe: SyncController.VaultProbe?
    @State private var keepsOwnSettings = false
    @State private var isWorking = false
    @State private var error: SyncError?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TF.settingsText)
                Spacer()
                TFCloseButton(action: onClose).disabled(isWorking)
            }
            content
            if let error {
                Text(SyncStatusText.error(error))
                    .font(.system(size: 11))
                    .foregroundStyle(TF.settingsAccentRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(20)
        .frame(width: 560)
        .background(TF.settingsBg)
        .interactiveDismissDisabled(isWorking)
        .task { await look() }
    }

    private var title: String {
        probe == .present
            ? L("连接已有的同步数据", "Connect to Your Synced Data")
            : L("开启 iCloud 同步", "Set Up iCloud Sync")
    }

    @ViewBuilder
    private var content: some View {
        switch probe {
        case nil:
            note(L("正在检查 iCloud 云盘…", "Checking iCloud Drive…"))
        case .failed(let error):
            note(SyncStatusText.error(error))
        case .downloading:
            note(SyncStatusText.error(.vaultDownloading))
        case .missing:
            note(L(
                "iCloud 里还没有同步数据，会从这台 Mac 开始建立。如果另一台 Mac 已经开启，请先等 iCloud 同步完，再点“重新检查”。",
                "There is no synced data in iCloud yet, so this Mac will start it. If another Mac already set it up, wait for iCloud to finish and choose Check Again."
            ))
        case .present:
            note(L(
                "历史记录会合并，两边都保留。开始前会先备份这台 Mac 的数据。",
                "History from both sides is kept. This Mac's data is backed up first."
            ))
            settingsOptionRow(
                L("设置以哪边为准", "Settings to Keep"),
                subtitle: L(
                    "两边的快捷键都会保留，只有一边有的模式和词汇也会保留",
                    "Shortcuts from both sides are kept, and so are modes and vocabulary that only one side has"
                )
            ) {
                settingsDropdown(
                    selection: Binding(
                        get: { keepsOwnSettings ? "mac" : "icloud" },
                        set: { keepsOwnSettings = $0 == "mac" }
                    ),
                    options: [
                        ("icloud", L("iCloud 里的设置", "Settings in iCloud")),
                        ("mac", L("这台 Mac 的设置", "Settings on this Mac")),
                    ]
                )
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if probe != nil, probe != .present {
                Button(L("重新检查", "Check Again")) { Task { await look() } }
                    .buttonStyle(.tf(.ghost))
                    .disabled(isWorking)
            }
            Spacer()
            Button(L("取消", "Cancel"), action: onClose)
                .buttonStyle(.tf(.secondary))
                .disabled(isWorking)
            Button {
                Task { await submit() }
            } label: {
                HStack(spacing: 6) {
                    if isWorking { TFSpinner() }
                    Text(probe == .present ? L("连接", "Connect") : L("开启", "Turn On"))
                }
            }
            .buttonStyle(.tf(.primary))
            .keyboardShortcut(.defaultAction)
            .disabled(!canSubmit)
        }
    }

    private var canSubmit: Bool {
        !isWorking && (probe == .missing || probe == .present)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(TF.settingsTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func look() async {
        probe = nil
        error = nil
        probe = await SyncController.probeVault()
    }

    private func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        let role: SyncEngine.Role = probe == .present
            ? (keepsOwnSettings ? .keepsOwnSettings : .adoptsVaultSettings)
            : .creator
        do {
            try await SyncController.shared.setUp(role: role)
            isWorking = false
            onClose()
        } catch {
            isWorking = false
            self.error = SyncController.syncError(error)
            if self.error == .vaultAlreadyExists { probe = .present }
        }
    }
}
