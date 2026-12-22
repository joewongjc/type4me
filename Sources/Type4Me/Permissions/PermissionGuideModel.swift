import AppKit
import AVFoundation
import Speech
import Observation

/// Coordinates the state + side-effects of the unified permission guide
/// window. Owned by `AppDelegate` so the window can be closed and re-opened
/// without losing state (SwiftUI Window scenes re-instantiate views on each
/// open). The guide window and the setup wizard both bind to this model.
@MainActor
@Observable
final class PermissionGuideModel {

    // MARK: - Observable State

    /// Microphone authorization — the standard system prompt handles first-
    /// time grant; a denied state sends the user to Settings.
    var micGranted: Bool = false

    /// Whether the app has Accessibility (`AXIsProcessTrusted`).
    var accessibilityGranted: Bool = false

    /// System Settings still lists the app as allowed, but for an older
    /// signature, so macOS refuses it until the entry is removed.
    var hasStaleAccessibilityGrant: Bool = false

    /// Speech recognition authorization (optional, used when Apple Speech ASR is selected).
    var speechGranted: Bool = false

    /// True if the currently selected ASR provider is Apple Speech.
    var isAppleASRSelected: Bool = false

    /// True when Accessibility is granted by TCC, but the kernel-level event tap
    /// fails and requires an application relaunch to activate global hotkeys.
    var needsRestart: Bool = false

    /// True while the drag overlay is visible.
    var isDragOverlayShown: Bool = false

    /// Computed requirement: both Microphone and Accessibility must be granted.
    var requiredPermissionsGranted: Bool {
        micGranted && accessibilityGranted
    }

    // MARK: - Injected Probes & Callbacks

    /// Real event-tap probe provided by AppDelegate/HotkeyManager.
    var hotkeyProbe: (() -> Bool)?

    /// Origin-aware host raise callback (distinguishes embedded wizard vs standalone guide window).
    var onFlowCompleteOrRaise: (() -> Void)?

    // MARK: - Dependencies

    private let dragOverlay = PermissionDragOverlayController()
    private let grantGuide = AccessibilityGrantGuideController()
    private let grantRecord: AccessibilityGrantRecord
    private let hasAccess: () -> Bool
    /// Replaced in tests, which must not take the focus.
    @ObservationIgnored var activateApp: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
    private var appActiveObserver: NSObjectProtocol?

    // MARK: - Lifecycle

    init(
        grantRecord: AccessibilityGrantRecord = AccessibilityGrantRecord(),
        hasAccess: @escaping () -> Bool = { PermissionManager.hasAccessibilityPermission }
    ) {
        self.grantRecord = grantRecord
        self.hasAccess = hasAccess
        refresh()
        observeAppActivation()
    }

    // MARK: - Public API

    func refresh() {
        micGranted = PermissionManager.hasMicrophonePermission
        accessibilityGranted = hasAccess()
        speechGranted = PermissionManager.hasSpeechRecognitionPermission
        isAppleASRSelected = (KeychainService.selectedASRProvider == .apple)

        hasStaleAccessibilityGrant = !accessibilityGranted && grantRecord.isStale

        if accessibilityGranted {
            grantRecord.noteGranted()
            if isDragOverlayShown {
                // Whichever notices first, this or the guide's own check, the
                // flow has to end the same way.
                dismissDragOverlay()
                accessibilityFlowDidSucceed()
                return
            }
            if let probe = hotkeyProbe {
                let tapOk = probe()
                needsRestart = !tapOk
            } else {
                needsRestart = false
            }
        } else {
            needsRestart = false
        }
    }

    /// Request microphone access via the standard system prompt. If the user
    /// previously denied, macOS won't re-prompt — open Settings instead.
    func requestMicrophone() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            micGranted = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    self?.micGranted = granted
                }
            }
        case .denied, .restricted:
            if let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
            ) {
                NSWorkspace.shared.open(url)
            }
        @unknown default:
            break
        }
    }

    /// Request Speech Recognition access (for Apple Speech ASR).
    func requestSpeechRecognition() {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            speechGranted = true
        case .notDetermined:
            Task { @MainActor in
                let granted = await PermissionManager.requestSpeechRecognitionPermission()
                self.speechGranted = granted
            }
        case .denied, .restricted:
            if let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
            ) {
                NSWorkspace.shared.open(url)
            }
        @unknown default:
            break
        }
    }

    /// Open the Accessibility page of System Settings and guide the user
    /// through it: a checklist beside the window on macOS 27.3 and later, the
    /// drag overlay below it on earlier versions.
    ///
    /// Once access arrives the guide closes, `refresh()` starts the hotkey
    /// listener and the host window returns to the front.
    func beginAccessibilityFlow(hostRaiseCallback: (() -> Void)? = nil) {
        if let hostRaiseCallback {
            self.onFlowCompleteOrRaise = hostRaiseCallback
        }
        // The button may be older than the grant.
        refresh()
        guard !accessibilityGranted else { return }
        dismissDragOverlay()
        PermissionManager.openAccessibilitySettings()
        isDragOverlayShown = true

        let pane = AccessibilitySettingsPane.current
        switch pane.layout {
        case .protectionOverride:
            grantGuide.show(
                hasStaleEntry: hasStaleAccessibilityGrant,
                removeOldEntry: { [weak self] in await self?.removeStaleAccessibilityGrant() ?? false },
                onGranted: { [weak self] in self?.accessibilityFlowDidSucceed() },
                onDismissed: { [weak self] in self?.isDragOverlayShown = false },
                onOldEntryRemoved: { [weak self] in self?.oldEntryWasRemoved() }
            )
        case .switchList:
            dragOverlay.show(
                appName: InstalledAppIdentity.current().name,
                permissionName: pane.title,
                onGranted: { [weak self] in self?.accessibilityFlowDidSucceed() },
                onDismissed: { [weak self] in self?.isDragOverlayShown = false }
            )
        }
    }

    /// Clear the entry that no longer works, so the user only has to add the app.
    private func removeStaleAccessibilityGrant() async -> Bool {
        guard await AccessibilityGrantReset.removeOwnEntry() else { return false }
        grantRecord.clear()
        refresh()
        return true
    }

    private func accessibilityFlowDidSucceed() {
        isDragOverlayShown = false
        refresh()
        activateApp()
        if let raise = onFlowCompleteOrRaise {
            raise()
        } else {
            AppDelegate.openPermissionGuideAction?()
        }
    }

    func oldEntryWasRemoved() {
        grantRecord.forget()
        refresh()
    }

    func dismissDragOverlay() {
        dragOverlay.dismiss()
        grantGuide.dismiss()
        isDragOverlayShown = false
    }

    func relaunchApp(persistSetup: (() -> Void)? = nil) {
        dismissDragOverlay()
        persistSetup?()
        let url = Bundle.main.bundleURL
        let task = Process()
        task.launchPath = "/usr/bin/open"
        task.arguments = ["-n", url.path]
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: - Helpers

    private func observeAppActivation() {
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }
}
