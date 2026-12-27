import AppKit
import XCTest
@testable import Type4Me

final class TextInjectionOutcomeTests: XCTestCase {

    func testAutoReturnFollowsPasteAndTrackingExactlyOnce() {
        for tracked in [false, true] {
            let fixture = PasteFixture()
            let engine = fixture.engine()
            XCTAssertEqual(fixture.inject(using: engine, tracked: tracked), .inserted)
            XCTAssertEqual(fixture.focusChecks, 1)
            XCTAssertEqual(fixture.appReadsAtReturn, tracked ? 3 : 1)
            XCTAssertEqual(fixture.events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [9, 9, 36, 36])
            XCTAssertEqual(fixture.events.map(\.type), [.keyDown, .keyUp, .keyDown, .keyUp])
            XCTAssertEqual(fixture.events.map(\.flags), [.maskCommand, [], [], []])
            XCTAssertTrue(fixture.events.allSatisfy(TextInjectionEngine.isSyntheticInput))
            XCTAssertEqual(fixture.pasteboard.string(forType: .string), "hello")
            engine.finishClipboardRestore()
            XCTAssertEqual(fixture.pasteboard.string(forType: .string), "original")
        }
    }

    func testAutoReturnSkipsUnavailableOrChangedFocusAndFailedPaste() {
        for tracked in [false, true] {
            for focus in [PasteFixture.Focus.unavailable, .changed] {
                let fixture = PasteFixture()
                fixture.focus = focus
                XCTAssertEqual(fixture.inject(using: fixture.engine(), tracked: tracked), .inserted)
                XCTAssertEqual(fixture.events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [9, 9])
            }
            let failed = PasteFixture()
            failed.pasteSucceeds = false
            XCTAssertEqual(failed.inject(using: failed.engine(), tracked: tracked), .copiedToClipboard)
            XCTAssertEqual(failed.events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [9, 9])
            XCTAssertEqual(failed.focusChecks, 0)
            XCTAssertEqual(failed.pasteboard.string(forType: .string), "hello")
        }
    }

    func testAutoReturnSkipsInternalInsertionAndClipboardFallback() {
        for tracked in [false, true] {
            for internalInsertion in [true, false] {
                let fixture = PasteFixture()
                fixture.app = nil
                fixture.internalInsertion = internalInsertion
                let outcome = fixture.inject(using: fixture.engine(), tracked: tracked)
                XCTAssertEqual(outcome, internalInsertion ? .inserted : .copiedToClipboard)
                XCTAssertEqual(fixture.pasteboard.string(forType: .string), internalInsertion ? "original" : "hello")
                XCTAssertEqual(fixture.focusCaptures, 0)
                XCTAssertTrue(fixture.events.isEmpty)
            }
        }
    }

    func testEmptyAndDefaultInjectionsDoNotCheckReturnFocus() {
        let fixture = PasteFixture()
        let engine = fixture.engine()
        XCTAssertEqual(engine.inject("", pressReturn: true), .inserted)
        XCTAssertTrue(fixture.events.isEmpty)
        XCTAssertEqual(engine.inject("recovery"), .inserted)
        XCTAssertEqual(fixture.events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [9, 9])
        fixture.events.removeAll()
        let tracked = engine.injectTracked(
            "hello", sourceText: "hello", sourceRecordID: "test", modeID: ProcessingMode.directId,
            shouldCaptureApp: { _ in false }
        )
        XCTAssertEqual(tracked.outcome, .inserted)
        XCTAssertEqual(fixture.events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [9, 9])
        XCTAssertEqual(fixture.focusCaptures, 0)
    }

    func testShouldRestoreClipboardMatchesPolicy() {
        XCTAssertTrue(TextInjectionEngine.shouldRestoreClipboard(retention: .restoreOriginal))
        XCTAssertFalse(TextInjectionEngine.shouldRestoreClipboard(retention: .retainResult))
    }

    func testResolveDeliveryTargetFallbackConditions() {
        // 1. Nil frontmost app
        XCTAssertEqual(
            TextInjectionEngine.resolveDeliveryTarget(frontmost: nil, selfBundleIdentifier: "com.type4me.app"),
            .fallbackToClipboard
        )

        // 2. Type4Me itself is frontmost (matches selfBundleIdentifier)
        let currentApp = StubRunningApplication(bundleIdentifier: "com.type4me.app", isTerminated: false)
        XCTAssertEqual(
            TextInjectionEngine.resolveDeliveryTarget(
                frontmost: currentApp,
                selfBundleIdentifier: currentApp.bundleIdentifier
            ),
            .fallbackToClipboard
        )

        // 3. Different app that is alive resolves to .app
        XCTAssertEqual(
            TextInjectionEngine.resolveDeliveryTarget(
                frontmost: currentApp,
                selfBundleIdentifier: "com.other.unique.bundle.id"
            ),
            .app(currentApp)
        )

        // 4. A terminated app cannot receive the result.
        let terminatedApp = StubRunningApplication(bundleIdentifier: "com.editor.app", isTerminated: true)
        XCTAssertEqual(
            TextInjectionEngine.resolveDeliveryTarget(
                frontmost: terminatedApp,
                selfBundleIdentifier: "com.type4me.app"
            ),
            .fallbackToClipboard
        )
    }

    /// What each simulated shortcut really sends. The system keeps the flags of the
    /// last key event as held modifiers, so a key-up must not carry any.
    @MainActor
    func testSimulatedKeysLeaveNoModifierBehind() throws {
        let sent = SentKeys()
        let revise = SystemReviseAccessibilityClient(sendKeys: sent.send)
        let dictation = PasteFixture()
        let shortcuts: [(name: String, keys: [(CGKeyCode, CGEventFlags)], press: () throws -> [CGEvent])] = [
            ("copy", [(8, .maskCommand)], { PromptContext.postCopyShortcut(send: sent.send); return sent.take() }),
            ("delete in Revise", [(51, [])], { try revise.pressDelete(); return sent.take() }),
            ("paste in Revise", [(9, .maskCommand)], { try revise.paste(); return sent.take() }),
            ("paste and Return after dictation", [(9, .maskCommand), (36, [])], {
                _ = dictation.inject(using: dictation.engine(), tracked: false)
                return dictation.events
            }),
        ]
        for (name, keys, press) in shortcuts {
            let events = try press()
            XCTAssertEqual(events.count, keys.count * 2, name)
            guard events.count == keys.count * 2 else { continue }
            for (index, (key, flags)) in keys.enumerated() {
                let (down, up) = (events[index * 2], events[index * 2 + 1])
                XCTAssertEqual(down.type, .keyDown, name)
                XCTAssertEqual(up.type, .keyUp, name)
                XCTAssertEqual(down.flags, flags, name)
                XCTAssertEqual(up.flags, [], name)
                for event in [down, up] {
                    XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), Int64(key), name)
                    XCTAssertTrue(TextInjectionEngine.isSyntheticInput(event), name)
                }
            }
        }
    }

    func testReviseReportsAKeyThatCannotBeSent() {
        let revise = SystemReviseAccessibilityClient(sendKeys: { _, _ in false })
        XCTAssertThrowsError(try revise.pressDelete())
        XCTAssertThrowsError(try revise.paste())
    }

    /// A shortcut that builds or posts its own events would escape the test above.
    func testSimulatedKeysAreBuiltInOnePlace() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Type4Me")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var builders: Set<String> = []
        var senders: Set<String> = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains(#/keyboardEventSource\s*:/#) { builders.insert(file.lastPathComponent) }
            if text.contains(#/\.post(ToPid|\(\s*tap)/#) { senders.insert(file.lastPathComponent) }
        }
        XCTAssertEqual(builders, ["TextInjectionEngine.swift"])
        // The Space chord option holds back a key the user pressed and passes on that
        // same event. It builds none, so it cannot add a modifier nobody releases.
        XCTAssertEqual(senders.subtracting(["SpaceChordBuffer.swift"]), ["TextInjectionEngine.swift"])
    }

    func testSecureRoleDoesNotReadTrackedValue() {
        var didReadValue = false

        let value = TextInjectionEngine.trackedValue(
            role: "AXTextField",
            subrole: "AXSecureTextField"
        ) {
            didReadValue = true
            return "secret"
        }

        XCTAssertNil(value)
        XCTAssertFalse(didReadValue)
    }

    func testUnauthorizedAppNeverInvokesSnapshotReader() {
        var didRead = false

        let snapshot = TextInjectionEngine.authorizedSnapshot(
            bundleIdentifier: "com.apple.Terminal",
            authorize: { _ in false }
        ) {
            didRead = true
            return TextInjectionEngine.FocusedElementSnapshot(hasFocusedElement: true)
        }

        XCTAssertNil(snapshot)
        XCTAssertFalse(didRead)
    }

    func testResolveElementBundleIdentifierWithSuccessResolvesApp() {
        let resolved = TextInjectionEngine.resolveElementBundleIdentifier(
            pidStatus: .success,
            pid: 1234,
            appLookup: { pid in
                pid == 1234 ? "actual.element.app" : nil
            }
        )
        XCTAssertEqual(resolved, "actual.element.app")
    }

    func testResolveElementBundleIdentifierWithFailedPidStatusReturnsNil() {
        let resolved = TextInjectionEngine.resolveElementBundleIdentifier(
            pidStatus: .cannotComplete,
            pid: 1234,
            appLookup: { _ in "actual.element.app" }
        )
        XCTAssertNil(resolved)
    }

    func testResolveElementBundleIdentifierWithNilAppLookupReturnsNil() {
        let resolved = TextInjectionEngine.resolveElementBundleIdentifier(
            pidStatus: .success,
            pid: 1234,
            appLookup: { _ in nil }
        )
        XCTAssertNil(resolved)
    }

    func testAuthorizedSnapshotFailsClosedOnNilOrEmptyBundleIdentifier() {
        var didReadNil = false
        let nilSnapshot = TextInjectionEngine.authorizedSnapshot(
            bundleIdentifier: nil,
            authorize: { _ in true }
        ) {
            didReadNil = true
            return TextInjectionEngine.FocusedElementSnapshot(hasFocusedElement: true)
        }
        XCTAssertNil(nilSnapshot)
        XCTAssertFalse(didReadNil)

        var didReadEmpty = false
        let emptySnapshot = TextInjectionEngine.authorizedSnapshot(
            bundleIdentifier: "",
            authorize: { _ in true }
        ) {
            didReadEmpty = true
            return TextInjectionEngine.FocusedElementSnapshot(hasFocusedElement: true)
        }
        XCTAssertNil(emptySnapshot)
        XCTAssertFalse(didReadEmpty)
    }

    func testElementLevelAuthorizationRejectsElementOwnedByExcludedApp() {
        // App A is authorized, but element's PID resolves to excluded App B
        let authorize: (String?) -> Bool = { bundleID in
            bundleID != "com.apple.Terminal"
        }
        let initialApp = "com.apple.Notes"
        XCTAssertTrue(authorize(initialApp))

        let elementActualApp = TextInjectionEngine.resolveElementBundleIdentifier(
            pidStatus: .success,
            pid: 9999,
            appLookup: { _ in "com.apple.Terminal" }
        )
        XCTAssertEqual(elementActualApp, "com.apple.Terminal")

        var didRead = false
        let snapshot = TextInjectionEngine.authorizedSnapshot(
            bundleIdentifier: elementActualApp,
            authorize: authorize
        ) {
            didRead = true
            return TextInjectionEngine.FocusedElementSnapshot(
                bundleIdentifier: elementActualApp,
                value: "terminal password",
                hasFocusedElement: true
            )
        }

        XCTAssertNil(snapshot)
        XCTAssertFalse(didRead)
    }

    func testElementLevelResolutionFailureFailsClosedWithoutReadingSnapshot() {
        // Even if authorize would allow anything, an unresolvable element PID fails closed
        let elementActualApp = TextInjectionEngine.resolveElementBundleIdentifier(
            pidStatus: .cannotComplete,
            pid: 9999,
            appLookup: { _ in "com.apple.Notes" }
        )
        XCTAssertNil(elementActualApp)

        var didRead = false
        let snapshot = TextInjectionEngine.authorizedSnapshot(
            bundleIdentifier: elementActualApp,
            authorize: { _ in true }
        ) {
            didRead = true
            return TextInjectionEngine.FocusedElementSnapshot(
                bundleIdentifier: elementActualApp,
                value: "unverified element text",
                hasFocusedElement: true
            )
        }

        XCTAssertNil(snapshot)
        XCTAssertFalse(didRead)
    }

    @MainActor
    func testOwnEditableTextViewRequiresActiveAppAndEditableTextView() {
        let editable = NSTextView()
        XCTAssertIdentical(
            TextInjectionEngine.ownEditableTextView(isAppActive: true, firstResponder: editable),
            editable
        )

        // Type4Me is not the active app: the text belongs to whichever app is frontmost.
        XCTAssertNil(TextInjectionEngine.ownEditableTextView(isAppActive: false, firstResponder: editable))

        // Nothing focused, or the focused responder is not text: fall back to clipboard.
        XCTAssertNil(TextInjectionEngine.ownEditableTextView(isAppActive: true, firstResponder: nil))
        XCTAssertNil(TextInjectionEngine.ownEditableTextView(isAppActive: true, firstResponder: NSView()))

        // Read-only text (e.g. diagnostics) must never receive dictation.
        let readOnly = NSTextView()
        readOnly.isEditable = false
        XCTAssertNil(TextInjectionEngine.ownEditableTextView(isAppActive: true, firstResponder: readOnly))
    }

    @MainActor
    func testOwnTextViewInsertionReplacesSelection() throws {
        let textView = NSTextView()
        textView.string = "问题：XX"
        textView.setSelectedRange(NSRange(location: 3, length: 2))
        let target = try XCTUnwrap(
            TextInjectionEngine.ownEditableTextView(isAppActive: true, firstResponder: textView)
        )

        target.insertText("语音输入无效", replacementRange: target.selectedRange())

        XCTAssertEqual(textView.string, "问题：语音输入无效")
    }
}

/// Collects simulated keys instead of posting them.
private final class SentKeys: @unchecked Sendable {
    private var events: [CGEvent] = []
    var send: TextInjectionEngine.KeySender {
        { down, up in
            self.events += [down, up]
            return true
        }
    }

    func take() -> [CGEvent] {
        defer { events = [] }
        return events
    }
}

private final class PasteFixture: @unchecked Sendable {
    enum Focus { case unchanged, unavailable, changed }

    let pasteboard = NSPasteboard(name: .init("Type4MeTests.paste.\(UUID())"))
    var app: NSRunningApplication? = StubRunningApplication(bundleIdentifier: "com.test.editor", isTerminated: false)
    var internalInsertion = false
    var focus = Focus.unchanged
    var pasteSucceeds = true
    var focusCaptures = 0
    var focusChecks = 0
    var appReads = 0
    var appReadsAtReturn = 0
    var events: [CGEvent] = []

    init() {
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
    }

    deinit { pasteboard.releaseGlobally() }

    func engine() -> TextInjectionEngine {
        TextInjectionEngine(
            pasteboard: pasteboard,
            frontmostApplication: {
                self.appReads += 1
                return self.app
            },
            insertIntoOwnView: { _ in self.internalInsertion },
            returnFocusCheck: { pid in
                XCTAssertEqual(pid, self.app?.processIdentifier)
                self.focusCaptures += 1
                guard self.focus != .unavailable else { return nil }
                return {
                    self.focusChecks += 1
                    XCTAssertEqual(self.events.count, 2)
                    return self.focus == .unchanged
                }
            },
            postKeyPair: { down, up in
                self.events += [down, up]
                if down.getIntegerValueField(.keyboardEventKeycode) == 36 {
                    self.appReadsAtReturn = self.appReads
                }
                return self.pasteSucceeds
            }
        )
    }

    func inject(using engine: TextInjectionEngine, tracked: Bool) -> InjectionOutcome {
        if tracked {
            return engine.injectTracked(
                "hello", sourceText: "hello", sourceRecordID: "test", modeID: ProcessingMode.directId,
                pressReturn: true, shouldCaptureApp: { _ in false }
            ).outcome
        }
        return engine.inject("hello", pressReturn: true)
    }
}

private final class StubRunningApplication: NSRunningApplication, @unchecked Sendable {
    private let testBundleIdentifier: String
    private let testIsTerminated: Bool

    init(bundleIdentifier: String, isTerminated: Bool) {
        testBundleIdentifier = bundleIdentifier
        testIsTerminated = isTerminated
        super.init()
    }

    override var bundleIdentifier: String? { testBundleIdentifier }
    override var isTerminated: Bool { testIsTerminated }
    override var processIdentifier: pid_t { 1234 }
}
