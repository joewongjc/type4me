import XCTest
@testable import Type4Me

final class HotkeyChordToleranceTests: XCTestCase {
    private let space: CGKeyCode = 49
    private let fn: CGKeyCode = 63
    private let option: CGKeyCode = 58
    private let control: CGKeyCode = 59
    private let shift: CGKeyCode = 56
    private let suite = "Type4MeTests.SpaceChord.\(UUID())"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private let manager = HotkeyManager()
    private let counters = BindingCounters()
    private var posted: [CGEvent] = []
    private var clock: TimeInterval = 100

    override func setUp() {
        super.setUp()
        manager.now = { [unowned self] in self.clock }
        manager.spaceChord.uptime = manager.now
        manager.spaceChord.post = { [weak self] in self?.posted.append($0) }
        manager.registerBindings([binding()])
    }

    override func tearDown() {
        manager.stop()
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func binding(
        _ modifiers: CGEventFlags = .maskSecondaryFn, key: CGKeyCode = 49,
        style: HotkeyStyle = .toggle, waitForAll: Bool = false,
        onStart: (@Sendable () -> Void)? = nil
    ) -> ModeBinding {
        ModeBinding(
            bindingId: UUID(), modeId: UUID(), keyCode: key, modifiers: modifiers,
            style: style, releaseAllKeys: waitForAll,
            onStart: { [counters] in counters.recordStart(); onStart?() },
            onStop: { [counters] in counters.recordStop() }
        )
    }

    /// True means the original event was passed through unchanged.
    @discardableResult
    private func passes(
        _ type: CGEventType, _ key: CGKeyCode, _ flags: CGEventFlags = [], repeating: Bool = false
    ) throws -> Bool {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp))
        event.type = type
        event.flags = flags
        if repeating { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return manager.handleKeyboardEvent(type: type, event: event, defaults: defaults) != nil
    }

    private func enable() {
        defaults.set(true, forKey: SpaceChordBuffer.enabledKey)
    }

    func testOffByDefaultAndLiveOptOutLeaveTypingUntouched() throws {
        defaults.set(0.06, forKey: "tf_chordToleranceWindow")
        for enabled in [nil, false] as [Bool?] {
            if let enabled {
                enable()
                XCTAssertFalse(try passes(.keyDown, space))
                XCTAssertFalse(try passes(.flagsChanged, fn, .maskSecondaryFn))
                XCTAssertFalse(try passes(.keyUp, space, .maskSecondaryFn))
                XCTAssertFalse(try passes(.flagsChanged, fn))
                XCTAssertEqual(counters.startCount, 1)
                defaults.set(enabled, forKey: SpaceChordBuffer.enabledKey)
            }
            XCTAssertTrue(try passes(.keyDown, space))
            XCTAssertTrue(try passes(.keyDown, 0))
            XCTAssertTrue(try passes(.keyUp, space))
            XCTAssertFalse(manager.spaceChord.isPending)
            XCTAssertTrue(posted.isEmpty)
        }
    }

    @MainActor
    func testSyncedOptOutWhileSpaceIsPendingReplaysTyping() async throws {
        let source = SyncPreferencesSource(defaults: defaults)
        let key = SpaceChordBuffer.enabledKey
        try await source.apply(puts: [key: SyncPreferencesSource.encode(true)], deletes: [])
        XCTAssertFalse(try passes(.keyDown, space))

        try await source.apply(puts: [key: SyncPreferencesSource.encode(false)], deletes: [])
        try passes(.flagsChanged, fn, .maskSecondaryFn)
        XCTAssertEqual(counters.startCount, 0)
        XCTAssertFalse(manager.spaceChord.isPending)
        XCTAssertEqual(posted.map(\.type), [.keyDown, .flagsChanged])
    }

    func testSettingsFollowLanguageWithoutRelaunch() {
        let original = UserDefaults.standard.object(forKey: "tf_language")
        defer { UserDefaults.standard.set(original, forKey: "tf_language") }
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(GeneralSettingsTab.spaceChordTitle, "允许先按空格键再按修饰键")
        XCTAssertTrue(GeneralSettingsTab.spaceChordSubtitle.contains("60 毫秒"))
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(GeneralSettingsTab.spaceChordTitle, "Allow Space Before Modifiers")
        XCTAssertTrue(GeneralSettingsTab.spaceChordSubtitle.contains("60 ms"))
    }

    func testModifierFirstRemainsImmediateWithEitherSetting() throws {
        for enabled in [false, true] {
            defaults.set(enabled, forKey: SpaceChordBuffer.enabledKey)
            XCTAssertTrue(try passes(.flagsChanged, fn, .maskSecondaryFn))
            XCTAssertFalse(try passes(.keyDown, space, .maskSecondaryFn))
            XCTAssertFalse(manager.spaceChord.isPending)
            XCTAssertFalse(try passes(.keyUp, space, .maskSecondaryFn))
            XCTAssertTrue(try passes(.flagsChanged, fn))
        }
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertEqual(counters.stopCount, 1)
        XCTAssertTrue(posted.isEmpty)
    }

    func testReverseChordCancelsFnDoubleTapAndBalancesBothKeys() throws {
        enable()
        let doubleTap = binding([], key: fn, style: .doubleTap)
        manager.registerBindings([doubleTap, binding()])
        XCTAssertTrue(try passes(.flagsChanged, fn, .maskSecondaryFn))
        XCTAssertTrue(try passes(.flagsChanged, fn))
        XCTAssertTrue(manager.hasPendingDoubleTap(for: doubleTap.bindingId))
        XCTAssertFalse(try passes(.keyDown, space))
        clock += 0.04
        XCTAssertFalse(try passes(.flagsChanged, fn, .maskSecondaryFn))
        XCTAssertFalse(manager.hasPendingDoubleTap(for: doubleTap.bindingId))
        XCTAssertFalse(try passes(.flagsChanged, fn))
        XCTAssertFalse(try passes(.keyDown, space, repeating: true))
        XCTAssertFalse(try passes(.keyUp, space))
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertTrue(posted.isEmpty)
    }

    func testReverseHoldRespectsBothReleasePoliciesAndOrders() throws {
        enable()
        for wait in [true, false] {
            for modifierFirst in [true, false] {
                let hold = binding(.maskAlternate, style: .hold, waitForAll: wait)
                manager.registerBindings([hold])
                counters.reset()
                XCTAssertFalse(try passes(.keyDown, space))
                XCTAssertFalse(try passes(.flagsChanged, option, .maskAlternate))
                XCTAssertEqual(counters.startCount, 1)
                if modifierFirst {
                    XCTAssertFalse(try passes(.flagsChanged, option))
                    XCTAssertEqual(counters.stopCount, wait ? 0 : 1)
                    XCTAssertFalse(try passes(.keyDown, space, repeating: true))
                    XCTAssertFalse(try passes(.keyUp, space))
                } else {
                    XCTAssertFalse(try passes(.keyUp, space, .maskAlternate))
                    XCTAssertEqual(counters.stopCount, wait ? 0 : 1)
                    XCTAssertFalse(try passes(.flagsChanged, option))
                }
                XCTAssertEqual(counters.stopCount, 1)
                XCTAssertFalse(manager.hasPendingSafetyTimer(for: hold.bindingId))
                XCTAssertFalse(manager.isHoldActive(for: hold.bindingId))
                XCTAssertTrue(try passes(.keyUp, space))
                XCTAssertTrue(posted.isEmpty)
            }
        }
    }

    func testModifierFirstReleaseDoesNotBlockNextStandaloneShortcut() throws {
        enable()
        manager.registerBindings([binding(.maskAlternate, style: .hold, waitForAll: true), binding([], key: fn)])
        try passes(.keyDown, space)
        try passes(.flagsChanged, option, .maskAlternate)
        try passes(.flagsChanged, option)
        try passes(.keyUp, space)
        XCTAssertEqual(counters.stopCount, 1)
        try passes(.flagsChanged, fn, .maskSecondaryFn)
        try passes(.flagsChanged, fn)
        XCTAssertEqual(counters.startCount, 2)
    }

    func testOnlyOneMissingModifierAndOnlySpaceAreEligible() throws {
        enable()
        manager.registerBindings([binding([.maskControl, .maskAlternate]), binding(.maskSecondaryFn, key: 15)])
        XCTAssertTrue(try passes(.keyDown, 15))
        XCTAssertTrue(try passes(.keyDown, space, .maskCommand))
        XCTAssertTrue(try passes(.keyDown, space))
        XCTAssertTrue(try passes(.flagsChanged, control, .maskControl))
        XCTAssertFalse(try passes(.keyDown, space, .maskControl))
        XCTAssertFalse(try passes(.flagsChanged, option, [.maskControl, .maskAlternate]))
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertTrue(posted.isEmpty)
    }

    func testExactShortcutBeatsLongerChord() throws {
        enable()
        manager.registerBindings([binding([.maskControl, .maskAlternate]), binding(.maskControl)])
        XCTAssertFalse(try passes(.keyDown, space, .maskControl))
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertFalse(manager.spaceChord.isPending)
        XCTAssertTrue(posted.isEmpty)
    }

    func testReleaseAllTracksTheOriginalOptionKey() throws {
        enable()
        manager.registerBindings([binding(.maskAlternate, style: .hold, waitForAll: true)])
        let flags = CGEventFlags.maskAlternate.rawValue
        let left = CGEventFlags(rawValue: flags | ModeBinding.deviceLeftOptionMask)
        let right = CGEventFlags(rawValue: flags | ModeBinding.deviceRightOptionMask)
        XCTAssertFalse(try passes(.keyDown, space))
        XCTAssertFalse(try passes(.flagsChanged, option, left))
        XCTAssertFalse(try passes(.keyUp, space, left))
        XCTAssertEqual(counters.stopCount, 0)
        try passes(.flagsChanged, option, right)
        XCTAssertEqual(counters.stopCount, 1)
    }

    func testReleaseCannotCompleteSubsetShortcut() throws {
        enable()
        manager.registerBindings([binding([.maskControl, .maskAlternate]), binding([])])
        XCTAssertFalse(try passes(.keyDown, space, .maskControl))
        try passes(.flagsChanged, control)
        XCTAssertEqual(counters.startCount, 0)
        XCTAssertEqual(posted.map(\.type), [.keyDown, .flagsChanged])
        XCTAssertEqual(posted.first?.flags, .maskControl)
    }

    func testDeadlineAppliesEvenIfTimerHasNotRun() throws {
        enable()
        XCTAssertFalse(try passes(.keyDown, space))
        clock += 0.061
        try passes(.flagsChanged, fn, .maskSecondaryFn)
        XCTAssertEqual(counters.startCount, 0)
        XCTAssertEqual(posted.map(\.type), [.keyDown, .flagsChanged])
    }

    func testTimerReplayAndTrailingInputStayOrderedAndDoNotRearm() throws {
        enable()
        let expired = expectation(description: "Space posted by timer")
        manager.spaceChord.post = { [weak self] event in
            self?.posted.append(event)
            if self?.posted.count == 1 { expired.fulfill() }
        }
        XCTAssertFalse(try passes(.keyDown, space))
        wait(for: [expired], timeout: 1)
        XCTAssertFalse(try passes(.keyUp, space))
        XCTAssertFalse(try passes(.keyDown, 0))
        XCTAssertEqual(posted.map(\.type), [.keyDown, .keyUp, .keyDown])
        for event in posted {
            XCTAssertNotNil(manager.handleKeyboardEvent(type: event.type, event: event, defaults: defaults))
        }
        XCTAssertFalse(manager.spaceChord.isPending)
        XCTAssertTrue(try passes(.keyUp, 0))
    }

    func testQuickTapAndLostLoopbackFailOpen() throws {
        enable()
        XCTAssertFalse(try passes(.keyDown, space))
        XCTAssertFalse(try passes(.keyUp, space))
        XCTAssertEqual(posted.map(\.type), [.keyDown, .keyUp])
        clock += 0.09
        XCTAssertFalse(try passes(.keyDown, 0))
        clock += 0.02
        XCTAssertTrue(try passes(.keyUp, 0))
        let lateSpace = try XCTUnwrap(posted.first)
        XCTAssertNotNil(manager.handleKeyboardEvent(type: .keyDown, event: lateSpace, defaults: defaults))
        XCTAssertFalse(manager.spaceChord.isPending)
    }

    func testTypingAndEscapeFlushSpaceBeforeTheNextKey() throws {
        enable()
        defaults.set(false, forKey: HotkeyManager.escapeCancelsRecordingKey)
        for key: CGKeyCode in [0, 53] {
            posted.removeAll()
            XCTAssertFalse(try passes(.keyDown, space))
            XCTAssertTrue(try passes(.keyUp, 15))
            XCTAssertTrue(manager.spaceChord.isPending)
            XCTAssertFalse(try passes(.keyDown, key))
            XCTAssertEqual(posted.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [49, Int64(key)])
            for event in posted {
                XCTAssertNotNil(manager.handleKeyboardEvent(type: event.type, event: event, defaults: defaults))
            }
            XCTAssertTrue(try passes(.keyUp, space))
        }
    }

    func testResetAndSuppressionFlushPendingSpace() throws {
        enable()
        XCTAssertFalse(try passes(.keyDown, space))
        manager.resetActiveState()
        XCTAssertFalse(manager.spaceChord.isPending)
        XCTAssertFalse(try passes(.keyDown, space))
        manager.isSuppressed = true
        XCTAssertFalse(manager.spaceChord.isPending)
        XCTAssertEqual(posted.map(\.type), [.keyDown, .keyDown])
    }

    func testSynchronousRegistrationDoesNotRearmHeldModifier() throws {
        enable()
        let ctrl = binding([], key: control)
        let chord = binding([.maskControl, .maskAlternate]) { [weak manager] in
            manager?.registerBindings([ctrl])
        }
        manager.registerBindings([ctrl, chord])
        XCTAssertFalse(try passes(.flagsChanged, control, .maskControl))
        XCTAssertFalse(try passes(.keyDown, space, .maskControl))
        XCTAssertFalse(try passes(.flagsChanged, option, [.maskControl, .maskAlternate]))
        XCTAssertFalse(try passes(.flagsChanged, option, .maskControl))
        XCTAssertFalse(try passes(.keyUp, space, .maskControl))
        XCTAssertTrue(try passes(.flagsChanged, control))
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertTrue(posted.isEmpty)
    }

    func testRecoveryChecksPendingSpaceBeforeCompletingChord() throws {
        enable()
        XCTAssertFalse(try passes(.keyDown, space))
        manager.recoverStuckHolds(currentFlags: [], isKeyDown: { _ in false })
        XCTAssertFalse(manager.spaceChord.isPending)
        XCTAssertTrue(try passes(.flagsChanged, fn, .maskSecondaryFn))
        XCTAssertTrue(try passes(.flagsChanged, fn))
        XCTAssertEqual(counters.startCount, 0)
        XCTAssertTrue(posted.isEmpty)

        XCTAssertFalse(try passes(.keyDown, space))
        manager.recoverStuckHolds(currentFlags: [], isKeyDown: { $0 == self.space })
        XCTAssertFalse(try passes(.flagsChanged, fn, .maskSecondaryFn))
        XCTAssertFalse(try passes(.keyUp, space, .maskSecondaryFn))
        XCTAssertFalse(try passes(.flagsChanged, fn))
        XCTAssertEqual(counters.startCount, 1)
    }

    func testRecoveryAfterMissedReverseModifierReleaseAllowsNextShortcut() throws {
        enable()
        for wait in [false, true] {
            for spaceDown in [false, true] {
                let hold = binding(.maskAlternate, style: .hold, waitForAll: wait)
                let standalone = binding([], key: fn)
                manager.registerBindings([hold, standalone])
                counters.reset()
                XCTAssertFalse(try passes(.keyDown, space))
                XCTAssertFalse(try passes(.flagsChanged, option, .maskAlternate))
                if !spaceDown { XCTAssertFalse(try passes(.keyUp, space, .maskAlternate)) }

                manager.recoverStuckHolds(currentFlags: [], isKeyDown: { spaceDown && $0 == self.space })
                XCTAssertEqual(counters.stopCount, wait && spaceDown ? 0 : 1)
                if spaceDown {
                    XCTAssertFalse(try passes(.keyDown, space, repeating: true))
                    XCTAssertFalse(try passes(.keyUp, space))
                }
                XCTAssertEqual(counters.stopCount, 1)
                XCTAssertFalse(manager.hasPendingSafetyTimer(for: hold.bindingId))
                try passes(.flagsChanged, fn, .maskSecondaryFn)
                try passes(.flagsChanged, fn)
                XCTAssertTrue(manager.isActiveRecordingBinding(standalone.bindingId))
                XCTAssertEqual(counters.startCount, 2)
            }
        }
    }

    func testReverseReleaseAllForwardsExposedModifierWhenStopping() throws {
        enable()
        let hold = binding(.maskAlternate, style: .hold, waitForAll: true)
        manager.registerBindings([hold])
        XCTAssertFalse(try passes(.keyDown, space))
        XCTAssertFalse(try passes(.flagsChanged, option, .maskAlternate))
        XCTAssertFalse(try passes(.keyUp, space, .maskAlternate))
        XCTAssertTrue(try passes(.keyDown, 0, .maskAlternate))
        XCTAssertTrue(try passes(.keyUp, 0, .maskAlternate))
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertTrue(try passes(.flagsChanged, option))
        XCTAssertEqual(counters.stopCount, 1)
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: hold.bindingId))
        XCTAssertTrue(posted.isEmpty)
    }

    func testReverseReleaseAllForwardsInitialModifierWhenStopping() throws {
        enable()
        let hold = binding([.maskControl, .maskAlternate], style: .hold, waitForAll: true)
        manager.registerBindings([hold])
        XCTAssertTrue(try passes(.flagsChanged, control, .maskControl))
        XCTAssertFalse(try passes(.keyDown, space, .maskControl))
        XCTAssertFalse(try passes(.flagsChanged, option, [.maskControl, .maskAlternate]))
        XCTAssertFalse(try passes(.flagsChanged, option, .maskControl))
        XCTAssertFalse(try passes(.keyUp, space, .maskControl))
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertTrue(try passes(.flagsChanged, control))
        XCTAssertEqual(counters.stopCount, 1)
    }

    func testRecoveryOfExposedModifierAfterSpaceUp() throws {
        enable()
        let hold = binding(.maskAlternate, style: .hold, waitForAll: true)
        let standalone = binding([], key: fn)
        manager.registerBindings([hold, standalone])
        XCTAssertTrue(try passes(.keyDown, 0))
        XCTAssertFalse(try passes(.keyDown, space))
        XCTAssertFalse(try passes(.flagsChanged, option, .maskAlternate))
        XCTAssertFalse(try passes(.keyUp, space, .maskAlternate))
        XCTAssertTrue(try passes(.keyUp, 0, .maskAlternate))
        manager.recoverStuckHolds(currentFlags: [], isKeyDown: { _ in false })
        XCTAssertEqual(counters.stopCount, 1)
        try passes(.flagsChanged, fn, .maskSecondaryFn)
        try passes(.flagsChanged, fn)
        XCTAssertTrue(manager.isActiveRecordingBinding(standalone.bindingId))
    }

    func testSuppressionEndsBeforeReverseHoldReleases() throws {
        enable()
        let hold = binding(.maskAlternate, style: .hold)
        manager.registerBindings([hold])
        XCTAssertFalse(try passes(.keyDown, space))
        XCTAssertFalse(try passes(.flagsChanged, option, .maskAlternate))
        manager.isSuppressed = true
        manager.isSuppressed = false
        XCTAssertFalse(try passes(.flagsChanged, option))
        XCTAssertEqual(counters.stopCount, 1)
        XCTAssertFalse(try passes(.keyDown, space, repeating: true))
        XCTAssertFalse(try passes(.keyUp, space))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: hold.bindingId))
    }

    /// The cancelled recording can end, which resets the manager, at any time while
    /// the keys go up one by one. None of them starts the shortcut of Control alone.
    func testReleasingReverseChordAfterEscapeStartsNothing() throws {
        try releaseReverseChordAfterEscape(flag: [
            control: .maskControl, shift: .maskShift, option: .maskAlternate,
        ])
    }

    /// Real keyboards also say which of the two keys it is.
    func testReleasingReverseChordOfARealKeyboardAfterEscapeStartsNothing() throws {
        func left(_ flag: CGEventFlags, _ side: UInt64) -> CGEventFlags {
            CGEventFlags(rawValue: flag.rawValue | side)
        }
        try releaseReverseChordAfterEscape(flag: [
            control: left(.maskControl, ModeBinding.deviceLeftControlMask),
            shift: left(.maskShift, ModeBinding.deviceLeftShiftMask),
            option: left(.maskAlternate, ModeBinding.deviceLeftOptionMask),
        ])
    }

    private func releaseReverseChordAfterEscape(flag: [CGKeyCode: CGEventFlags]) throws {
        enable()
        manager.onESCAbort = { true }
        for (style, wait) in [(HotkeyStyle.toggle, false), (.hold, false), (.hold, true)] {
            for first in [[control], [control, shift]] {
                let all = first.reduce(into: flag[option]!) { $0.insert(flag[$1]!) }
                let modifiers = CGEventFlags(rawValue: all.rawValue & ~ModeBinding.allDeviceModifierMasks)
                func press(_ message: String) throws {
                    var held: CGEventFlags = []
                    for key in first {
                        held.insert(flag[key]!)
                        try passes(.flagsChanged, key, held)
                    }
                    XCTAssertFalse(try passes(.keyDown, space, held), message)
                    XCTAssertFalse(try passes(.flagsChanged, option, all), message)
                }
                func release(_ order: [CGKeyCode], resetBefore: Int?, _ message: String) throws {
                    var held = all
                    for (index, key) in order.enumerated() {
                        if index == resetBefore { manager.resetActiveState() }
                        if let flag = flag[key] {
                            held.remove(flag)
                            try passes(.flagsChanged, key, held)
                        } else {
                            XCTAssertFalse(try passes(.keyUp, space, held), message)
                        }
                    }
                    if resetBefore == order.count { manager.resetActiveState() }
                }
                for order in Self.orders(of: first + [option, space]) {
                    for resetBefore in [nil] + (0...order.count).map(Optional.some) {
                        let message = "\(style) \(wait) \(order), reset before release \(resetBefore.map(String.init) ?? "-")"
                        let chord = binding(modifiers, style: style, waitForAll: wait)
                        let standalone = binding([], key: control)
                        manager.registerBindings([standalone, chord])
                        counters.reset()
                        try press(message)
                        XCTAssertTrue(manager.isActiveRecordingBinding(chord.bindingId), message)
                        XCTAssertFalse(try passes(.keyDown, 53, all), message)
                        try release(order, resetBefore: resetBefore, message)
                        XCTAssertEqual(counters.startCount, 1, message)
                        XCTAssertEqual(counters.stopCount, 0, message)

                        // Everything is released: both shortcuts work again.
                        try passes(.flagsChanged, control, flag[control]!)
                        try passes(.flagsChanged, control)
                        XCTAssertTrue(manager.isActiveRecordingBinding(standalone.bindingId), message)
                        XCTAssertEqual(counters.startCount, 2, message)
                        XCTAssertFalse(try passes(.keyDown, 53), message)
                        try press(message)
                        XCTAssertTrue(manager.isActiveRecordingBinding(chord.bindingId), message)
                        XCTAssertEqual(counters.startCount, 3, message)
                        try release(order, resetBefore: 0, message)
                    }
                }
            }
        }
        XCTAssertTrue(posted.isEmpty)
    }

    private static func orders(of keys: [CGKeyCode]) -> [[CGKeyCode]] {
        guard !keys.isEmpty else { return [[]] }
        return keys.flatMap { key in orders(of: keys.filter { $0 != key }).map { [key] + $0 } }
    }

    func testForwardingAnotherKeyExposesModifierSoReleasePassesThrough() throws {
        enable()
        XCTAssertFalse(try passes(.keyDown, space))
        XCTAssertFalse(try passes(.flagsChanged, fn, .maskSecondaryFn))
        XCTAssertTrue(try passes(.keyDown, 0, .maskSecondaryFn))
        XCTAssertTrue(try passes(.flagsChanged, fn))
        XCTAssertFalse(try passes(.keyUp, space))
    }
}
