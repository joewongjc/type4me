import SwiftUI

@main
struct Type4MeApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
                .environment(appDelegate.appState)
                .environment(appDelegate.appUpdater)
                .environment(appDelegate.menuBarControlCenterModel)
                .environment(appDelegate.menuBarActionCoordinator)
        } label: {
            MenuBarIcon.label(isRecording: appDelegate.appState.barPhase == .recording)
        }

        Window(L("Type4Me 设置", "Type4Me Settings"), id: "settings") {
            SettingsView()
                .environment(appDelegate.appState)
                .environment(appDelegate.appUpdater)
                .environment(appDelegate.navigationModel)
                .environment(appDelegate.askAnythingCoordinator)
                .environment(appDelegate.permissionGuideModel)
        }
        .defaultSize(width: 1200, height: 800)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: [])

        Window(L("Type4Me 设置向导", "Type4Me Setup"), id: "setup") {
            SetupWizardView()
                .environment(appDelegate.appState)
                .environment(appDelegate.appUpdater)
                .environment(appDelegate.permissionGuideModel)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: [])

        Window(L("Type4Me 授权引导", "Type4Me Permissions"), id: "permission-guide") {
            PermissionGuideView(model: appDelegate.permissionGuideModel)
                .frame(minWidth: 600, idealWidth: 600, minHeight: 560, idealHeight: 600)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: [])
    }
}

@MainActor
final class RecordingControlCoordinator {
    private let onFollowUpAction: (RecordingControlAction) -> Bool
    private let onStandardAction: (RecordingControlAction) -> Void

    init(
        onFollowUpAction: @escaping (RecordingControlAction) -> Bool,
        onStandardAction: @escaping (RecordingControlAction) -> Void
    ) {
        self.onFollowUpAction = onFollowUpAction
        self.onStandardAction = onStandardAction
    }

    func perform(_ action: RecordingControlAction) {
        if onFollowUpAction(action) { return }
        onStandardAction(action)
    }
}

struct SelectionAskFollowUpStartGate {
    private(set) var generation = 0

    mutating func begin() -> Int {
        generation &+= 1
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func allowsStart(
        token: Int,
        isFollowUpActive: Bool,
        phase: FloatingBarPhase
    ) -> Bool {
        token == generation
            && isFollowUpActive
            && (phase == .preparing || phase == .recording)
    }
}

struct RecordingStartGate {
    private(set) var generation = 0

    mutating func begin() -> Int {
        generation &+= 1
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func allowsStart(token: Int) -> Bool {
        token == generation
    }
}

enum RecordingStartSource: String {
    case hotkey
    case menuBar
    case reviseHotkey
    case reviseMenuBar
    case urlScheme

    var allowsConfiguredInjectionTarget: Bool {
        self == .hotkey || self == .menuBar
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    override convenience init() { self.init(session: RecognitionSession()) }

    init(session: RecognitionSession) {
        self.session = session
        super.init()
        appUpdater.isBusy = { [weak self] in
            guard let self else { return false }
            return self.isTakingInput || self.session.isCompletingInBackground
                || !self.askAnythingCoordinator.canStartNewConversation
                || SettingsDraftCoordinator.shared.hasUnsavedChanges
                || HistoryStore.shared.holdsUpdate
                // The app cannot quit while a sheet is open.
                || NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
        }
    }

    let appState = AppState()
    let appUpdater = AppUpdater()
    let permissionGuideModel = PermissionGuideModel()
    let navigationModel = AppNavigationModel()
    /// Computed dynamically per recording based on audio device topology.
    private var floatingBarController: FloatingBarController?
    private var manualInputController: ManualInputController?
    private var manualInputStartTask: Task<Void, Never>?
    private var manualInputGeneration = 0
    private var isEditingManualInput = false
    let askAnythingStore = AskAnythingStore()
    lazy var askAnythingCoordinator = AskAnythingCoordinator(store: askAnythingStore)
    private var selectionAskController: SelectionAskController?
    private lazy var recordingControlCoordinator = RecordingControlCoordinator(
        onFollowUpAction: { [weak self] action in
            self?.handleAskAnythingRecordingAction(action) == true
        }
    ) { [weak self] action in
        self?.performStandardRecordingAction(action)
    }
    private let hotkeyManager = HotkeyManager()
    private let session: RecognitionSession
    private var selectionAskFollowUpStartGate = SelectionAskFollowUpStartGate()
    private var recordingStartGate = RecordingStartGate()
    /// The start of a Revise that is still reading the text to change. The bar
    /// does not show it yet.
    private var reviseStartToken: Int?
    private var isPreparingRevise: Bool {
        reviseStartToken.map(recordingStartGate.allowsStart(token:)) ?? false
    }
    /// Set when the app is launched/activated by a headless URL recording command,
    /// so the first-run setup wizard is not force-presented over a background
    /// recording the user triggered via Stream Deck / Shortcuts / etc.
    private var suppressSetupWizardForHeadlessLaunch = false
    private var recognitionEventTask: Task<Void, Never>?
    private var backupSchedulerTask: Task<Void, Never>?
    private var recognitionEventContinuation: AsyncStream<RecognitionEvent>.Continuation?
    private var inputDeviceChangeObservers: [NSObjectProtocol] = []

    private var effectiveInputDevice: AudioInputDevice?
    private var hasEstablishedInputDeviceBaseline = false
    lazy var menuBarControlCenterModel = MenuBarControlCenterModel(appState: appState)
    lazy var menuBarActionCoordinator = MenuBarActionCoordinator(
        appDelegate: self,
        model: menuBarControlCenterModel
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[Type4Me] applicationDidFinishLaunching")
        LoginItemRegistrationPolicy.prepareForLaunch()
        // Restore system volume if previous session crashed while volume was lowered
        SystemVolumeManager.restoreIfNeeded()
        #if HAS_CLOUD_SUBSCRIPTION
        AppEditionMigration.migrateIfNeeded()
        Task { await RegionDetector.detect() }
        #endif
        // Show or hide Dock icon based on user preference
        let showDock = UserDefaults.standard.object(forKey: "tf_showDockIcon") as? Bool ?? true
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)
        KeychainService.migrateIfNeeded()
        HotwordStorage.migrateIfNeeded()
        SnippetStorage.migrateIfNeeded()
        AudioInputDevicePreferenceStore.migrateIfNeeded()
        CJKSpacingMode.migrateIfNeeded()
        ClipboardOutputPolicy.migrateIfNeeded()
        RecordingVisualStyle.migrateLegacyPreferenceIfNeeded()
        // Obsolete: speculative LLM was removed; older installs may still hold the override.
        UserDefaults.standard.removeObject(forKey: "tf_enableSpeculativeLLM")

        // Sync hotwords to Volcengine cloud table (async, non-blocking)
        VolcHotwordSyncManager.syncIfNeeded()

        // Deploy bundled models (local variant) before anything touches model paths
        ModelManager.deployBundledModelsIfNeeded()

        DebugFileLogger.startSession()
        DebugFileLogger.log("applicationDidFinishLaunching")
        floatingBarController = FloatingBarController(state: appState)
        appState.onRecordingControlAction = { [weak self] action in
            self?.recordingControlCoordinator.perform(action)
        }

        // Bridge ASR events → AppState for floating bar display
        let session = self.session

        // 历史记录字数迁移（用 session 自带的 historyStore，迁移后 UI 能刷新）
        Task { [weak self] in
            await session.historyStore.migrateCharacterCounts()
            // Every synchronous migration above has already run, and this is the
            // only one that writes history.db. Starting backups only now keeps the
            // launch snapshot a copy of the data the app will actually run on.
            self?.startDataBackupScheduler()
            self?.startSync()
        }
        Task { await askAnythingCoordinator.restoreAfterLaunch() }
        // The Ask Anything page starts recordings through the coordinator before
        // the selection-ask panel has ever been created, so wire its runtime now.
        configureAskAnythingRuntime()
        let appState = self.appState

        SoundFeedback.warmUp()
        AudioInputDeviceMonitor.shared.start()
        observeEffectiveInputDeviceChanges()

        AudioKeepAliveManager.syncState()

        // Pre-warm audio subsystem and ASR connection so the first recording starts instantly
        Task { await session.warmUp() }
        session.warmUpASRConnection()

        // Bridge audio level → isolated meter (no SwiftUI observation overhead)
        Task {
            await session.setOnAudioLevel { level in
                appState.audioLevel.current = level
            }
        }

        let (recognitionEvents, recognitionEventContinuation) = AsyncStream<RecognitionEvent>.makeStream()
        self.recognitionEventContinuation = recognitionEventContinuation
        Task {
            await session.setOnASREvent { event in
                recognitionEventContinuation.yield(event)
            }
        }
        recognitionEventTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await event in recognitionEvents {
                    // Read first: a new recording can be requested during this wait.
                    var completionReason = StopRecordingReason.user
                    if case .completed = event, await session.stoppedByMaxDuration {
                        completionReason = .maxDuration
                    }
                    guard appState.accepts(event) else {
                        if case .error(let error) = event {
                            DebugFileLogger.log("error of the previous recording not shown: \(error)")
                        }
                        self.hotkeyManager.isProcessing = false
                        continue
                    }
                    switch event {
                    case .recordingStarted:
                        break
                    case .sessionReady(let generation):
                        NSLog("[Type4Me] sessionReady event received gen=\(generation)")
                        DebugFileLogger.log("sessionReady event received gen=\(generation), current barPhase=\(String(describing: appState.barPhase))")
                        appState.markRecordingReady(generation: generation)
                        let volumeToken = SystemVolumeManager.reserveAttenuation()
                        Task { @MainActor in
                            let outcome = await StartSoundRouteGate.shared.waitUntilSettled(generation: generation)
                            guard StartSoundPlaybackDecision.shouldPlayStartSound(
                                outcome: outcome,
                                barPhase: appState.barPhase,
                                readyGeneration: appState.recordingReadyGeneration,
                                expectedGeneration: generation
                            ) else {
                                DebugFileLogger.log("playStart aborted stage=main gen=\(generation) outcome=\(outcome) barPhase=\(appState.barPhase)")
                                return
                            }
                            NSLog("[Type4Me] playStart firing gen=\(generation)")
                            DebugFileLogger.log("playStart firing gen=\(generation)")
                            let graceArmer = await session.speechGraceArmer(generation: generation)
                            let playback = await SoundFeedback.playStart(StartSoundRequest(
                                generation: generation,
                                isStillValid: { StartSoundRouteGate.shared.isCurrent(generation: generation) },
                                rebuildPlayer: outcome == .switched || outcome == .timeout,
                                willPlay: graceArmer
                            ))

                            // Volume reduction schedule
                            let targetVolumePercent = SystemVolumeManager.configuredReductionPercent()
                            if targetVolumePercent >= 0 {
                                let soundDurationMs = SoundFeedback.startSoundDurationMs()
                                let soundDuration = Duration.milliseconds(soundDurationMs)
                                let schedule = StartSoundPlaybackDecision.volumeSchedule(for: playback, soundDuration: soundDuration)
                                switch schedule {
                                case .afterSound(let targetInstant):
                                    let remaining = targetInstant - ContinuousClock.now
                                    if remaining > .zero {
                                        try? await Task.sleep(until: targetInstant, clock: .continuous)
                                    }
                                    guard appState.barPhase == .recording,
                                          appState.recordingReadyGeneration == generation,
                                          StartSoundRouteGate.shared.isCurrent(generation: generation) else {
                                        return
                                    }
                                    SystemVolumeManager.lower(to: Float(targetVolumePercent) / 100.0, token: volumeToken)
                                case .immediately:
                                    guard appState.barPhase == .recording,
                                          appState.recordingReadyGeneration == generation,
                                          StartSoundRouteGate.shared.isCurrent(generation: generation) else {
                                        return
                                    }
                                    SystemVolumeManager.lower(to: Float(targetVolumePercent) / 100.0, token: volumeToken)
                                case .none:
                                    break
                                }
                            }
                        }
                    case .ready:
                        break
                    case .startBlocked:
                        guard appState.showStartBlocked() else { break }
                        self.askAnythingRecordingDidEnd(.cancel)
                        self.hotkeyManager.resetActiveState()
                    case .cancelledTextMissing(let keptFirstWords):
                        appState.showCancelledTextMissing(keptFirstWords: keptFirstWords)
                    case .finishHint(let hint):
                        appState.recordingFinishHint = hint
                    case .useFinishingLabel:
                        appState.usesFinishingLabel = true
                    case .willInject:
                        appState.markWillInject()
                    case .enterProcessing:
                        appState.showProcessing()
                    case .transcript(let transcript):
                        appState.setLiveTranscript(transcript)
                    case .completed:
                        self.askAnythingRecordingDidEnd(.finish)
                        appState.stopRecording(reason: completionReason)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .processingLabelOverride(let label):
                        appState.processingLabelOverride = label
                    case .processingResult(let text):
                        appState.showProcessingResult(text)
                        self.hotkeyManager.isProcessing = !appState.outputWasCancelled
                    case .recoveryStarted(let text, let message):
                        appState.showRecovery(text: text, message: message)
                        self.hotkeyManager.isProcessing = false
                        self.hotkeyManager.resetActiveState()
                    case .recoveryPrompt(let text, let message):
                        appState.showRecoveryPrompt(text: text, message: message)
                        self.hotkeyManager.isProcessing = false
                        self.hotkeyManager.resetActiveState()
                    case .recoverySucceeded(let text, let message):
                        appState.showRecoveryResult(text: text, message: message)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .recoveryFailed(let text, let message):
                        appState.showRecoveryResult(text: text, message: message)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .recoveryInterrupted(let text, let message):
                        if appState.barPhase == .recovering {
                            appState.showRecoveryResult(text: text, message: message)
                        }
                        self.hotkeyManager.isProcessing = false
                        self.hotkeyManager.resetActiveState()
                    case .finalized(let text, let injection, let llmFailed):
                        appState.finalize(text: text, outcome: injection, llmFailed: llmFailed)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .macActionResult(let message, let status):
                        appState.showMacActionResult(message: message, status: status)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .selectionAskStarted(
                        let requestID,
                        let question,
                        let selectedText,
                        let contextWasTruncated
                    ):
                        // Closing the bar of a recording that starts next would
                        // leave it recording without one.
                        let startsNext = appState.awaitsRecordingStart
                        if !startsNext { appState.cancel() }
                        self.ensureSelectionAskController().begin(
                            requestID: requestID,
                            question: question,
                            selectedText: selectedText,
                            contextWasTruncated: contextWasTruncated
                        )
                        self.hotkeyManager.isProcessing = !startsNext
                    case .selectionAskAnswerDelta(let requestID, let delta):
                        self.selectionAskController?.appendAnswerDelta(requestID: requestID, delta: delta)
                    case .selectionAskAnswerCompleted(let requestID):
                        self.selectionAskController?.completeAnswer(requestID: requestID)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .selectionAskAnswerFailed(let requestID, let message):
                        self.selectionAskController?.showError(requestID: requestID, message: message)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseProcessing:
                        appState.showReviseProcessing()
                        self.hotkeyManager.isProcessing = true
                    case .reviseCompleted(let text, let message, let undoTicketID):
                        appState.finalizeRevise(text: text, message: message, undoTicketID: undoTicketID)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseFailed(let failure):
                        appState.showReviseError(failure)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseCancelled:
                        appState.cancel()
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .reviseUndone(let text):
                        appState.showReviseUndone(text: text)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    case .error(let error):
                        appState.showError(self.userFacingMessage(for: error))
                        self.askAnythingRecordingDidEnd(.cancel)
                        self.hotkeyManager.isProcessing = false
                        self.safeResetHotkeyState()
                    }
            }
        }

        appState.onReviseUndo = { [weak self] ticketID in
            Task {
                let result = await ReviseCoordinator.shared.undo(ticketID: ticketID)
                await MainActor.run {
                    switch result {
                    case .success(let restoredText):
                        self?.appState.showReviseUndone(text: restoredText)
                    case .failure(let err):
                        self?.appState.showReviseError(err)
                    }
                }
            }
        }

        // Start periodic update checking
        UpdateChecker.shared.startPeriodicChecking(appState: appState)
        LLMPricingSyncService.shared.start()
        appUpdater.onInstallFailure = { [weak self] in
            self?.navigationModel.selectedTab = .about
            self?.presentSettings()
        }
        appUpdater.checkPostUpdateStatus()

        // Reconcile current mode against the active provider before hotkeys are registered.
        refreshModeAvailability()

        // Re-register when modes change in Settings
        NotificationCenter.default.addObserver(
            forName: .modesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.refreshModeAvailability()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .manualInputSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshModeAvailability() }
        }

        NotificationCenter.default.addObserver(
            forName: .pasteLastResultShortcutDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshModeAvailability() }
        }

        NotificationCenter.default.addObserver(
            forName: .reviseSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.refreshModeAvailability()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .asrProviderDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.refreshModeAvailability()
            }
        }

        // Shown once the floating bar is free, so it never covers a dictation.
        NotificationCenter.default.addObserver(
            forName: .historyStoreSaveDelayed, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appState.showTransientNotification(
                    HistoryStore.saveDelayedMessage, kind: .warning, delay: .seconds(5))
            }
        }
        NotificationCenter.default.addObserver(
            forName: .historyStoreSaveRecovered, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appState.showTransientNotification(HistoryStore.saveRecoveredMessage, delay: .seconds(3))
            }
        }

        // Suppress/resume hotkeys during hotkey recording
        NotificationCenter.default.addObserver(
            forName: .hotkeyRecordingDidStart,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.hotkeyManager.isSuppressed = true
            }
        }
        NotificationCenter.default.addObserver(
            forName: .hotkeyRecordingDidEnd,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.hotkeyManager.isSuppressed = false
            }
        }

        permissionGuideModel.hotkeyProbe = { [weak self] in
            self?.hotkeyManager.start() == true
        }

        hotkeyManager.onAccessibilityRevoked = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleAccessibilityRevoked()
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.startHotkeyWithRetry()
        }

        // Show setup wizard on first launch
        #if HAS_CLOUD_SUBSCRIPTION
        let needsSetup = !appState.hasCompletedSetup || appState.appEdition == nil
        #else
        let needsSetup = !appState.hasCompletedSetup
        #endif
        // Only auto-present the first-run setup wizard on a normal, foreground
        // launch. A `type4me://` URL command may cold-launch the app; in that case
        // `application(open:)` sets `suppressSetupWizardForHeadlessLaunch` so the
        // wizard doesn't steal focus over the headless recording.
        if needsSetup {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated {
                    if self?.suppressSetupWizardForHeadlessLaunch == true {
                        DebugFileLogger.log("setup wizard suppressed: headless URL launch")
                        return
                    }
                    self?.presentSetupWizard()
                }
            }
        }

        // Start SenseVoice Python server if local ASR is selected
        let needsLocalServer = KeychainService.selectedASRProvider == .sherpa
        if needsLocalServer {
            if ModelManager.isQwen3ASRBundled {
                Task {
                    do {
                        try await SenseVoiceServerManager.shared.start()
                    } catch {
                        NSLog("[App] SenseVoice server start failed: %@", String(describing: error))
                    }
                }
            } else if KeychainService.selectedASRProvider == .sherpa {
                // Cloud-only build: local ASR not available, switch to default cloud provider
                NSLog("[App] Local ASR not available (cloud build), switching to volcano")
                KeychainService.selectedASRProvider = .volcano
            }
        }

        // UI iteration can open Settings directly without depending on the menu bar
        // status item's visibility. This launch argument is Debug-only and has no
        // effect on normal or release launches.
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--open-settings") {
            NSApp.setActivationPolicy(.regular)
            presentSettingsWhenReady(remainingAttempts: 20)
        } else {
            checkMenuBarVisibility()
        }
        #else
        // Check if menu bar icon is hidden by macOS 26+ "Allow in Menu Bar" setting
        checkMenuBarVisibility()
        #endif

        // Listen for Dock icon preference changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(dockIconPreferenceChanged(_:)),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
    }

    private func refreshModeAvailability() {
        let provider = KeychainService.selectedASRProvider
        appState.reconcileCurrentMode(for: provider)
        updateSelectionAskShortcutHint()
        registerHotkeys(for: provider)
    }

    // MARK: - Actual input device notification

    /// The configured microphone policy and the actual device can differ: a
    /// priority device may be unavailable, while Follow System delegates to
    /// CoreAudio's default input. Notify only when that effective device moves.
    private func observeEffectiveInputDeviceChanges() {
        updateEffectiveInputDevice(notify: false)
        inputDeviceChangeObservers = [
            .audioInputDevicesDidChange,
            .audioInputDevicePreferenceDidChange,
        ].map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    AudioKeepAliveManager.syncMicState()
                    Task {
                        await self?.session.handleInputDeviceChange()
                    }
                    self?.updateEffectiveInputDevice(notify: true)
                }
            }
        }
    }

    private func updateEffectiveInputDevice(notify: Bool) {
        let current = AudioInputDevicePreferenceStore.activeCachedInputDevice()
        guard hasEstablishedInputDeviceBaseline else {
            effectiveInputDevice = current
            hasEstablishedInputDeviceBaseline = true
            return
        }
        guard current?.uid != effectiveInputDevice?.uid else { return }

        let previous = effectiveInputDevice
        effectiveInputDevice = current
        DebugFileLogger.log(
            "audio input changed effective=\(previous?.uid ?? "none") → \(current?.uid ?? "none")"
        )
        guard notify else { return }

        let message: String
        if let current {
            message = L(
                "输入设备已切换至 \(current.name)",
                "Input device switched to \(current.name)"
            )
        } else {
            message = L("未找到可用输入设备", "No input device available")
        }
        appState.showTransientNotification(message)
    }

    // MARK: - Menu bar control center

    /// Runtime settings which affect the next recording are deliberately
    /// locked while a recording is being prepared or captured. The controls
    /// are available again during processing because that session has already
    /// frozen its own context.
    var menuBarRuntimeSettingsAreEditable: Bool {
        switch appState.barPhase {
        case .preparing, .recording, .finishing:
            return false
        case .hidden, .processing, .recovering, .done, .error:
            return true
        }
    }

    func requestMenuBarRecordingStart(modeID: UUID) {
        guard let mode = appState.availableModes.first(where: { $0.id == modeID }) else {
            return
        }
        requestRecordingStart(mode: mode, source: .menuBar)
    }

    func requestMenuBarRecordingControl(_ action: RecordingControlAction) {
        recordingControlCoordinator.perform(action)
    }

    func requestMenuBarReviseStart() {
        requestReviseRecordingStart(source: .reviseMenuBar)
    }

    func selectASRProviderFromMenu(_ provider: ASRProvider) {
        guard !provider.isDeprecated,
              menuBarRuntimeSettingsAreEditable,
              ASRProviderRegistry.capabilities(for: provider).isAvailable
        else { return }

        if !provider.isLocal,
           KeychainService.loadASRConfig(for: provider)?.isValid != true {
            return
        }

        let previousProvider = KeychainService.selectedASRProvider
        guard provider != previousProvider else { return }

        KeychainService.selectedASRProvider = provider

        if previousProvider == .sherpa, provider != .sherpa {
            Task {
                await SenseVoiceServerManager.shared.stopQwen3()
                #if HAS_SHERPA_ONNX
                SenseVoiceASRClient.releaseCachedModels()
                #endif
            }
        }

        if provider == .sherpa {
            let defaults = UserDefaults.standard
            let senseVoiceEnabled = defaults.object(forKey: "tf_sensevoiceEnabled") as? Bool ?? true
            let qwen3FinalEnabled = defaults.object(forKey: "tf_qwen3FinalEnabled") as? Bool ?? true
            if !senseVoiceEnabled && !qwen3FinalEnabled {
                defaults.set(true, forKey: "tf_qwen3FinalEnabled")
            }
            Task {
                do {
                    try await SenseVoiceServerManager.shared.start()
                } catch {
                    await MainActor.run {
                        self.appState.showError(
                            L("本地识别服务启动失败", "Failed to start local recognition service")
                        )
                    }
                }
            }
        }
    }

    func selectLLMProviderFromMenu(_ provider: LLMProvider) {
        guard menuBarRuntimeSettingsAreEditable,
              ModelSettingsHelpers.hasConfiguredCredentials(for: provider)
        else { return }
        guard provider != KeychainService.selectedLLMProvider else { return }
        KeychainService.selectedLLMProvider = provider
    }

    func setTranslationTargetFromMenu(_ language: TranslationLanguage) {
        guard menuBarRuntimeSettingsAreEditable,
              let index = appState.availableModes.firstIndex(
                where: { $0.id == ProcessingMode.translationModeId }
              )
        else { return }

        guard appState.availableModes[index].translationTargetLanguageCode != language.rawValue else { return }
        var modes = appState.availableModes
        modes[index].translationTargetLanguageCode = language.rawValue
        persistModesFromMenu(modes)
    }

    func setCurrentModePunctuationFromMenu(_ punctuationMode: ModePunctuationMode) {
        guard menuBarRuntimeSettingsAreEditable,
              let index = appState.availableModes.firstIndex(
                where: { $0.id == appState.currentMode.id }
              )
        else { return }

        guard appState.availableModes[index].punctuationMode != punctuationMode else { return }
        var modes = appState.availableModes
        modes[index].punctuationMode = punctuationMode
        persistModesFromMenu(modes)
    }

    private func persistModesFromMenu(_ modes: [ProcessingMode]) {
        do {
            try ModeStorage().save(modes)
            appState.availableModes = modes
            if let selected = modes.first(where: { $0.id == appState.currentMode.id }) {
                appState.currentMode = selected
            }
            NotificationCenter.default.post(name: .modesDidChange, object: nil)
            refreshModeAvailability()
        } catch {
            NSLog("[Type4Me] Failed to save menu bar mode setting: %@", String(describing: error))
            appState.showError(L("保存模式设置失败", "Failed to save mode settings"))
        }
    }

    private func requestRecordingStart(mode: ProcessingMode, source: RecordingStartSource) {
        guard !isEditingManualInput else { return }
        guard appState.canRequestRecording else {
            DebugFileLogger.log("\(source.rawValue) record start blocked phase=\(appState.barPhase)")
            return
        }

        let selectedProvider = KeychainService.selectedASRProvider
        let resolvedMode = ASRProviderRegistry.resolvedMode(for: mode, provider: selectedProvider)
        let effectiveMode = appState.availableModes.first(where: { $0.id == resolvedMode.id }) ?? resolvedMode
        let isAutomation = (source == .urlScheme)
        if effectiveMode.executionKind == .selectionAsk {
            askAnythingCoordinator.prepareForExternalNewQuestion()
        }

        let startToken = recordingStartGate.begin()
        let recordingRequestedAt = ContinuousClock.now
        NSLog("[Type4Me] >>> %@: Record START (mode: %@)", source.rawValue, effectiveMode.name)
        DebugFileLogger.log("\(source.rawValue) record start mode=\(effectiveMode.name)")
        appState.selectModeForRecording(effectiveMode)
        appState.startRecording()
        let requestID = appState.recordingRequestID

        Task {
            // Keep the existing session as the only recording owner and wait
            // for its previous teardown before starting a new capture.
            let awaitIdleT0 = ContinuousClock.now
            await self.session.finishCancelledRecordingEarly()
            let ready = await self.session.awaitIdle()
            let awaitIdleDuration = ContinuousClock.now - awaitIdleT0
            if !ready {
                NSLog("[Type4Me] >>> %@: previous session did not reach idle in time", source.rawValue)
                DebugFileLogger.log("\(source.rawValue) start: awaitIdle timed out")
            }
            let canStart = await MainActor.run {
                self.recordingStartGate.allowsStart(token: startToken)
            }
            guard canStart else {
                NSLog("[Type4Me] >>> %@: start aborted by start gate token invalidation", source.rawValue)
                DebugFileLogger.log("\(source.rawValue) start aborted by start gate token invalidation")
                return
            }
            await self.session.startRecording(
                mode: effectiveMode,
                requestedAt: recordingRequestedAt,
                awaitIdleDuration: awaitIdleDuration,
                isAutomation: isAutomation,
                requestID: requestID
            )
        }
    }



    private func requestReviseRecordingStart(source: RecordingStartSource) {
        guard menuBarRuntimeSettingsAreEditable else {
            DebugFileLogger.log("\(source.rawValue) revise start blocked phase=\(appState.barPhase)")
            return
        }

        let startToken = recordingStartGate.begin()
        reviseStartToken = startToken
        DebugFileLogger.log("\(source.rawValue) revise start")
        Task {
            let prepResult = await ReviseCoordinator.shared.prepareForRecording()
            let canStart = await MainActor.run {
                self.recordingStartGate.allowsStart(token: startToken)
            }
            guard canStart else {
                if case .success(let prepared) = prepResult {
                    await ReviseCoordinator.shared.cancel(transactionID: prepared.transactionID)
                }
                return
            }

            switch prepResult {
            case .success(let prepared):
                let requestID = await MainActor.run {
                    self.reviseStartToken = nil
                    self.appState.startReviseRecording()
                    return self.appState.recordingRequestID
                }
                await self.session.startReviseRecording(prepared, requestID: requestID)
            case .failure(let failure):
                await MainActor.run {
                    self.reviseStartToken = nil
                    SoundFeedback.playError()
                    self.appState.showReviseError(failure)
                    self.hotkeyManager.resetActiveState()
                }
            }
        }
    }

    private func updateSelectionAskShortcutHint() {
        let hint = appState.availableModes
            .first(where: { $0.id == ProcessingMode.selectionAskId })?
            .hotkeyBindings
            .map { HotkeyRecorderView.keyDisplayName(keyCode: $0.keyCode, modifiers: $0.modifiers) }
            .joined(separator: " / ") ?? ""
        askAnythingCoordinator.updateFollowUpShortcutHint(hint)
    }

    private func configureAskAnythingRuntime() {
        askAnythingCoordinator.configureRuntime(
            onStartFollowUp: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onStartNewQuestion: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onFinishFollowUp: { [weak self] in
                self?.finishSelectionAskFollowUp()
            },
            onCancelFollowUp: { [weak self] in
                self?.cancelSelectionAskFollowUp()
            }
        )
    }

    /// Finishes or cancels an Ask Anything recording through the shared
    /// coordinator, which also owns recordings started from the main window
    /// while no selection-ask panel exists.
    private func handleAskAnythingRecordingAction(_ action: RecordingControlAction) -> Bool {
        switch action {
        case .finish: askAnythingCoordinator.finishActiveFollowUp()
        case .cancel: askAnythingCoordinator.cancelActiveFollowUp()
        }
    }

    private func askAnythingRecordingDidEnd(_ action: RecordingControlAction) {
        if let selectionAskController {
            selectionAskController.recordingDidEnd(action)
        } else {
            askAnythingCoordinator.recordingDidEnd(action)
        }
    }

    @discardableResult
    private func ensureSelectionAskController() -> SelectionAskController {
        if let selectionAskController { return selectionAskController }
        let controller = SelectionAskController(
            coordinator: askAnythingCoordinator,
            onStartFollowUp: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onStartNewQuestion: { [weak self] requestContext in
                self?.startSelectionAskFollowUp(requestContext: requestContext) ?? false
            },
            onFinishFollowUp: { [weak self] in
                self?.finishSelectionAskFollowUp()
            },
            onCancelFollowUp: { [weak self] in
                self?.cancelSelectionAskFollowUp()
            },
            onOpenInType4Me: { [weak self] sessionID in
                self?.presentAskAnything(sessionID: sessionID)
            },
            onBecameReleasable: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.releaseSelectionAskControllerIfPossible()
                }
            }
        )
        selectionAskController = controller
        return controller
    }

    private func releaseSelectionAskControllerIfPossible() {
        guard selectionAskController?.isReleasable == true else { return }
        selectionAskController?.releasePanelResources()
        selectionAskController = nil
        Task { await askAnythingStore.shrinkMemory() }
    }

    private func toggleManualInput() {
        if isEditingManualInput {
            cancelManualInput()
            return
        }
        let modes = appState.availableModes.filter(\.supportsManualInput)
        guard !modes.isEmpty, [.hidden, .done, .error].contains(appState.barPhase) else {
            hotkeyManager.resetActiveState()
            return
        }
        isEditingManualInput = true
        manualInputGeneration &+= 1
        let generation = manualInputGeneration
        registerHotkeys(for: KeychainService.selectedASRProvider)
        floatingBarController?.setManualInputEditing(true)
        appState.startRecording(showsPanel: false)
        let requestID = appState.recordingRequestID
        manualInputStartTask = Task { [weak self] in
            guard let self else { return }
            let idle = await self.session.awaitIdle()
            guard !Task.isCancelled, self.manualInputGeneration == generation else { return }
            guard idle else {
                self.cancelManualInput()
                return
            }
            let ready = await self.session.startManualInput(modes: modes, requestID: requestID)
            guard !Task.isCancelled, self.manualInputGeneration == generation else { return }
            guard ready else {
                self.cancelManualInput()
                return
            }
            self.appState.markRecordingReady()
            let controller = ManualInputController(modes: modes,
                onSubmit: { [weak self] mode in self?.submitManualInput(mode: mode) },
                onCancel: { [weak self] in self?.cancelManualInput() })
            self.manualInputController = controller
            controller.show()
            self.manualInputStartTask = nil
        }
    }

    private func submitManualInput(mode: ProcessingMode) {
        guard isEditingManualInput, mode.supportsManualInput,
              let text = manualInputController?.submittedText() else { return }
        manualInputController?.close()
        manualInputController = nil
        isEditingManualInput = false
        appState.selectModeForRecording(mode)
        registerHotkeys(for: KeychainService.selectedASRProvider)
        appState.appendSegment(text, isConfirmed: true)
        floatingBarController?.setManualInputEditing(false)
        appState.stopRecording(reason: .manualInput)
        hotkeyManager.resetActiveState()
        hotkeyManager.isProcessing = true
        Task { await session.submitManualInput(text, mode: mode) }
    }

    private func cancelManualInput() {
        guard isEditingManualInput else { return }
        manualInputGeneration &+= 1
        let generation = manualInputGeneration
        let startTask = manualInputStartTask
        startTask?.cancel()
        manualInputStartTask = nil
        manualInputController?.close()
        manualInputController = nil
        // Keep the session reserved until startup and cancellation have both drained.
        Task {
            await startTask?.value
            await session.cancelRecording()
            guard manualInputGeneration == generation else { return }
            isEditingManualInput = false
            registerHotkeys(for: KeychainService.selectedASRProvider)
            appState.cancel()
            floatingBarController?.setManualInputEditing(false)
            hotkeyManager.resetActiveState()
        }
    }

    private func registerHotkeys(for provider: ASRProvider) {
        let availableModes = appState.availableModes
        let modes = isEditingManualInput
            ? (manualInputController?.draft.modes ?? availableModes.filter(\.supportsManualInput))
            : ASRProviderRegistry.supportedModes(from: availableModes, for: provider)
        var bindings: [ModeBinding] = modes.flatMap { mode -> [ModeBinding] in
            let capturedMode = mode
            let onStart: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                if MainActor.assumeIsolated({ self.isEditingManualInput }) {
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    return
                }

                if capturedMode.executionKind == .selectionAsk,
                   MainActor.assumeIsolated({ self.selectionAskController?.isVisible == true }) {
                    let wasRecording = MainActor.assumeIsolated {
                        self.selectionAskController?.isRecordingFollowUp == true
                    }
                    let handled = MainActor.assumeIsolated {
                        self.selectionAskController?.performPrimaryFollowUpAction() == true
                    }
                    if !handled || wasRecording {
                        MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    }
                    return
                }

                if capturedMode.executionKind == .selectionAsk,
                   MainActor.assumeIsolated({
                       NSApp.isActive && self.navigationModel.selectedTab == .askAnything
                   }) {
                    let handled = MainActor.assumeIsolated {
                        if self.askAnythingCoordinator.hasActiveConversation {
                            return self.askAnythingCoordinator.performPrimaryFollowUpAction()
                        }
                        return self.askAnythingCoordinator.startNewQuestionRecording()
                    }
                    if !handled {
                        MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    }
                    return
                }

                let phase = MainActor.assumeIsolated { self.appState.barPhase }

                // Safety: if already recording, the toggle state is out of sync.
                // Redirect to stop so we don't discard accumulated text.
                if phase == .recording || phase == .preparing {
                    NSLog("[Type4Me] >>> HOTKEY: toggle desync – onStart while recording, redirecting to STOP (phase=%@)", String(describing: phase))
                    DebugFileLogger.log("hotkey toggle desync: onStart while recording, redirecting to stop phase=\(phase)")

                    MainActor.assumeIsolated {
                        if phase == .preparing {
                            self.recordingStartGate.invalidate()
                            self.selectionAskFollowUpStartGate.invalidate()
                        }
                        self.hotkeyManager.resetActiveState()
                        self.appState.stopRecording()
                    }
                    if phase == .preparing {
                        Task { await self.session.cancelRecording() }
                    } else {
                        Task {
                            await self.session.stopRecording()
                        }
                    }
                    return
                }

                if phase == .recovering {
                    NSLog("[Type4Me] >>> HOTKEY: recovery press")
                    DebugFileLogger.log("hotkey recovery press")
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    let selectedProvider = KeychainService.selectedASRProvider
                    let resolvedMode = ASRProviderRegistry.resolvedMode(for: capturedMode, provider: selectedProvider)
                    let effectiveMode = availableModes.first(where: { $0.id == resolvedMode.id }) ?? resolvedMode
                    Task {
                        let action = await self.session.handleRecoveryHotkeyPress()
                        guard action == .interrupted else { return }
                        let requestID = await MainActor.run {
                            self.appState.selectModeForRecording(effectiveMode)
                            self.appState.startRecording()
                            return self.appState.recordingRequestID
                        }
                        await self.session.startRecording(
                            mode: effectiveMode,
                            isAutomation: false,
                            requestID: requestID
                        )
                    }
                    return
                }

                // Block new recording while LLM/injection is still in progress.
                // The current session must finish (paste + history save) before a new one can start.
                // A cancelled one is waited for instead, like behind a closed bar.
                if phase == .processing, MainActor.assumeIsolated({ !self.appState.canRequestRecording }) {
                    NSLog("[Type4Me] >>> HOTKEY: onStart blocked – still processing")
                    DebugFileLogger.log("hotkey onStart blocked: still processing")
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    return
                }

                MainActor.assumeIsolated {
                    self.requestRecordingStart(mode: capturedMode, source: .hotkey)
                }
            }
            let onStop: @Sendable () -> Void = { [weak self] in
                guard let self else { return }

                if capturedMode.executionKind == .selectionAsk,
                   MainActor.assumeIsolated({ self.askAnythingCoordinator.isRecordingFollowUp }) {
                    _ = MainActor.assumeIsolated {
                        self.handleAskAnythingRecordingAction(.finish)
                    }
                    return
                }

                let phase = MainActor.assumeIsolated { self.appState.barPhase }
                NSLog("[Type4Me] >>> HOTKEY: Record STOP (phase=%@)", String(describing: phase))
                DebugFileLogger.log("hotkey record stop phase=\(phase)")
                if phase == .recovering {
                    MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                    Task { _ = await self.session.handleRecoveryHotkeyPress() }
                    return
                }

                MainActor.assumeIsolated {
                    if phase == .preparing {
                        self.recordingStartGate.invalidate()
                        self.selectionAskFollowUpStartGate.invalidate()
                    }
                    self.appState.stopRecording()
                }
                if phase == .preparing {
                    Task { await self.session.cancelRecording() }
                } else {
                    Task {
                        await self.session.stopRecording()
                    }
                }
            }
            let onAbort: @Sendable () -> Void = { [weak self] in
                guard let self else { return }

                if capturedMode.executionKind == .selectionAsk {
                    let isAskVisible = MainActor.assumeIsolated { self.selectionAskController?.isVisible == true }
                    let isFollowUp = MainActor.assumeIsolated { self.selectionAskController?.isRecordingFollowUp == true }
                    if isAskVisible && isFollowUp {
                        _ = MainActor.assumeIsolated {
                            self.selectionAskController?.handleActiveRecordingAction(.cancel)
                        }
                        return
                    }

                    let isCoordinatorFollowUp = MainActor.assumeIsolated { self.askAnythingCoordinator.isRecordingFollowUp }
                    if isCoordinatorFollowUp {
                        _ = MainActor.assumeIsolated {
                            self.askAnythingCoordinator.cancelActiveFollowUp()
                        }
                        return
                    }
                }

                NSLog("[Type4Me] >>> HOTKEY: Record ABORT (full discard)")
                DebugFileLogger.log("hotkey record abort: full discard")

                MainActor.assumeIsolated {
                    self.recordingStartGate.invalidate()
                    self.selectionAskFollowUpStartGate.invalidate()
                    self.appState.cancel()
                }
                SoundFeedback.cancelActiveFeedback()
                Task {
                    await self.session.cancelRecording()
                }
            }

            // Fan out: one ModeBinding per hotkey binding, all sharing this mode's callbacks.
            return mode.hotkeyBindings.map { hk in
                ModeBinding(
                    bindingId: hk.id,
                    modeId: mode.id,
                    keyCode: CGKeyCode(hk.keyCode),
                    modifiers: CGEventFlags(rawValue: hk.modifiers ?? 0),
                    style: hk.style,
                    releaseAllKeys: hk.releaseAllKeys,
                    onStart: onStart,
                    onStop: onStop,
                    onAbort: onAbort
                )
            }
        }

        let reviseSettings = ReviseSettingsStore.shared.load()
        if !isEditingManualInput, reviseSettings.enabled && ReviseSettingsStore.isRuntimeEnabled,
           let hk = reviseSettings.hotkey {
            let reviseOnStart: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.requestReviseRecordingStart(source: .reviseHotkey)
                }
            }
            let reviseOnStop: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                let phase = MainActor.assumeIsolated { self.appState.barPhase }
                MainActor.assumeIsolated {
                    if phase == .preparing {
                        self.recordingStartGate.invalidate()
                        self.selectionAskFollowUpStartGate.invalidate()
                    }
                    self.appState.stopRecording()
                }
                if phase == .preparing {
                    Task { await self.session.cancelRecording() }
                } else {
                    Task { await self.session.stopRecording() }
                }
            }
            let reviseOnAbort: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                NSLog("[Type4Me] >>> HOTKEY: Revise ABORT (full discard)")
                DebugFileLogger.log("hotkey revise abort: full discard")

                MainActor.assumeIsolated {
                    self.recordingStartGate.invalidate()
                    self.appState.cancel()
                }
                SoundFeedback.cancelActiveFeedback()
                Task {
                    await ReviseCoordinator.shared.cancelActiveTransaction()
                    await self.session.cancelRecording()
                }
            }
            let reviseBinding = ModeBinding(
                bindingId: hk.id,
                owner: .globalAction(.revise),
                keyCode: CGKeyCode(hk.keyCode),
                modifiers: CGEventFlags(rawValue: hk.modifiers ?? 0),
                style: hk.style,
                onStart: reviseOnStart,
                onStop: reviseOnStop,
                onAbort: reviseOnAbort,
                onBusyConflict: { [weak self] in
                    Task { @MainActor [weak self] in
                        SoundFeedback.playError()
                        self?.appState.showError(L("请先完成当前操作", "Please finish current operation"))
                    }
                }
            )
            bindings.append(reviseBinding)
        }

        if let key = ManualInputSettings.load(modes: availableModes),
           ManualInputSettings.conflict(keyCode: key.keyCode, modifiers: key.modifiers, modes: availableModes) == nil {
            let toggle: @Sendable () -> Void = { [weak self] in
                MainActor.assumeIsolated { self?.toggleManualInput() }
            }
            bindings.append(ModeBinding(
                bindingId: key.id, owner: .manualInput, keyCode: CGKeyCode(key.keyCode),
                modifiers: CGEventFlags(rawValue: key.modifiers ?? 0), style: .toggle,
                onStart: toggle, onStop: toggle,
                onAbort: { [weak self] in MainActor.assumeIsolated { self?.cancelManualInput() } }))
        }
        if let key = PasteLastResultShortcut.load(),
           PasteLastResultShortcut.conflict(keyCode: key.keyCode, modifiers: key.modifiers, modes: availableModes) == nil {
            bindings.append(ModeBinding(
                bindingId: key.id, owner: .globalAction(.pasteLastResult), keyCode: CGKeyCode(key.keyCode),
                modifiers: CGEventFlags(rawValue: key.modifiers ?? 0), style: .toggle,
                onStart: { [weak self] in MainActor.assumeIsolated { self?.pasteLastResult() } },
                onStop: {}
            ))
        }
        hotkeyManager.onManualModePress = { [weak self] id in
            MainActor.assumeIsolated {
                guard let self, self.isEditingManualInput else { return false }
                if let mode = self.manualInputController?.draft.modes.first(where: { $0.id == id }) {
                    self.submitManualInput(mode: mode)
                }
                return true
            }
        }
        hotkeyManager.passesEscapeToInputMethod = { [weak self] in
            MainActor.assumeIsolated { self?.manualInputController?.hasMarkedText == true }
        }
        hotkeyManager.registerBindings(bindings)

        // Cross-mode finish: user pressed mode B's key while mode A was recording.
        // The preference decides whether mode A or mode B processes the recording.
        hotkeyManager.onCrossModeFinish = { [weak self] newModeId in
            guard let self else { return }
            guard let newMode = availableModes.first(where: { $0.id == newModeId }) else { return }
            let phase = MainActor.assumeIsolated { self.appState.barPhase }
            let startingMode = MainActor.assumeIsolated { self.appState.currentMode }
            let allowsModeSwitch = CrossModeFinishPreference.isEnabled()
            let resolvedMode: ProcessingMode?
            if allowsModeSwitch {
                let selectedProvider = KeychainService.selectedASRProvider
                let res = ASRProviderRegistry.resolvedMode(for: newMode, provider: selectedProvider)
                resolvedMode = availableModes.first(where: { $0.id == res.id }) ?? res
            } else {
                resolvedMode = nil
            }

            let decision = CrossModeFinishRouter.decide(
                phase: phase,
                startingMode: startingMode,
                newMode: newMode,
                resolvedMode: resolvedMode,
                allowsModeSwitch: allowsModeSwitch
            )

            switch decision {
            case .recover:
                MainActor.assumeIsolated { self.hotkeyManager.resetActiveState() }
                Task { _ = await self.session.handleRecoveryHotkeyPress() }
            case .cancel:
                NSLog("[Type4Me] >>> HOTKEY: Cross-mode finish cancelled in preparing phase")
                DebugFileLogger.log("hotkey cross-mode finish cancelled in preparing phase")
                MainActor.assumeIsolated {
                    self.recordingStartGate.invalidate()
                    self.selectionAskFollowUpStartGate.invalidate()
                    self.appState.stopRecording()
                }
                Task {
                    await self.session.cancelRecording()
                }
            case .finish(let processingMode, let allowsSwitch):
                NSLog(
                    "[Type4Me] >>> HOTKEY: Cross-mode finish (start=%@, end=%@, process=%@)",
                    startingMode.name,
                    newMode.name,
                    processingMode.name
                )
                DebugFileLogger.log(
                    "hotkey cross-mode finish start=\(startingMode.name) end=\(newMode.name) process=\(processingMode.name)"
                )
                MainActor.assumeIsolated {
                    if allowsSwitch {
                        self.appState.currentMode = processingMode
                        self.appState.updateFinishHint(for: processingMode)
                    }
                    self.appState.stopRecording()
                }
                Task {
                    if allowsSwitch {
                        await self.session.switchMode(to: processingMode)
                    }
                    await self.session.stopRecording()
                }
            case .ignore:
                break
            }
        }

        // ESC abort: skip injection but let recognition/clipboard/history proceed.
        // Returns true if the abort was actually handled (ESC should be swallowed).
        hotkeyManager.onESCAbort = { [weak self] in
            guard let self else { return false }
            if self.isEditingManualInput {
                self.cancelManualInput()
                return true
            }
            if MainActor.assumeIsolated({
                self.askAnythingCoordinator.isRecordingFollowUp
            }) {
                return MainActor.assumeIsolated {
                    self.handleAskAnythingRecordingAction(.cancel)
                }
            }
            let phase = appState.barPhase
            if self.isPreparingRevise {
                DebugFileLogger.log("hotkey ESC cancels revise start phase=\(phase)")
                self.recordingStartGate.invalidate()
                return true
            }
            guard phase == .recording || phase == .processing || phase == .preparing else {
                return false  // Not in an active session, let ESC pass through
            }
            NSLog("[Type4Me] >>> HOTKEY: ESC abort injection (phase=%@)", String(describing: phase))
            DebugFileLogger.log("hotkey ESC abort injection phase=\(phase)")
            if phase == .preparing {
                MainActor.assumeIsolated {
                    self.recordingStartGate.invalidate()
                    self.selectionAskFollowUpStartGate.invalidate()
                    self.appState.stopRecording()
                }
                Task { await self.session.cancelRecording() }
            } else {
                Task { await self.appState.cancelOutput(of: self.session) }
            }
            return true
        }

    }

    private func pasteLastResult() {
        guard MenuBarPresentation.canStartRecording(in: appState.barPhase) else { return }
        guard let target = LastResultPasteTarget.capture() else {
            showPasteLastResultOutcome(.unavailable)
            return
        }
        Task {
            let outcome = await session.pasteLastResult(into: target)
            if MenuBarPresentation.canStartRecording(in: appState.barPhase) {
                showPasteLastResultOutcome(outcome)
            }
        }
    }

    private func showPasteLastResultOutcome(_ outcome: LastResultPasteOutcome) {
        switch outcome {
        case .inserted:
            break
        case .noResult:
            appState.showTransientNotification(L("暂无可粘贴的结果", "No dictation result to paste"))
        case .unavailable:
            appState.showTransientNotification(L("无法在当前输入框粘贴", "Can't paste into the current field"))
        case .unconfirmed:
            appState.showTransientNotification(L("请检查上一条结果是否已粘贴", "Check whether the last result was pasted"))
        }
    }

    private func startSelectionAskFollowUp(requestContext: SelectionAskRequestContext) -> Bool {
        let phase = appState.barPhase
        guard phase != .processing || appState.canRequestRecording else {
            DebugFileLogger.log("selectionAsk follow-up blocked: still processing")
            return false
        }
        guard phase != .recording, phase != .preparing else {
            DebugFileLogger.log("selectionAsk follow-up blocked: another recording is active")
            return false
        }

        let selectedProvider = KeychainService.selectedASRProvider
        let availableModes = appState.availableModes
        let resolvedMode = ASRProviderRegistry.resolvedMode(for: .selectionAsk, provider: selectedProvider)
        let effectiveMode = availableModes.first(where: { $0.id == resolvedMode.id }) ?? resolvedMode

        let recordingRequestedAt = ContinuousClock.now
        DebugFileLogger.log("selectionAsk follow-up start")
        let generation = selectionAskFollowUpStartGate.begin()
        appState.selectModeForRecording(effectiveMode)
        appState.startRecording()
        let requestID = appState.recordingRequestID
        Task {
            let ready = await self.session.awaitIdle()
            if !ready {
                DebugFileLogger.log("selectionAsk follow-up start: awaitIdle timed out")
            }
            let shouldStart = await MainActor.run {
                self.selectionAskFollowUpStartGate.allowsStart(
                    token: generation,
                    isFollowUpActive: self.askAnythingCoordinator.isRecordingFollowUp,
                    phase: self.appState.barPhase
                )
            }
            guard shouldStart else {
                DebugFileLogger.log("selectionAsk follow-up start: cancelled before session start")
                // The answer to a previous question can take over the panel.
                if self.appState.awaitsRecordingStart, self.appState.recordingRequestID == requestID {
                    self.appState.cancel()
                    self.hotkeyManager.resetActiveState()
                }
                return
            }
            await self.session.setSelectionAskRequestContext(requestContext)
            await self.session.startRecording(
                mode: effectiveMode,
                requestedAt: recordingRequestedAt,
                isAutomation: false,
                requestID: requestID
            )
        }
        return true
    }

    private func finishSelectionAskFollowUp() {
        let phase = appState.barPhase
        DebugFileLogger.log("selectionAsk follow-up finish phase=\(phase)")
        selectionAskFollowUpStartGate.invalidate()
        hotkeyManager.resetActiveState()

        switch phase {
        case .recording:
            appState.stopRecording()
            Task { await self.session.stopRecording() }
        case .preparing:
            // No ASR session is ready to finalize yet, so there is no usable
            // question to process. Tear down the pending start deterministically.
            appState.cancel()
            Task { await self.session.cancelRecording() }
        case .finishing, .processing, .recovering, .done, .error, .hidden:
            break
        }
    }

    private func cancelSelectionAskFollowUp() {
        let phase = appState.barPhase
        DebugFileLogger.log("selectionAsk follow-up cancel phase=\(phase)")
        selectionAskFollowUpStartGate.invalidate()
        appState.cancel()
        hotkeyManager.resetActiveState()
        Task { await self.session.cancelRecording() }
    }

    private func performStandardRecordingAction(
        _ action: RecordingControlAction
    ) {
        if isEditingManualInput {
            switch action {
            case .finish: manualInputController?.show()
            case .cancel: cancelManualInput()
            }
            return
        }
        let phase = appState.barPhase
        guard phase == .preparing || phase == .recording else { return }

        DebugFileLogger.log("floating indicator: \(action) recording phase=\(phase)")
        hotkeyManager.resetActiveState()

        switch action {
        case .finish:
            if phase == .preparing {
                recordingStartGate.invalidate()
                selectionAskFollowUpStartGate.invalidate()
                appState.stopRecording()
                Task { await session.cancelRecording() }
            } else {
                appState.stopRecording()
                Task {
                    await session.stopRecording()
                }
            }
        case .cancel:
            if phase == .preparing {
                recordingStartGate.invalidate()
                selectionAskFollowUpStartGate.invalidate()
                appState.stopRecording()
                Task { await session.cancelRecording() }
            } else {
                Task { await appState.cancelOutput(of: session) }
            }
        }
    }

    private var retryTimer: Timer?
    private var hotkeyRetryCount = 0

    private func handleAccessibilityRevoked() {
        retryTimer?.invalidate()
        retryTimer = nil
        hotkeyRetryCount = 0
        hotkeyManager.stop()

        DebugFileLogger.log("hotkey accessibility revoked; tap torn down")

        let showWizard: Bool = {
            #if HAS_CLOUD_SUBSCRIPTION
            return !appState.hasCompletedSetup || appState.appEdition == nil
            #else
            return !appState.hasCompletedSetup
            #endif
        }()
        if !showWizard {
            presentPermissionGuide()
        }

        retryTimer = Timer.scheduledTimer(
            timeInterval: 2.0,
            target: self,
            selector: #selector(handleHotkeyRetry(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    private func startHotkeyWithRetry() {
        retryTimer?.invalidate()
        retryTimer = nil

        let success = hotkeyManager.start()
        NSLog("[Type4Me] Hotkey setup: %@", success ? "OK" : "FAILED (need Accessibility permission)")

        if success {
            hotkeyRetryCount = 0
            return
        }

        // Surface the unified permission guide. Skip on first launch when
        // the setup wizard will walk the user through permissions inline —
        // otherwise we'd stack the guide on top of the wizard.
        let showWizard: Bool = {
            #if HAS_CLOUD_SUBSCRIPTION
            return !appState.hasCompletedSetup || appState.appEdition == nil
            #else
            return !appState.hasCompletedSetup
            #endif
        }()
        if !showWizard {
            presentPermissionGuide()
        }

        hotkeyRetryCount = 0
        retryTimer = Timer.scheduledTimer(
            timeInterval: 2.0,
            target: self,
            selector: #selector(handleHotkeyRetry(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    @objc
    private func handleHotkeyRetry(_ timer: Timer) {
        guard PermissionManager.hasAccessibilityPermission else {
            return
        }
        let ok = hotkeyManager.start()
        hotkeyRetryCount += 1
        NSLog("[Type4Me] Hotkey retry #%d: %@", hotkeyRetryCount, ok ? "OK" : "still failing")
        if ok {
            timer.invalidate()
            retryTimer = nil
            hotkeyRetryCount = 0
        } else if hotkeyRetryCount >= 5 {
            // Permission granted but event tap still fails (macOS caches denial at kernel level).
            // Suggest restart.
            timer.invalidate()
            retryTimer = nil
            hotkeyRetryCount = 0
            NSLog("[Type4Me] Accessibility granted but hotkey tap failed after retries. Suggesting restart.")
            showRestartAlert()
        }
    }

    private func showRestartAlert() {
        let alert = NSAlert()
        alert.messageText = L("辅助功能权限已开启，但快捷键未生效", "Accessibility is enabled, but the hotkey is not working")
        alert.informativeText = L(
            "macOS 有时需要重启应用才能激活全局快捷键。点击「重启」自动重启 Type4Me。",
            "macOS sometimes requires an app restart before global hotkeys take effect. Click Restart to relaunch Type4Me."
        )
        alert.addButton(withTitle: L("重启", "Restart"))
        alert.addButton(withTitle: L("稍后", "Later"))
        alert.alertStyle = .informational

        if alert.runModal() == .alertFirstButtonReturn {
            // Relaunch the app
            let url = Bundle.main.bundleURL
            let task = Process()
            task.launchPath = "/usr/bin/open"
            task.arguments = ["-n", url.path]
            try? task.run()
            NSApp.terminate(nil)
        }
    }

    @objc
    private func dockIconPreferenceChanged(_ notification: Notification) {
        // `UserDefaults.didChangeNotification` is delivered on whatever thread
        // performed the change. When another process (e.g. System Settings /
        // tccd while the user grants a permission) triggers a cross-process
        // preferences sync, this fires on a background thread. Touching NSApp
        // off the main thread is unsafe and crashes the app, so always hop to
        // main before reading/mutating the activation policy.
        if Thread.isMainThread {
            Self.applyDockIconPreference()
        } else {
            DispatchQueue.main.async { Self.applyDockIconPreference() }
        }
    }

    private static func applyDockIconPreference() {
        let showDock = UserDefaults.standard.object(forKey: "tf_showDockIcon") as? Bool ?? true
        let current = NSApp.activationPolicy()
        let desired: NSApplication.ActivationPolicy = showDock ? .regular : .accessory
        if current != desired {
            NSApp.setActivationPolicy(desired)
        }
    }

    // MARK: - Menu Bar Visibility Check (macOS 26+)

    /// On macOS 26 Tahoe, System Settings > Menu Bar > "Allow in Menu Bar" can hide
    /// third-party status items by rendering them offscreen. Detect this and alert the user.
    private func checkMenuBarVisibility() {
        // Only check on macOS 26+ where this feature exists
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else { return }

        // Delay to give SwiftUI MenuBarExtra time to create the status item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.performMenuBarCheck()
            }
        }
    }

    private func performMenuBarCheck() {
        // Find status bar windows belonging to our app.
        // SwiftUI's MenuBarExtra creates an NSStatusBarWindow with a button inside.
        let statusBarWindows = NSApp.windows.filter {
            $0.className.contains("NSStatusBar")
        }

        let isVisible: Bool
        if statusBarWindows.isEmpty {
            // No status bar window at all — icon wasn't created
            isVisible = false
        } else {
            // Check if any status bar window is in a reasonable screen position.
            // macOS 26 moves hidden items far offscreen (e.g. y < -10000).
            // Check against ALL screens to handle multi-monitor setups correctly.
            let allScreens = NSScreen.screens
            isVisible = statusBarWindows.contains { window in
                let frame = window.frame
                return allScreens.contains { screen in
                    let sf = screen.frame
                    return frame.origin.x >= sf.minX - 100
                        && frame.origin.x <= sf.maxX + 100
                        && frame.origin.y >= sf.minY - 100
                }
            }
        }

        guard !isVisible else { return }

        NSLog("[Type4Me] Menu bar icon appears hidden by system settings")

        let alert = NSAlert()
        alert.messageText = L(
            "菜单栏图标被隐藏",
            "Menu Bar Icon Hidden"
        )
        alert.informativeText = L(
            "macOS 的菜单栏设置可能隐藏了 Type4Me 图标。\n\n请前往 系统设置 > 菜单栏，在「允许在菜单栏中显示」列表中开启 Type4Me。",
            "macOS may have hidden the Type4Me icon.\n\nGo to System Settings > Menu Bar and enable Type4Me in the 'Allow in Menu Bar' list."
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("打开系统设置", "Open System Settings"))
        alert.addButton(withTitle: L("稍后处理", "Later"))

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        if response == .alertFirstButtonReturn {
            // Open Menu Bar settings (macOS 26+)
            if let url = URL(string: "x-apple.systempreferences:com.apple.MenuBar-Settings") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Stored by MenuBarContent so AppDelegate can open the setup wizard window.
    static var openSetupAction: (() -> Void)?

    /// Stored by MenuBarContent so AppDelegate can open the settings window.
    static var openSettingsAction: (() -> Void)?

    /// Stored by MenuBarContent so AppDelegate can open the unified
    /// permission guide window from anywhere (startup, hotkey failure path,
    /// etc.). If the action isn't wired yet (e.g. very early in launch
    /// before the first MenuBarExtra render), calls are retried on the next
    /// runloop.
    static var openPermissionGuideAction: (() -> Void)?

    /// Static convenience to open the setup wizard.
    static func presentSetupWizard() {
        if let action = openSetupAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Static convenience to open the settings window.
    static func presentSettings() {
        if let action = openSettingsAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
        } else {
            _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Static convenience to open the permission guide window.
    static func presentPermissionGuide() {
        if let action = openPermissionGuideAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Present the setup wizard window, activating the app and retrying
    /// until the SwiftUI scene registers its open action.
    func presentSetupWizard(remainingAttempts: Int = 25) {
        if let action = Self.openSetupAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard remainingAttempts > 0 else {
            NSLog("[Type4Me] Failed to present setup wizard: open action not registered after retries")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.presentSetupWizard(remainingAttempts: remainingAttempts - 1)
        }
    }

    /// Present the permission guide window, activating the app and retrying
    /// until the SwiftUI scene registers its open action.
    func presentPermissionGuide() {
        if let action = Self.openPermissionGuideAction {
            action()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.presentPermissionGuide()
        }
    }
    /// Present the settings window from anywhere (URL command, Dock reopen,
    /// etc.). Uses the standard SwiftUI settings-open selector so it works
    /// even before the MenuBarExtra scene has registered `openSettingsAction`,
    /// and retries on the next runloop until a window is visible.
    func presentSettings(remainingAttempts: Int = 25) {
        let hasVisibleAppWindow = NSApp.windows.contains {
            $0.isVisible
                && !$0.className.contains("NSStatusBar")
                && !($0 is NSPanel)
                && $0.styleMask.contains(.titled)
        }
        if hasVisibleAppWindow {
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        Self.openSettingsAction?()
        NSApp.activate(ignoringOtherApps: true)
        guard remainingAttempts > 1 else {
            NSLog("[Type4Me] Timed out while opening Settings")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.presentSettings(remainingAttempts: remainingAttempts - 1)
        }
    }

    func presentAskAnything(sessionID: UUID?) {
        navigationModel.selectedTab = .askAnything
        navigationModel.pendingAskAnythingSessionID = sessionID
        askAnythingCoordinator.presentInMainWindow()
        selectionAskController?.hide()
        presentSettings()
    }

    #if DEBUG
    private func presentSettingsWhenReady(remainingAttempts: Int) {
        let hasVisibleAppWindow = NSApp.windows.contains {
            $0.isVisible
                && !$0.className.contains("NSStatusBar")
                && !($0 is NSPanel)
                && $0.styleMask.contains(.titled)
        }
        if hasVisibleAppWindow {
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        if let action = Self.openSettingsAction {
            action()
        }
        guard remainingAttempts > 1 else {
            NSLog("[Type4Me] Timed out while opening Settings for UI preview")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.presentSettingsWhenReady(remainingAttempts: remainingAttempts - 1)
        }
    }
    #endif

    /// Checks at launch, then keeps re-checking for as long as the app runs. A
    /// menu bar app can go weeks without a relaunch, and a launch-only check would
    /// leave a single snapshot from the day it started.
    private func startDataBackupScheduler() {
        backupSchedulerTask?.cancel()
        // Off the main actor: copying the databases should never block the UI.
        backupSchedulerTask = Task.detached(priority: .utility) {
            await DataBackupScheduler.run()
        }
    }

    private func startSync() {
        SyncController.shared.start(.init(
            appState: appState,
            askAnythingStore: askAnythingStore,
            isBusy: { [weak self] in
                self?.isTakingInput ?? true
            }
        ))
    }

    /// A dictation is being recorded, processed or edited.
    private var isTakingInput: Bool {
        ![.hidden, .done, .error].contains(appState.barPhase) || isEditingManualInput
    }

    func applicationWillTerminate(_ notification: Notification) {
        appUpdater.appWillTerminate()
        SyncController.shared.stop()
        HistoryStore.shared.saveBeforeQuitting()
        hotkeyManager.stop()
        inputDeviceChangeObservers.forEach(NotificationCenter.default.removeObserver)
        inputDeviceChangeObservers.removeAll()

        recognitionEventContinuation?.finish()
        recognitionEventTask?.cancel()
        backupSchedulerTask?.cancel()
        SystemVolumeManager.restore()
        // Synchronous kill: don't rely on async Task, app exits immediately after this returns
        SenseVoiceServerManager.killAllServerProcesses()
    }

    // MARK: - URL Scheme Handling

    func application(_ application: NSApplication, open urls: [URL]) {
        let acceptedSchemes = Self.registeredURLSchemes()
        for url in urls {
            guard let scheme = url.scheme?.lowercased(), acceptedSchemes.contains(scheme) else {
                NSLog("[Type4Me] Ignored URL with unregistered scheme")
                continue
            }
            switch url.host?.lowercased() {
            case "start", "stop", "toggle":
                handleRecordingURL(url, acceptedSchemes: acceptedSchemes)
            case "vocabulary":
                handleVocabularyURL(url, acceptedSchemes: acceptedSchemes)
            case "reload-vocabulary":
                NSLog("[Type4Me] URL command: reload-vocabulary")
                SnippetStorage.invalidateCache()
                HotwordStorage.invalidateCache()
                NotificationCenter.default.post(name: SnippetStorage.didChangeNotification, object: nil)
                NotificationCenter.default.post(name: HotwordStorage.didChangeNotification, object: nil)
                SenseVoiceServerManager.syncHotwordsAndRestart()
            case "asr-sweep":
                // Evaluation tools send the archived audio to Volcano with the
                // user's own keys, so a link only runs them once the user has
                // opted into keeping raw recordings.
                guard ASRSampleArchive.isEnabled else {
                    DebugFileLogger.log("asr-sweep rejected: raw recording archive is off")
                    continue
                }
                guard let sampleID = VolcReplaySweep.sampleID(from: url) else {
                    DebugFileLogger.log("asr-sweep rejected: expected ?sample=<id prefix>")
                    continue
                }
                Task.detached {
                    do {
                        _ = try await VolcReplaySweep.run(sampleIDPrefix: sampleID)
                    } catch {
                        DebugFileLogger.log("asr-sweep failed: \(error)")
                    }
                }
            case "asr-bench":
                guard ASRSampleArchive.isEnabled else {
                    DebugFileLogger.log("asr-bench rejected: raw recording archive is off")
                    continue
                }
                Task.detached {
                    do {
                        _ = try await VolcBench.run()
                    } catch {
                        DebugFileLogger.log("asr-bench failed: \(error)")
                    }
                }
            case "auth":
                NSLog("[Type4Me] URL command: auth (no-op, code-based auth now)")
            case "settings", "preferences":
                NSLog("[Type4Me] URL command: settings")
                presentSettings()
            default:
                NSLog("[Type4Me] Unknown URL command: \(url)")
            }
        }
    }

    private static func registeredURLSchemes(bundle: Bundle = .main) -> Set<String> {
        guard let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else {
            return ["type4me"]
        }
        let schemes = types
            .compactMap { $0["CFBundleURLSchemes"] as? [String] }
            .flatMap { $0 }
            .map { $0.lowercased() }
        return schemes.isEmpty ? ["type4me"] : Set(schemes)
    }

    private func handleRecordingURL(_ url: URL, acceptedSchemes: Set<String>) {
        switch RecordingURLCommandParser.parse(url, allowedSchemes: acceptedSchemes) {
        case .failure(let error):
            NSLog("[Type4Me] Recording URL rejected: \(String(describing: error))")
            DebugFileLogger.log("url recording command rejected: \(error)")
        case .success(let command):
            // This is a headless automation command; if it cold-launched the app,
            // do not force the first-run setup wizard over the recording.
            suppressSetupWizardForHeadlessLaunch = true
            handleRecordingURLCommand(command)
        }
    }

    func handleRecordingURLCommand(_ command: RecordingURLCommand) {
        let phase = appState.barPhase
        let decision = RecordingURLDecision.decide(for: command, phase: phase)
        NSLog("[Type4Me] URL command: %@ -> decision: %@", command.rawValue, String(describing: decision))
        switch decision {
        case .start:
            // Only a real start yields focus. no-op commands must not touch window
            // state, per the product spec ("safe no-op, do not steal focus").
            yieldFocusToPreviousApp()
            requestURLRecordingStart()
        case .finish:
            requestURLRecordingStop()
        case .ignore:
            DebugFileLogger.log("url \(command.rawValue) ignored phase=\(phase)")
        }
    }

    /// Hide Type4Me if a URL command activated it, so the previously focused app
    /// regains focus before recording (and later injection) begins. The deferred
    /// re-check covers activation that lands just after this handler runs.
    private func yieldFocusToPreviousApp() {
        if NSApp.isActive {
            NSApp.hide(nil)
        }
        DispatchQueue.main.async {
            if NSApp.isActive {
                NSApp.hide(nil)
            }
        }
    }

    private func requestURLRecordingStart() {
        requestRecordingStart(
            mode: appState.currentMode,
            source: .urlScheme
        )
    }

    private func requestURLRecordingStop() {
        performStandardRecordingAction(.finish)
    }

    private func handleVocabularyURL(_ url: URL, acceptedSchemes: Set<String>) {
        switch VocabularyURLCommandParser.parse(url, allowedSchemes: acceptedSchemes) {
        case .failure(let error):
            NSLog("[Type4Me] Vocabulary URL rejected: \(String(describing: error))")
        case .success(let command):
            guard command.silent else {
                VocabularyNavigationCenter.shared.submit(command.navigationRequest)
                presentSettings()
                return
            }

            let result: VocabularyCommandResult
            switch command.section {
            case .hotwords:
                guard let word = command.word else { return }
                result = VocabularyCommandService.live.addHotword(word)
            case .snippets:
                guard let trigger = command.trigger, let replacement = command.replacement else { return }
                result = VocabularyCommandService.live.addSnippet(
                    trigger: trigger,
                    replacement: replacement
                )
            }
            NSLog("[Type4Me] Silent vocabulary URL result: \(String(describing: result))")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Self.openSettingsAction?()
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    /// Only reset hotkey state when no new recording is in progress.
    /// Prevents a stale finalized/completed event from corrupting the toggle
    /// state of a recording that started after the event was emitted.
    private func safeResetHotkeyState() {
        let phase = appState.barPhase
        if phase == .recording || phase == .preparing || isPreparingRevise {
            DebugFileLogger.log("safeResetHotkeyState: skipped (barPhase=\(phase))")
            return
        }
        hotkeyManager.resetActiveState()
    }

    private func userFacingMessage(for error: Error) -> String {
        if let captureError = error as? AudioCaptureError,
           let description = captureError.errorDescription {
            return description
        }

        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription,
           !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return description
        }

        let nsError = error as NSError
        if let description = nsError.userInfo[NSLocalizedDescriptionKey] as? String,
           !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return description
        }

        return L("录音启动失败", "Failed to start recording")
    }
}

// MARK: - Menu Bar Content

struct MenuBarContent: View {
    var body: some View {
        MenuBarControlCenterView()
    }
}
