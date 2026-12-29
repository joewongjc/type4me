import Cocoa
import Foundation

final class TextInjectionEngine: @unchecked Sendable {

    /// Per-process randomized marker tagged onto synthetic events (e.g. Cmd+V)
    /// so HotkeyManager recognizes them as internal and avoids re-triggering hotkeys.
    private static let syntheticInputEventMarker = Int64.random(in: 1...Int64.max)

    static func markAsSyntheticInput(_ event: CGEvent) {
        event.setIntegerValueField(
            .eventSourceUserData,
            value: syntheticInputEventMarker
        )
    }

    static func isSyntheticInput(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == syntheticInputEventMarker
    }

    typealias KeySender = @Sendable (_ down: CGEvent, _ up: CGEvent) -> Bool

    static let sendToSystem: KeySender = { down, up in
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// Simulates a key press. Every key that this process posts itself goes through
    /// here. Voice commands that close, minimize or scroll a window are not among
    /// them: they ask System Events to press the keys.
    @discardableResult
    static func pressKey(
        _ keyCode: CGKeyCode, flags: CGEventFlags = [], send: KeySender = sendToSystem
    ) -> Bool {
        guard let key = keyPair(keyCode, flags: flags) else { return false }
        return send(key.down, key.up)
    }

    /// The two events of a simulated key press.
    ///
    /// The system takes the flags of the last key event as the modifiers that are
    /// held down. No event releases Command after a simulated Cmd+V, so the key-up
    /// must not carry it: Command would count as held, and later clicks and keys
    /// of other programs would become Command-clicks and shortcuts. For the same
    /// reason a key without modifiers says so instead of inheriting what is held.
    private static func keyPair(_ keyCode: CGKeyCode, flags: CGEventFlags) -> (down: CGEvent, up: CGEvent)? {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false)
        else { return nil }
        down.flags = flags
        up.flags = []
        markAsSyntheticInput(down)
        markAsSyntheticInput(up)
        return (down, up)
    }

    enum ClipboardRetention: Sendable, Equatable {
        /// Keep the dictated result in the system clipboard after the paste attempt.
        case retainResult
        /// Restore the clipboard captured before the paste attempt, including
        /// when injection falls safe to a plain copy.
        case restoreOriginal
    }
    typealias ClipboardSnapshot = Type4Me.ClipboardSnapshot

    enum DeliveryTarget: Equatable {
        case app(NSRunningApplication)
        case fallbackToClipboard
    }

    static func resolveDeliveryTarget(
        frontmost: NSRunningApplication?,
        selfBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> DeliveryTarget {
        guard let frontmost,
              frontmost.bundleIdentifier != selfBundleIdentifier,
              !frontmost.isTerminated
        else {
            return .fallbackToClipboard
        }
        return .app(frontmost)
    }

    /// The editable text view inside Type4Me's own key window that should receive
    /// dictated text, or `nil` when Type4Me is not active or nothing editable has
    /// keyboard focus. Covers SwiftUI `TextEditor` and the field editor of a
    /// `TextField` that is currently being edited.
    @MainActor
    static func ownEditableTextView(
        isAppActive: Bool,
        firstResponder: NSResponder?
    ) -> NSTextView? {
        guard isAppActive,
              let textView = firstResponder as? NSTextView,
              textView.isEditable
        else { return nil }
        return textView
    }

    /// Inserts `text` at the selection of Type4Me's own focused text view.
    /// Returns `false` without side effects when no such view exists.
    static func insertIntoOwnFocusedTextView(_ text: String) -> Bool {
        let insert: @MainActor () -> Bool = {
            guard let textView = ownEditableTextView(
                isAppActive: NSApp.isActive,
                firstResponder: NSApp.keyWindow?.firstResponder
            ) else { return false }
            textView.insertText(text, replacementRange: textView.selectedRange())
            return true
        }
        if Thread.isMainThread {
            return MainActor.assumeIsolated(insert)
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(insert) }
    }


    struct FocusedElementSnapshot {
        var element: AXUIElement? = nil
        var processIdentifier: pid_t? = nil
        var bundleIdentifier: String? = nil
        var role: String? = nil
        var subrole: String? = nil
        var value: String? = nil
        var placeholder: String? = nil
        var accessibilityDescription: String? = nil
        var selectedRange: NSRange? = nil
        var isEditable: Bool = false
        var hasFocusedElement: Bool = false
    }

    private struct PendingClipboardRestore {
        let snapshot: ClipboardSnapshot
        let changeCount: Int
    }

    /// Whether this engine should retain the dictated result or restore the
    /// clipboard that existed before injection.
    var clipboardRetention: ClipboardRetention = .restoreOriginal
    private var pendingClipboardRestore: PendingClipboardRestore?
    private var lastCancelledCopy: (recording: UInt64, changeCount: Int)?
    private let pasteboard: NSPasteboard
    private let frontmostApplication: () -> NSRunningApplication?
    private let insertIntoOwnView: (String) -> Bool
    private let returnFocusCheck: (pid_t) -> (() -> Bool)?
    private let postKeyPair: KeySender

    init(
        pasteboard: NSPasteboard = .general,
        frontmostApplication: @escaping () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication },
        insertIntoOwnView: @escaping (String) -> Bool = TextInjectionEngine.insertIntoOwnFocusedTextView,
        returnFocusCheck: @escaping (pid_t) -> (() -> Bool)? = LastResultPasteTarget.returnFocusCheck,
        postKeyPair: @escaping KeySender = TextInjectionEngine.sendToSystem
    ) {
        self.pasteboard = pasteboard
        self.frontmostApplication = frontmostApplication
        self.insertIntoOwnView = insertIntoOwnView
        self.returnFocusCheck = returnFocusCheck
        self.postKeyPair = postKeyPair
    }

    /// Inject text into the currently focused input field.
    /// Returns the outcome as soon as the paste is dispatched.
    /// Call ``finishClipboardRestore()`` afterward to restore the original clipboard.
    func inject(_ text: String, pressReturn: Bool = false) -> InjectionOutcome {
        guard !text.isEmpty else { return .inserted }
        return injectViaClipboard(text, pressReturn: pressReturn, trackingMetadata: nil).outcome
    }

    /// Inject text while capturing enough Accessibility context to observe a
    /// later correction in the exact field Type4Me wrote into.
    func injectTracked(
        _ text: String,
        sourceText: String,
        sourceRecordID: String,
        modeID: UUID,
        pressReturn: Bool = false,
        shouldCaptureApp: @Sendable (String?) -> Bool
    ) -> TrackedInjectionResult {
        guard !text.isEmpty else {
            return TrackedInjectionResult(outcome: .inserted, observationContext: nil)
        }
        return injectViaClipboard(
            text,
            pressReturn: pressReturn,
            trackingMetadata: (
                sourceText: sourceText,
                sourceRecordID: sourceRecordID,
                modeID: modeID
            ),
            authorizeCapture: shouldCaptureApp
        )
    }

    /// Restore the clipboard that was saved before injection.
    /// Safe to call even if there's nothing to restore.
    func finishClipboardRestore() {
        guard let pending = pendingClipboardRestore else { return }
        pendingClipboardRestore = nil
        // Electron apps (VS Code, Slack, Notion, Feishu) may need 200-500ms
        // to read the clipboard after Cmd+V.
        usleep(300_000)
        pending.snapshot.restore(to: pasteboard, expectedChangeCount: pending.changeCount)
    }

    var clipboardChangeCount: Int { pasteboard.changeCount }

    /// Copies text of a cancelled recording, unless something was copied after
    /// `changeCount`, taken when it was cancelled. Text that this method has copied
    /// since only counts if it belongs to a later recording.
    @discardableResult
    func copyCancelled(_ text: String, recording: UInt64, ifUnchangedSince changeCount: Int) -> Bool {
        let current = pasteboard.changeCount
        let replacesOwn = lastCancelledCopy.map { $0.changeCount == current && $0.recording <= recording } ?? false
        guard current == changeCount || replacesOwn else { return false }
        copyToClipboard(text)
        lastCancelledCopy = (recording, pasteboard.changeCount)
        return true
    }

    /// Copy text to the system clipboard (used at session end). Without any text the
    /// clipboard keeps what it has.
    func copyToClipboard(_ text: String, transient: Bool = false) {
        guard !text.isEmpty else { return }
        let pb = pasteboard
        pb.clearContents()
        pb.setString(text, forType: .string)
        if transient {
            pb.setData(Data(), forType: PasteboardHistoryPolicy.transientType)
        }
    }

    private func injectViaClipboard(
        _ text: String,
        pressReturn: Bool,
        trackingMetadata: (sourceText: String, sourceRecordID: String, modeID: UUID)?,
        authorizeCapture: (String?) -> Bool = { _ in false }
    ) -> TrackedInjectionResult {
        let shouldRestoreClipboard = Self.shouldRestoreClipboard(retention: clipboardRetention)
        let savedClipboard = shouldRestoreClipboard ? ClipboardSnapshot.capture(from: pasteboard) : nil

        let deliveryTarget = Self.resolveDeliveryTarget(
            frontmost: frontmostApplication()
        )
        guard case .app(let app) = deliveryTarget else {
            // Type4Me itself is frontmost (e.g. Settings → About → Report an Issue).
            // Insert in-process into our own focused text view instead of posting
            // Cmd+V, so we never paste into another app and never touch the clipboard.
            if insertIntoOwnView(text) {
                if !shouldRestoreClipboard {
                    copyToClipboard(text, transient: false)
                }
                pendingClipboardRestore = nil
                DebugFileLogger.log("injection: inserted into Type4Me's own focused text view")
                return TrackedInjectionResult(outcome: .inserted, observationContext: nil)
            }
            // Delivery fallback: no valid external target application. Always preserve the
            // dictated text in the system clipboard so the user's speech is never lost.
            copyToClipboard(text, transient: false)
            pendingClipboardRestore = nil
            DebugFileLogger.log("injection fallback: no valid external target app; copied to clipboard")
            return TrackedInjectionResult(outcome: .copiedToClipboard, observationContext: nil)
        }

        let stillFocused = pressReturn ? returnFocusCheck(app.processIdentifier) : nil
        let before = trackingMetadata != nil
            ? captureFocusedElementSnapshot(isPrePaste: true, authorize: authorizeCapture)
            : nil

        copyToClipboard(text, transient: shouldRestoreClipboard)
        let postWriteChangeCount = pasteboard.changeCount
        usleep(50_000)

        guard simulateKey(9, flags: .maskCommand) else { // Cmd+V
            // Delivery fallback: paste event creation failed. Always preserve text in the clipboard.
            copyToClipboard(text, transient: false)
            pendingClipboardRestore = nil
            DebugFileLogger.log("injection fallback: paste event creation failed; copied to clipboard")
            return TrackedInjectionResult(outcome: .copiedToClipboard, observationContext: nil)
        }
        usleep(100_000)

        let after = trackingMetadata != nil
            ? captureFocusedElementSnapshot(isPrePaste: false, authorize: authorizeCapture)
            : nil
        if stillFocused?() == true {
            _ = simulateKey(36, flags: []) // Return
        }
        let outcome: InjectionOutcome = .inserted

        if let savedClipboard {
            pendingClipboardRestore = PendingClipboardRestore(
                snapshot: savedClipboard, changeCount: postWriteChangeCount
            )
        } else {
            pendingClipboardRestore = nil
        }

        let context = trackingMetadata.flatMap { metadata in
            makeObservationContext(
                before: before,
                after: after,
                pastedText: text,
                sourceText: metadata.sourceText,
                sourceRecordID: metadata.sourceRecordID,
                modeID: metadata.modeID,
                outcome: outcome
            )
        }
        return TrackedInjectionResult(outcome: outcome, observationContext: context)
    }

    static func shouldRestoreClipboard(retention: ClipboardRetention) -> Bool {
        retention == .restoreOriginal
    }


    private func simulateKey(_ keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        Self.pressKey(keyCode, flags: flags, send: postKeyPair)
    }

    private func enableEnhancedAX(for app: NSRunningApplication) {
        guard AXIsProcessTrusted(), !app.isTerminated else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        _ = AXUIElementSetAttributeValue(
            appElement,
            "AXEnhancedUserInterface" as CFString,
            true as CFTypeRef
        )
    }

    private func captureFocusedElementSnapshot(
        isPrePaste: Bool,
        authorize: (String?) -> Bool
    ) -> FocusedElementSnapshot? {
        let frontmostApp = frontmostApplication()
        let frontmostBundleID = frontmostApp?.bundleIdentifier
        return Self.authorizedSnapshot(
            bundleIdentifier: frontmostBundleID,
            authorize: authorize
        ) {
            focusedElementSnapshot(
                frontmostApp: frontmostApp,
                frontmostBundleID: frontmostBundleID,
                isPrePaste: isPrePaste,
                authorize: authorize
            )
        }
    }

    private func focusedElementSnapshot(
        frontmostApp: NSRunningApplication?,
        frontmostBundleID: String?,
        isPrePaste: Bool,
        authorize: (String?) -> Bool
    ) -> FocusedElementSnapshot? {
        guard AXIsProcessTrusted() else {
            return FocusedElementSnapshot(
                element: nil,
                processIdentifier: frontmostApp?.processIdentifier,
                bundleIdentifier: frontmostBundleID,
                role: nil,
                subrole: nil,
                value: nil,
                placeholder: nil,
                accessibilityDescription: nil,
                selectedRange: nil,
                isEditable: false,
                hasFocusedElement: false
            )
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, isPrePaste ? 0.05 : 0.25)
        var focusedValue: CFTypeRef?
        var status = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        )

        // Pre-paste snapshot is on the critical path: keep it strictly bounded and fast.
        // If system-wide query fails initially, allow a fast enhanced-AX retry without sleeping,
        // but never perform 30ms sleep or window tree traversal before Cmd+V is dispatched.
        if isPrePaste {
            if status == .success, let focusedValue {
                let element = unsafeDowncast(focusedValue, to: AXUIElement.self)
                return snapshotFromElement(element, authorize: authorize, timeout: 0.05)
            }
            if let frontmostApp {
                enableEnhancedAX(for: frontmostApp)
                status = AXUIElementCopyAttributeValue(
                    systemWide,
                    kAXFocusedUIElementAttribute as CFString,
                    &focusedValue
                )
                if status == .success, let focusedValue {
                    let element = unsafeDowncast(focusedValue, to: AXUIElement.self)
                    return snapshotFromElement(element, authorize: authorize, timeout: 0.05)
                }
            }
            return nil
        }

        // Post-paste snapshot is off the critical path: allow enhanced AX retry and tree traversal.
        if status != .success || focusedValue == nil, let frontmostApp {
            enableEnhancedAX(for: frontmostApp)
            usleep(30_000) // 30ms for Chromium to build AX tree
            status = AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedUIElementAttribute as CFString,
                &focusedValue
            )
        }

        // System-wide query still failed — try traversing the app's window tree
        // to find an editable element. Common for WeChat, Feishu, etc.
        if status != .success || focusedValue == nil, let frontmostApp {
            if let found = findEditableElementInApp(frontmostApp) {
                return snapshotFromElement(found, authorize: authorize, timeout: 0.25)
            }
            return FocusedElementSnapshot(
                element: nil,
                processIdentifier: frontmostApp.processIdentifier,
                bundleIdentifier: frontmostBundleID,
                role: nil,
                subrole: nil,
                value: nil,
                placeholder: nil,
                accessibilityDescription: nil,
                selectedRange: nil,
                isEditable: false,
                hasFocusedElement: false
            )
        }

        let element = unsafeDowncast(focusedValue!, to: AXUIElement.self)
        return snapshotFromElement(element, authorize: authorize, timeout: 0.25)
    }

    private func snapshotFromElement(
        _ element: AXUIElement,
        authorize: (String?) -> Bool,
        timeout: Float = 0.05
    ) -> FocusedElementSnapshot? {
        AXUIElementSetMessagingTimeout(element, timeout)

        var processIdentifier: pid_t = 0
        let pidStatus = AXUIElementGetPid(element, &processIdentifier)
        let actualBundleID = Self.resolveElementBundleIdentifier(
            pidStatus: pidStatus,
            pid: processIdentifier
        )
        return Self.authorizedSnapshot(
            bundleIdentifier: actualBundleID,
            authorize: authorize
        ) {
            let role = copyStringAttribute(kAXRoleAttribute as CFString, from: element)
            let subrole = copyStringAttribute(kAXSubroleAttribute as CFString, from: element)
            let value = Self.trackedValue(role: role, subrole: subrole) {
                copyStringAttribute(kAXValueAttribute as CFString, from: element)
            }
            let placeholder = copyStringAttribute(kAXPlaceholderValueAttribute as CFString, from: element)
            let accessibilityDescription = copyStringAttribute(kAXDescriptionAttribute as CFString, from: element)
            let selectedRange = copyRangeAttribute(kAXSelectedTextRangeAttribute as CFString, from: element)
            let isEditable =
                isAttributeSettable(kAXSelectedTextRangeAttribute as CFString, on: element)
                || isAttributeSettable(kAXValueAttribute as CFString, on: element)
                || [
                kAXTextFieldRole as String,
                kAXTextAreaRole as String,
                kAXComboBoxRole as String,
                "AXSearchField",
            ].contains(role)

            return FocusedElementSnapshot(
                element: element,
                processIdentifier: pidStatus == .success ? processIdentifier : nil,
                bundleIdentifier: actualBundleID,
                role: role,
                subrole: subrole,
                value: value,
                placeholder: placeholder,
                accessibilityDescription: accessibilityDescription,
                selectedRange: selectedRange,
                isEditable: isEditable,
                hasFocusedElement: true
            )
        }
    }

    /// Traverse the app's focused window tree to find the first editable element.
    /// Used as fallback when system-wide kAXFocusedUIElementAttribute fails.
    private func findEditableElementInApp(_ app: NSRunningApplication) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.05)

        var windowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &windowValue
        ) == .success, let windowValue else { return nil }

        let window = unsafeDowncast(windowValue, to: AXUIElement.self)
        return findEditableChild(in: window, maxDepth: 8)
    }

    private func findEditableChild(in element: AXUIElement, depth: Int = 0, maxDepth: Int) -> AXUIElement? {
        if depth > maxDepth { return nil }

        let role = copyStringAttribute(kAXRoleAttribute as CFString, from: element)
        let editableRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String,
            "AXSearchField",
        ]
        if editableRoles.contains(role ?? "") {
            return element
        }
        if isAttributeSettable(kAXSelectedTextRangeAttribute as CFString, on: element)
            || isAttributeSettable(kAXValueAttribute as CFString, on: element) {
            return element
        }

        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXChildrenAttribute as CFString, &childrenValue
        ) == .success, let children = childrenValue as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if let found = findEditableChild(in: child, depth: depth + 1, maxDepth: maxDepth) {
                return found
            }
        }
        return nil
    }

    private func isAttributeSettable(_ attribute: CFString, on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, attribute, &settable)
        return status == .success && settable.boolValue
    }

    private func copyStringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyRangeAttribute(_ attribute: CFString, from element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    private func makeObservationContext(
        before: FocusedElementSnapshot?,
        after: FocusedElementSnapshot?,
        pastedText: String,
        sourceText: String,
        sourceRecordID: String,
        modeID: UUID,
        outcome: InjectionOutcome
    ) -> CorrectionObservationContext? {
        guard outcome == .inserted,
              let before,
              let after,
              before.hasFocusedElement,
              after.hasFocusedElement,
              before.isEditable,
              after.isEditable,
              let beforeElement = before.element,
              let afterElement = after.element,
              CFEqual(beforeElement, afterElement),
              let processIdentifier = after.processIdentifier,
              let bundleIdentifier = after.bundleIdentifier,
              let beforeValue = before.value,
              let afterValue = after.value,
              !Self.isSecureTextRole(role: after.role, subrole: after.subrole),
              let insertedRange = inferInsertedRange(
                  beforeValue: beforeValue,
                  afterValue: afterValue,
                  selectedRange: before.selectedRange,
                  pastedText: pastedText
              )
        else { return nil }

        return CorrectionObservationContext(
            element: afterElement,
            processIdentifier: processIdentifier,
            bundleIdentifier: bundleIdentifier,
            baselineValue: afterValue,
            injectedRange: insertedRange,
            beforeSelectedRange: before.selectedRange,
            afterSelectedRange: after.selectedRange,
            placeholderCandidates: [
                before.placeholder,
                after.placeholder,
                before.accessibilityDescription,
                after.accessibilityDescription,
            ].compactMap { $0 },
            sourceText: sourceText,
            injectedText: pastedText,
            sourceRecordID: sourceRecordID,
            modeID: modeID
        )
    }

    /// Resolve the bundle identifier of the application owning the AX element.
    /// Fails closed (returns `nil`) if the PID cannot be retrieved or the owning
    /// application bundle identifier cannot be resolved, avoiding fail-open
    /// access to an element from an unknown or excluded process.
    static func resolveElementBundleIdentifier(
        pidStatus: AXError,
        pid: pid_t,
        appLookup: (pid_t) -> String? = { pid in
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    ) -> String? {
        guard pidStatus == .success else { return nil }
        return appLookup(pid)
    }

    /// Gate every focused-element read on the app that actually holds focus
    /// right now. Fails closed (returns `nil` without invoking `read`) when
    /// the app identity is unknown or empty, or when no tracking consumer is
    /// allowed to observe that app's text.
    static func authorizedSnapshot(
        bundleIdentifier: String?,
        authorize: (String?) -> Bool,
        read: () -> FocusedElementSnapshot?
    ) -> FocusedElementSnapshot? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty, authorize(bundleIdentifier) else { return nil }
        return read()
    }

    static func trackedValue(
        role: String?,
        subrole: String?,
        read: () -> String?
    ) -> String? {
        guard !isSecureTextRole(role: role, subrole: subrole) else { return nil }
        return read()
    }

    static func isSecureTextRole(role: String?, subrole: String?) -> Bool {
        [role, subrole]
            .compactMap { $0?.lowercased() }
            .contains { $0.contains("secure") || $0.contains("password") }
    }

    private func inferInsertedRange(
        beforeValue: String,
        afterValue: String,
        selectedRange: NSRange?,
        pastedText: String
    ) -> NSRange? {
        let beforeNSString = beforeValue as NSString
        let afterNSString = afterValue as NSString
        let pastedLength = (pastedText as NSString).length

        if let selectedRange,
           NSMaxRange(selectedRange) <= beforeNSString.length {
            let expected = beforeNSString.replacingCharacters(in: selectedRange, with: pastedText)
            if expected == afterValue {
                return NSRange(location: selectedRange.location, length: pastedLength)
            }
        }

        var prefixLength = 0
        let sharedLength = min(beforeNSString.length, afterNSString.length)
        while prefixLength < sharedLength,
              beforeNSString.character(at: prefixLength) == afterNSString.character(at: prefixLength) {
            prefixLength += 1
        }

        var suffixLength = 0
        while suffixLength < beforeNSString.length - prefixLength,
              suffixLength < afterNSString.length - prefixLength,
              beforeNSString.character(at: beforeNSString.length - suffixLength - 1)
                == afterNSString.character(at: afterNSString.length - suffixLength - 1) {
            suffixLength += 1
        }

        let changedAfterLength = afterNSString.length - prefixLength - suffixLength
        guard changedAfterLength == pastedLength else { return nil }
        let changedAfter = afterNSString.substring(
            with: NSRange(location: prefixLength, length: changedAfterLength)
        )
        guard changedAfter == pastedText else { return nil }
        return NSRange(location: prefixLength, length: pastedLength)
    }
}
