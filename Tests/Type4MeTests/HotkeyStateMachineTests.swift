import XCTest
@testable import Type4Me

/// Thread-safe counters for capturing ModeBinding onStart/onStop/onAbort invocation counts.
final class BindingCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var _startCount = 0
    private var _stopCount = 0
    private var _abortCount = 0

    func recordStart() {
        lock.lock(); _startCount += 1; lock.unlock()
    }
    func recordStop() {
        lock.lock(); _stopCount += 1; lock.unlock()
    }
    func recordAbort() {
        lock.lock(); _abortCount += 1; lock.unlock()
    }

    var startCount: Int { lock.lock(); defer { lock.unlock() }; return _startCount }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return _stopCount }
    var abortCount: Int { lock.lock(); defer { lock.unlock() }; return _abortCount }

    func reset() {
        lock.lock()
        _startCount = 0
        _stopCount = 0
        _abortCount = 0
        lock.unlock()
    }
}

/// State-machine regression tests for multi-hotkey ghost hold prevention and
/// standalone modifier hotkey state machine lifecycle (Issue #243 / MSOR-7).
final class HotkeyStateMachineTests: XCTestCase {

    func testEscapeCancellationCanBeDisabledWithoutEndingRecording() throws {
        let suite = "Type4MeTests.Escape.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = makeManager()
        let counters = BindingCounters()
        let started = expectation(description: "modifier hold classified")
        let binding = ModeBinding(
            bindingId: UUID(), modeId: UUID(), keyCode: 63, modifiers: [], style: .hold,
            onStart: { started.fulfill() }, onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([binding])
        manager.simulateModifierFlags(.maskSecondaryFn, keyCode: 63)
        wait(for: [started], timeout: 2)
        XCTAssertTrue(manager.isActiveRecordingBinding(binding.bindingId))
        var cancellations = 0
        manager.onESCAbort = {
            cancellations += 1
            return true
        }

        let escape = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        defaults.set(false, forKey: HotkeyManager.escapeCancelsRecordingKey)
        XCTAssertNotNil(manager.handleKeyboardEvent(type: .keyDown, event: escape, defaults: defaults))
        XCTAssertEqual(cancellations, 0)
        XCTAssertEqual(counters.abortCount, 0)
        XCTAssertTrue(manager.isActiveRecordingBinding(binding.bindingId))

        defaults.removeObject(forKey: HotkeyManager.escapeCancelsRecordingKey)
        XCTAssertNil(manager.handleKeyboardEvent(type: .keyDown, event: escape, defaults: defaults))
        XCTAssertEqual(cancellations, 1)
        manager.resetActiveState()
    }

    func testManualComposerConsumesModePressWithoutStartingVoiceOrHoldTimer() {
        for style in [ProcessingMode.HotkeyStyle.hold, .toggle] {
            let manager = makeManager()
            let counters = BindingCounters()
            let modeID = UUID()
            let binding = style == .hold
                ? makeHoldBinding(modeId: modeID, counters: counters)
                : makeToggleBinding(modeId: modeID, counters: counters)
            var submittedModes: [UUID] = []
            manager.onManualModePress = { submittedModes.append($0); return true }
            manager.registerBindings([binding])
            manager.simulateBindingEvent(binding, pressed: true)
            manager.simulateBindingEvent(binding, pressed: false)
            XCTAssertEqual(submittedModes, [modeID])
            XCTAssertEqual(counters.startCount, 0)
            XCTAssertEqual(counters.stopCount, 0)
            XCTAssertFalse(manager.isActiveRecordingBinding(binding.bindingId))
            XCTAssertFalse(manager.isHoldActive(for: binding.bindingId))
            XCTAssertFalse(manager.hasPendingSafetyTimer(for: binding.bindingId))

            // Closing the composer restores the ordinary voice route.
            manager.onManualModePress = { _ in false }
            manager.simulateBindingEvent(binding, pressed: true)
            XCTAssertEqual(counters.startCount, 1)
            manager.simulateStopActiveRecording()
        }
    }

    func testManualModePressDoesNotStopLauncherOwnedSession() {
        let manager = makeManager()
        let voice = BindingCounters()
        let launcher = BindingCounters()
        let global = ModeBinding(bindingId: UUID(), owner: .manualInput,
                                 keyCode: 49, modifiers: [.maskControl, .maskAlternate], style: .toggle,
                                 onStart: { launcher.recordStart() },
                                 onStop: { launcher.recordStop() }, onAbort: {})
        let mode = makeHoldBinding(counters: voice)
        manager.registerBindings([global, mode])
        manager.simulateBindingEvent(global, pressed: true)
        manager.onManualModePress = { _ in true }
        manager.simulateBindingEvent(mode, pressed: true)
        manager.simulateBindingEvent(mode, pressed: false)
        XCTAssertEqual(launcher.startCount, 1)
        XCTAssertEqual(launcher.stopCount, 0)
        XCTAssertTrue(manager.isActiveRecordingBinding(global.bindingId))
        XCTAssertEqual(voice.startCount, 0)
        XCTAssertEqual(voice.stopCount, 0)
        manager.resetActiveState()
    }

    func testModifierChordReleaseInEitherOrderWithOptionOnAndOff() {
        let option = CGEventFlags.maskAlternate
        let command = CGEventFlags.maskCommand
        let chord = option.union(command)

        for enabled in [false, true] {
            for releaseOptionFirst in [false, true] {
                let manager = makeManager()
                let counters = BindingCounters()
                let started = expectation(description: "The complete Command + Left Option chord starts recording")
                let quick = ModeBinding(
                    bindingId: UUID(), modeId: UUID(), keyCode: 58,
                    modifiers: command, style: .hold, releaseAllKeys: enabled,
                    onStart: { started.fulfill() }, onStop: { counters.recordStop() }
                )
                manager.registerBindings([quick])
                manager.simulateModifierFlags(command, keyCode: 55)
                XCTAssertFalse(manager.hasPendingCandidateTimer())
                manager.simulateModifierFlags(chord, keyCode: 58)
                wait(for: [started], timeout: 2)

                manager.simulateModifierFlags(releaseOptionFirst ? command : option, keyCode: releaseOptionFirst ? 58 : 55)
                XCTAssertEqual(counters.stopCount, enabled ? 0 : 1)
                XCTAssertEqual(manager.hasPendingSafetyTimer(for: quick.bindingId), enabled)
                manager.simulateModifierFlags([], keyCode: releaseOptionFirst ? 55 : 58)
                XCTAssertEqual(counters.stopCount, 1)
                XCTAssertFalse(manager.isHoldActive(for: quick.bindingId))
                XCTAssertFalse(manager.hasPendingSafetyTimer(for: quick.bindingId))
            }
        }
    }

    func testReleaseAllStopsWithUnrelatedModifierStillDown() {
        let manager = makeManager()
        let counters = BindingCounters()
        let started = expectation(description: "Left Option and Left Command start recording")
        let command = CGEventFlags.maskCommand
        let chord = CGEventFlags([.maskCommand, .maskAlternate])
        let quick = ModeBinding(
            bindingId: UUID(), modeId: UUID(), keyCode: 58,
            modifiers: command, style: .hold, releaseAllKeys: true,
            onStart: { started.fulfill() }, onStop: { counters.recordStop() }
        )
        manager.registerBindings([quick])
        manager.simulateModifierFlags(command, rawFlags: command.rawValue | ModeBinding.deviceLeftCommandMask, keyCode: 55)
        manager.simulateModifierFlags(
            chord, rawFlags: chord.rawValue | ModeBinding.deviceLeftCommandMask | ModeBinding.deviceLeftOptionMask, keyCode: 58
        )
        wait(for: [started], timeout: 2)

        let leftAndRightCommand = command.rawValue | ModeBinding.deviceLeftCommandMask | ModeBinding.deviceRightCommandMask
        manager.simulateModifierFlags(chord, rawFlags: leftAndRightCommand | CGEventFlags.maskAlternate.rawValue | ModeBinding.deviceLeftOptionMask, keyCode: 54)
        manager.simulateModifierFlags(command, rawFlags: leftAndRightCommand, keyCode: 58)
        XCTAssertEqual(counters.stopCount, 0)
        manager.simulateModifierFlags(command, rawFlags: command.rawValue | ModeBinding.deviceRightCommandMask, keyCode: 55)
        XCTAssertEqual(counters.stopCount, 1)
        manager.simulateModifierFlags([], keyCode: 54)
        XCTAssertEqual(counters.stopCount, 1)
    }

    func testReleaseAllRetainsLongerModifierShortcut() {
        for extendBeforeRecording in [false, true] {
            let manager = makeManager()
            let shortCounters = BindingCounters()
            let longCounters = BindingCounters()
            let shortStarted = expectation(description: "Wait for Quick Mode to start if extending an active hold")
            let longStarted = expectation(description: "The added Control key starts the longer shortcut")
            let chord = CGEventFlags([.maskCommand, .maskAlternate])
            let longChord = chord.union(.maskControl)
            let quick = ModeBinding(
                bindingId: UUID(), modeId: UUID(), keyCode: 58, modifiers: .maskCommand,
                style: .hold, releaseAllKeys: true,
                onStart: { shortCounters.recordStart(); shortStarted.fulfill() },
                onStop: { shortCounters.recordStop() }
            )
            let fine = ModeBinding(
                bindingId: UUID(), modeId: UUID(), keyCode: 55, modifiers: [.maskAlternate, .maskControl],
                style: .hold, releaseAllKeys: true,
                onStart: { longCounters.recordStart(); longStarted.fulfill() },
                onStop: { longCounters.recordStop() }
            )
            manager.registerBindings([quick, fine])
            manager.simulateModifierFlags(.maskCommand, keyCode: 55)
            manager.simulateModifierFlags(chord, keyCode: 58)
            if !extendBeforeRecording { wait(for: [shortStarted], timeout: 2) }
            manager.simulateModifierFlags(longChord, keyCode: 59)
            wait(for: [longStarted], timeout: 2)

            manager.simulateModifierFlags(chord, keyCode: 59)
            manager.simulateModifierFlags(.maskCommand, keyCode: 58)
            XCTAssertTrue(manager.isActiveRecordingBinding(fine.bindingId))
            XCTAssertEqual(longCounters.stopCount, 0)
            XCTAssertEqual(shortCounters.startCount, extendBeforeRecording ? 0 : 1)
            XCTAssertEqual(shortCounters.stopCount, extendBeforeRecording ? 0 : 1)

            manager.simulateModifierFlags([], keyCode: 55)
            XCTAssertEqual(longCounters.stopCount, 1)
            XCTAssertFalse(manager.hasPendingCandidateTimer())
            if extendBeforeRecording {
                shortStarted.isInverted = true
                wait(for: [shortStarted], timeout: 0.05)
            }
        }
    }

    func testRegularChordReleaseInEitherOrder() throws {
        let key: CGKeyCode = 49
        let option = CGEventFlags.maskAlternate
        for releaseRegularKeyFirst in [false, true] {
            let manager = makeManager()
            let counters = BindingCounters()
            let binding = ModeBinding(
                bindingId: UUID(), modeId: UUID(), keyCode: key, modifiers: option,
                style: .hold, releaseAllKeys: true,
                onStart: { counters.recordStart() }, onStop: { counters.recordStop() }
            )
            manager.registerBindings([binding])
            let press = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true))
            let release = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false))
            press.flags = option
            release.flags = releaseRegularKeyFirst ? option : []
            manager.simulateModifierFlags(option, keyCode: 58)
            XCTAssertNil(manager.handleKeyboardEvent(type: .keyDown, event: press))
            XCTAssertEqual(counters.startCount, 1)
            if releaseRegularKeyFirst {
                XCTAssertNil(manager.handleKeyboardEvent(type: .keyUp, event: release))
                XCTAssertEqual(counters.stopCount, 0)
                manager.simulateModifierFlags([], keyCode: 58)
            } else {
                manager.simulateModifierFlags([], keyCode: 58)
                XCTAssertEqual(counters.stopCount, 0)
                XCTAssertNil(manager.handleKeyboardEvent(type: .keyUp, event: release))
            }
            XCTAssertEqual(counters.stopCount, 1)
            XCTAssertFalse(manager.hasPendingSafetyTimer(for: binding.bindingId))
            release.flags = []
            XCTAssertNotNil(manager.handleKeyboardEvent(type: .keyUp, event: release))
        }
    }

    func testRegularHoldStopsOnFirstReleaseDespiteChangedFlags() throws {
        for modifierFirst in [true, false] {
            let manager = makeManager()
            let counters = BindingCounters()
            let binding = makeHoldBinding(keyCode: 49, modifiers: .maskAlternate, counters: counters)
            manager.registerBindings([binding])
            let space = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
            let option = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 58, keyDown: false))
            space.flags = .maskAlternate
            manager.simulateModifierFlags(.maskAlternate, keyCode: 58)
            XCTAssertNil(manager.handleKeyboardEvent(type: .keyDown, event: space))
            if modifierFirst {
                option.flags = []
                XCTAssertNotNil(manager.handleKeyboardEvent(type: .flagsChanged, event: option))
                XCTAssertEqual(counters.stopCount, 1)
                space.flags = []
                space.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
                XCTAssertNil(manager.handleKeyboardEvent(type: .keyDown, event: space))
            } else {
                space.flags = [.maskAlternate, .maskShift]
                manager.simulateModifierFlags(space.flags, keyCode: 56)
                XCTAssertEqual(counters.stopCount, 0, "Extra modifiers do not end a hold")
            }
            XCTAssertNil(manager.handleKeyboardEvent(type: .keyUp, event: space))
            manager.simulateModifierFlags([], keyCode: 56)
            XCTAssertEqual(counters.stopCount, 1)
            XCTAssertFalse(manager.hasPendingSafetyTimer(for: binding.bindingId))
            space.flags = []
            XCTAssertNotNil(manager.handleKeyboardEvent(type: .keyUp, event: space))
        }
    }

    /// Replays physical key sequences around a hold that ends on its modifier.
    func testKeysAfterAModifierEndedHoldNeitherRestartNorGetLost() throws {
        let manager = makeManager()
        let chord = BindingCounters()
        let optionOnly = BindingCounters()
        let hold = makeHoldBinding(keyCode: 49, modifiers: .maskAlternate, counters: chord)
        manager.registerBindings([
            hold, makeHoldBinding(keyCode: 58, modifiers: [], counters: optionOnly),
        ])
        func send(_ type: CGEventType, _ key: CGKeyCode, _ flags: CGEventFlags, repeats: Bool = false) throws -> Bool {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp))
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeats ? 1 : 0)
            return manager.handleKeyboardEvent(type: type, event: event) != nil
        }

        _ = try send(.flagsChanged, 58, .maskAlternate)
        XCTAssertFalse(try send(.keyDown, 49, .maskAlternate))
        XCTAssertTrue(try send(.flagsChanged, 58, []), "The modifier release reaches the app")
        XCTAssertEqual(chord.stopCount, 1)

        // Space is still down: Option again must not start either binding.
        _ = try send(.flagsChanged, 58, .maskAlternate)
        XCTAssertFalse(try send(.keyDown, 49, .maskAlternate, repeats: true))
        XCTAssertEqual(chord.startCount, 1)
        _ = try send(.flagsChanged, 58, [])
        XCTAssertFalse(try send(.keyUp, 49, []))

        // Plain typing is untouched, and other keys were never consumed.
        XCTAssertTrue(try send(.keyDown, 49, []))
        XCTAssertTrue(try send(.keyDown, 49, [], repeats: true))
        XCTAssertTrue(try send(.keyUp, 49, []))
        XCTAssertTrue(try send(.keyDown, 0, []))
        XCTAssertTrue(try send(.keyUp, 0, []))

        // A lost key-up must not swallow the next press.
        _ = try send(.flagsChanged, 58, .maskAlternate)
        XCTAssertFalse(try send(.keyDown, 49, .maskAlternate))
        _ = try send(.flagsChanged, 58, [])
        XCTAssertTrue(try send(.keyDown, 49, []))
        XCTAssertTrue(try send(.keyUp, 49, []))

        XCTAssertEqual(chord.startCount, 2)
        XCTAssertEqual(chord.stopCount, 2)
        XCTAssertEqual(optionOnly.startCount, 0)
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: hold.bindingId))
    }

    func testRecoveryAfterMissingModifierReleaseRespectsReleaseAllKeys() throws {
        for waitForAll in [false, true] {
            let manager = makeManager()
            let counters = BindingCounters()
            let binding = ModeBinding(
                bindingId: UUID(), modeId: UUID(), keyCode: 49, modifiers: .maskAlternate,
                style: .hold, releaseAllKeys: waitForAll,
                onStart: { counters.recordStart() }, onStop: { counters.recordStop() },
                onAbort: { counters.recordAbort() }
            )
            manager.registerBindings([binding])
            manager.simulateModifierFlags(.maskAlternate, keyCode: 58)
            let space = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
            space.flags = .maskAlternate
            XCTAssertNil(manager.handleKeyboardEvent(type: .keyDown, event: space))
            manager.recoverStuckHolds(currentFlags: [], isKeyDown: { $0 == 49 })
            XCTAssertEqual(counters.stopCount, waitForAll ? 0 : 1)
            manager.recoverStuckHolds(currentFlags: [], isKeyDown: { _ in false })
            XCTAssertEqual(counters.stopCount, 1)
            XCTAssertEqual(counters.abortCount, 0)
            XCTAssertFalse(manager.hasPendingSafetyTimer(for: binding.bindingId))
            space.flags = []
            XCTAssertNotNil(manager.handleKeyboardEvent(type: .keyUp, event: space))
        }
    }

    // MARK: - After Escape

    private func send(
        _ type: CGEventType, _ key: CGKeyCode, _ flags: CGEventFlags = [], repeats: Bool = false,
        to manager: HotkeyManager
    ) throws -> Bool {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp))
        event.flags = flags
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeats ? 1 : 0)
        return manager.handleKeyboardEvent(type: type, event: event) != nil
    }

    /// The app may take seconds to finish a cancelled recording. The next press
    /// asks for a new recording all the same.
    func testToggleShortcutStartsAgainAfterEscape() throws {
        for wasProcessing in [false, true] {
            let manager = makeManager()
            let counters = BindingCounters()
            let binding = makeToggleBinding(keyCode: 79, counters: counters)
            manager.registerBindings([binding])
            manager.onESCAbort = { true }

            XCTAssertFalse(try send(.keyDown, 79, to: manager))
            // Escape right after the press, with the key still down.
            manager.isProcessing = wasProcessing
            XCTAssertFalse(try send(.keyDown, 53, to: manager))
            XCTAssertFalse(try send(.keyUp, 79, to: manager))
            XCTAssertFalse(manager.isActiveRecordingBinding(binding.bindingId))

            XCTAssertFalse(try send(.keyDown, 79, to: manager))
            XCTAssertFalse(try send(.keyUp, 79, to: manager))
            XCTAssertEqual(counters.startCount, 2)
            XCTAssertEqual(counters.stopCount, 0)

            XCTAssertFalse(try send(.keyDown, 79, to: manager))
            XCTAssertEqual(counters.stopCount, 1, "The new recording is stopped as usual")
        }
    }

    func testHoldShortcutAfterEscape() throws {
        for releaseAllKeys in [false, true] {
            let manager = makeManager()
            let counters = BindingCounters()
            let binding = ModeBinding(
                bindingId: UUID(), modeId: UUID(), keyCode: 49, modifiers: .maskAlternate,
                style: .hold, releaseAllKeys: releaseAllKeys,
                onStart: { counters.recordStart() }, onStop: { counters.recordStop() },
                onAbort: { counters.recordAbort() }
            )
            manager.registerBindings([binding])
            manager.onESCAbort = { true }

            _ = try send(.flagsChanged, 58, .maskAlternate, to: manager)
            XCTAssertFalse(try send(.keyDown, 49, .maskAlternate, to: manager))
            XCTAssertFalse(try send(.keyDown, 53, .maskAlternate, to: manager))
            XCTAssertFalse(manager.hasPendingSafetyTimer(for: binding.bindingId))

            // Still held: neither a repeat nor the release does anything, and
            // no key reaches the app.
            XCTAssertFalse(try send(.keyDown, 49, .maskAlternate, repeats: true, to: manager))
            XCTAssertFalse(try send(.keyUp, 49, .maskAlternate, to: manager))
            _ = try send(.flagsChanged, 58, to: manager)
            XCTAssertEqual(counters.startCount, 1)
            XCTAssertEqual(counters.stopCount, 0)

            _ = try send(.flagsChanged, 58, .maskAlternate, to: manager)
            XCTAssertFalse(try send(.keyDown, 49, .maskAlternate, to: manager))
            XCTAssertEqual(counters.startCount, 2)
            XCTAssertFalse(try send(.keyUp, 49, .maskAlternate, to: manager))
            _ = try send(.flagsChanged, 58, to: manager)
            XCTAssertEqual(counters.stopCount, 1)
            XCTAssertEqual(counters.abortCount, 0)
        }
    }

    /// Control+Shift+Space for dictation, and Control alone for another mode.
    private struct ControlKeys {
        let manager: HotkeyManager
        let chord = BindingCounters()
        let controlOnly = BindingCounters()
        let controlId = UUID()
        // With the bits a real keyboard sets for the left keys.
        static let control = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x1)
        static let shift = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x2)
        static let both = control.union(shift)
    }

    /// - Parameters:
    ///   - refusesChord: The app cannot start, and resets the manager right away.
    ///   - resetsOnStop: The recording is over as soon as it is stopped.
    private func makeControlKeys(
        controlStyle: ProcessingMode.HotkeyStyle = .toggle, chordStyle: ProcessingMode.HotkeyStyle = .toggle,
        releaseAllKeys: Bool = false, refusesChord: Bool = false, resetsOnStop: Bool = false
    ) -> ControlKeys {
        let keys = ControlKeys(manager: makeManager())
        let (control, chord) = (keys.controlOnly, keys.chord)
        let reset: @Sendable () -> Void = { [weak manager = keys.manager] in manager?.resetActiveState() }
        keys.manager.registerBindings([
            ModeBinding(
                bindingId: UUID(), modeId: UUID(), keyCode: 49, modifiers: [.maskControl, .maskShift],
                style: chordStyle, releaseAllKeys: releaseAllKeys,
                onStart: { chord.recordStart(); if refusesChord { reset() } },
                onStop: { chord.recordStop(); if resetsOnStop { reset() } }
            ),
            ModeBinding(
                bindingId: keys.controlId, modeId: UUID(), keyCode: 59, modifiers: [], style: controlStyle,
                onStart: { control.recordStart() },
                onStop: { control.recordStop(); if resetsOnStop { reset() } },
                onAbort: { control.recordAbort() }
            ),
        ])
        keys.manager.onESCAbort = { true }
        return keys
    }

    private func pressChord(_ keys: ControlKeys) throws {
        _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
        _ = try send(.flagsChanged, 56, ControlKeys.both, to: keys.manager)
        XCTAssertFalse(try send(.keyDown, 49, ControlKeys.both, to: keys.manager))
    }

    private func tapControl(_ keys: ControlKeys) throws {
        _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
        _ = try send(.flagsChanged, 59, to: keys.manager)
    }

    /// Escape while the keys of the shortcut are still down: letting go of them one
    /// by one leaves Control alone for a moment. The cancelled recording can end,
    /// which resets the manager, at any time in between.
    func testReleasingModifiersAfterEscapeStartsNothing() throws {
        typealias Keys = ControlKeys
        let spaceFirst: [(CGEventType, CGKeyCode, CGEventFlags)] = [
            (.keyUp, 49, Keys.both), (.flagsChanged, 56, Keys.control), (.flagsChanged, 59, []),
        ]
        let spaceLast: [(CGEventType, CGKeyCode, CGEventFlags)] = [
            (.flagsChanged, 56, Keys.control), (.flagsChanged, 59, []), (.keyUp, 49, []),
        ]
        for (order, releases) in [("space first", spaceFirst), ("space last", spaceLast)] {
            for resetBefore in [nil, 0, 1, 2] {
                let message = "\(order), reset before release \(resetBefore.map(String.init) ?? "-")"
                let keys = makeControlKeys()
                try pressChord(keys)
                XCTAssertFalse(try send(.keyDown, 53, Keys.both, to: keys.manager))
                for (index, release) in releases.enumerated() {
                    if index == resetBefore { keys.manager.resetActiveState() }
                    _ = try send(release.0, release.1, release.2, to: keys.manager)
                }
                XCTAssertEqual(keys.chord.startCount, 1, message)
                XCTAssertEqual(keys.controlOnly.startCount, 0, message)

                // Everything is released: Control alone works again.
                try tapControl(keys)
                XCTAssertEqual(keys.controlOnly.startCount, 1, message)
                try tapControl(keys)
                XCTAssertEqual(keys.controlOnly.stopCount, 1, message)
            }
        }
    }

    /// The modifiers may stay down for the next recording.
    func testChordWorksAgainWithModifiersHeldSinceEscape() throws {
        let keys = makeControlKeys()
        try pressChord(keys)
        XCTAssertFalse(try send(.keyDown, 53, ControlKeys.both, to: keys.manager))
        XCTAssertFalse(try send(.keyUp, 49, ControlKeys.both, to: keys.manager))
        keys.manager.resetActiveState()

        XCTAssertFalse(try send(.keyDown, 49, ControlKeys.both, to: keys.manager))
        XCTAssertFalse(try send(.keyUp, 49, ControlKeys.both, to: keys.manager))
        _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
        _ = try send(.flagsChanged, 59, to: keys.manager)
        XCTAssertEqual(keys.chord.startCount, 2)
        XCTAssertEqual(keys.chord.stopCount, 0)
        XCTAssertEqual(keys.controlOnly.startCount, 0)
    }

    /// Control held for a recording and cancelled does not start another one while
    /// it is still down. The timer would do that a quarter of a second later.
    func testHeldModifierShortcutDoesNotRestartAfterEscape() throws {
        let keys = makeControlKeys(controlStyle: .hold)
        _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(keys.controlOnly.startCount, 1)
        _ = try send(.keyDown, 53, ControlKeys.control, to: keys.manager)
        keys.manager.resetActiveState()
        // Shift comes and goes while Control stays down.
        _ = try send(.flagsChanged, 56, ControlKeys.both, to: keys.manager)
        _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(keys.controlOnly.startCount, 1)
        _ = try send(.flagsChanged, 59, to: keys.manager)

        _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(keys.controlOnly.startCount, 2)
        _ = try send(.flagsChanged, 59, to: keys.manager)
        XCTAssertEqual(keys.controlOnly.stopCount, 1)
    }

    /// Without Escape, or with Escape pressed on its own, nothing is held back.
    func testModifierShortcutsWithoutModifiersHeldAtEscape() throws {
        for pressesEscape in [false, true] {
            let keys = makeControlKeys()
            try pressChord(keys)
            XCTAssertFalse(try send(.keyUp, 49, ControlKeys.both, to: keys.manager))
            _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
            _ = try send(.flagsChanged, 59, to: keys.manager)
            XCTAssertEqual(keys.controlOnly.startCount, 0)
            if pressesEscape {
                XCTAssertFalse(try send(.keyDown, 53, to: keys.manager))
            } else {
                try pressChord(keys)
                XCTAssertFalse(try send(.keyUp, 49, ControlKeys.both, to: keys.manager))
                _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
                _ = try send(.flagsChanged, 59, to: keys.manager)
                XCTAssertEqual(keys.chord.stopCount, 1)
            }
            keys.manager.resetActiveState()

            try tapControl(keys)
            XCTAssertEqual(keys.controlOnly.startCount, 1)
            try tapControl(keys)
            XCTAssertEqual(keys.controlOnly.stopCount, 1)
            XCTAssertEqual(keys.chord.startCount, 1)
        }
    }

    /// The release can be missed while the system has switched the event tap off.
    func testMissedReleaseAfterEscapeDoesNotBlockTheNextTap() throws {
        let keys = makeControlKeys()
        try pressChord(keys)
        XCTAssertFalse(try send(.keyDown, 53, ControlKeys.both, to: keys.manager))
        keys.manager.recoverStuckHolds(currentFlags: [], isKeyDown: { _ in false })
        try tapControl(keys)
        XCTAssertEqual(keys.controlOnly.startCount, 1)
    }

    /// The same without Escape: the recording ends by itself while its shortcut is
    /// still held. Either it was refused at once, e.g. without an API key, or it
    /// ends a moment later.
    func testReleasingModifiersAfterTheRecordingEndedStartsNothing() throws {
        typealias Keys = ControlKeys
        let spaceFirst: [(CGEventType, CGKeyCode, CGEventFlags)] = [
            (.keyUp, 49, Keys.both), (.flagsChanged, 56, Keys.control), (.flagsChanged, 59, []),
        ]
        let spaceLast: [(CGEventType, CGKeyCode, CGEventFlags)] = [
            (.flagsChanged, 56, Keys.control), (.flagsChanged, 59, []), (.keyUp, 49, []),
        ]
        let controlFirst: [(CGEventType, CGKeyCode, CGEventFlags)] = [
            (.keyUp, 49, Keys.both), (.flagsChanged, 59, Keys.shift), (.flagsChanged, 56, []),
        ]
        for chordStyle in [ProcessingMode.HotkeyStyle.toggle, .hold] {
            for controlStyle in [ProcessingMode.HotkeyStyle.toggle, .doubleTap] {
                for (order, releases) in [("space first", spaceFirst), ("space last", spaceLast), ("control first", controlFirst)] {
                    // -1: refused while the shortcut is still being handled.
                    for resetBefore in -1...2 {
                        let message = "\(chordStyle) \(controlStyle), \(order), reset before release \(resetBefore)"
                        let keys = makeControlKeys(
                            controlStyle: controlStyle, chordStyle: chordStyle, refusesChord: resetBefore == -1
                        )
                        try pressChord(keys)
                        for (index, release) in releases.enumerated() {
                            if index == resetBefore { keys.manager.resetActiveState() }
                            _ = try send(release.0, release.1, release.2, to: keys.manager)
                        }
                        XCTAssertEqual(keys.chord.startCount, 1, message)
                        XCTAssertEqual(keys.controlOnly.startCount, 0, message)
                        XCTAssertFalse(keys.manager.hasPendingDoubleTap(for: keys.controlId), message)

                        // Everything is released: Control alone works again.
                        try tapControl(keys)
                        if controlStyle == .doubleTap { try tapControl(keys) }
                        XCTAssertEqual(keys.controlOnly.startCount, 1, message)
                    }
                }
            }
        }
    }

    /// Held for the recording and released one key at a time, with nothing said.
    /// Control held on for a while must not start its own hold shortcut either.
    func testHoldingOnAfterTheRecordingEndedStartsNothing() throws {
        for releaseAllKeys in [false, true] {
            let keys = makeControlKeys(controlStyle: .hold, chordStyle: .hold, releaseAllKeys: releaseAllKeys)
            try pressChord(keys)
            _ = try send(.keyUp, 49, ControlKeys.both, to: keys.manager)
            if !releaseAllKeys { XCTAssertEqual(keys.chord.stopCount, 1) }
            keys.manager.resetActiveState()
            _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
            keys.manager.resetActiveState()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            _ = try send(.flagsChanged, 59, to: keys.manager)
            XCTAssertEqual(keys.controlOnly.startCount, 0)
            XCTAssertEqual(keys.chord.startCount, 1)

            _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            XCTAssertEqual(keys.controlOnly.startCount, 1)
            _ = try send(.flagsChanged, 59, to: keys.manager)
            XCTAssertEqual(keys.controlOnly.stopCount, 1)
        }
    }

    /// A recording that ended normally does not get in the way of the next press,
    /// whether it is reset during the stop or later.
    func testNextPressWorksAfterARecordingEndedNormally() throws {
        for style in [ProcessingMode.HotkeyStyle.toggle, .hold, .doubleTap] {
            for resetsDuringStop in [false, true] {
                let message = "Control \(style) \(resetsDuringStop)"
                let keys = makeControlKeys(controlStyle: style, resetsOnStop: resetsDuringStop)
                for round in 1...3 {
                    for isStart in [true, false] {
                        switch style {
                        case .hold where isStart:
                            _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
                            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                        case .hold:
                            _ = try send(.flagsChanged, 59, to: keys.manager)
                        case .toggle:
                            try tapControl(keys)
                        case .doubleTap:
                            try tapControl(keys)
                            try tapControl(keys)
                        }
                    }
                    XCTAssertEqual(keys.controlOnly.startCount, round, message)
                    XCTAssertEqual(keys.controlOnly.stopCount, round, message)
                    keys.manager.resetActiveState()
                }
                XCTAssertEqual(keys.chord.startCount, 0, message)
            }
        }
        for style in [ProcessingMode.HotkeyStyle.toggle, .hold] {
            for resetsDuringStop in [false, true] {
                let message = "chord \(style) \(resetsDuringStop)"
                let keys = makeControlKeys(chordStyle: style, resetsOnStop: resetsDuringStop)
                for round in 1...3 {
                    for _ in 0..<(style == .hold ? 1 : 2) {
                        try pressChord(keys)
                        _ = try send(.keyUp, 49, ControlKeys.both, to: keys.manager)
                        _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
                        _ = try send(.flagsChanged, 59, to: keys.manager)
                    }
                    XCTAssertEqual(keys.chord.startCount, round, message)
                    XCTAssertEqual(keys.chord.stopCount, round, message)
                    XCTAssertEqual(keys.controlOnly.startCount, 0, message)
                    keys.manager.resetActiveState()
                }
            }
        }
    }

    /// After Escape the previous recording ends at any moment, which resets the
    /// manager. A modifier-only shortcut that is being pressed then still counts.
    func testModifierShortcutPressedWhileTheCancelledRecordingEndsStillStarts() throws {
        // Taps are 0.05 s down and 0.05 s up. The reset comes before event `reset`.
        let press = (ControlKeys.control, 0.05), release = (CGEventFlags(), 0.05)
        for (style, events) in [
            (ProcessingMode.HotkeyStyle.toggle, [press, release]), (.doubleTap, [press, release, press, release]),
        ] {
            for reset in 0...events.count {
                let message = "\(style), reset before event \(reset)"
                let keys = makeControlKeys(controlStyle: style)
                var time = 0.0
                keys.manager.now = { time }
                try pressChord(keys)
                XCTAssertFalse(try send(.keyDown, 53, ControlKeys.both, to: keys.manager))
                _ = try send(.keyUp, 49, ControlKeys.both, to: keys.manager)
                _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
                _ = try send(.flagsChanged, 59, to: keys.manager)
                for (index, (flags, wait)) in events.enumerated() {
                    if index == reset { keys.manager.resetActiveState() }
                    _ = try send(.flagsChanged, 59, flags, to: keys.manager)
                    time += wait
                }
                XCTAssertEqual(keys.controlOnly.startCount, 1, message)
                XCTAssertEqual(keys.controlOnly.stopCount, 0, message)
            }
        }
    }

    /// Held down, the shortcut starts once the short delay after the press is over.
    func testHeldModifierShortcutPressedWhileTheCancelledRecordingEndsStillStarts() throws {
        for releasesEarly in [false, true] {
            let keys = makeControlKeys(controlStyle: .hold)
            _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            keys.manager.resetActiveState()
            XCTAssertEqual(keys.controlOnly.startCount, 0)
            if releasesEarly { _ = try send(.flagsChanged, 59, to: keys.manager) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            XCTAssertEqual(keys.controlOnly.startCount, releasesEarly ? 0 : 1)
            if !releasesEarly { _ = try send(.flagsChanged, 59, to: keys.manager) }
            XCTAssertEqual(keys.controlOnly.stopCount, releasesEarly ? 0 : 1)
        }
    }

    /// While a recording started with a shortcut ends by itself, the key that was
    /// pressed to stop it does not start another one.
    func testModifierShortcutPressedToStopARecordingThatEndsStartsNothing() throws {
        for style in [ProcessingMode.HotkeyStyle.toggle, .doubleTap] {
            let keys = makeControlKeys(controlStyle: style)
            keys.manager.now = { 0 }
            let taps = style == .toggle ? 1 : 2
            for _ in 0..<taps { try tapControl(keys) }
            XCTAssertEqual(keys.controlOnly.startCount, 1)

            for _ in 1..<taps { try tapControl(keys) }
            _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
            keys.manager.resetActiveState()
            _ = try send(.flagsChanged, 59, to: keys.manager)
            XCTAssertEqual(keys.controlOnly.startCount, 1, "\(style)")
            XCTAssertEqual(keys.controlOnly.stopCount, 0, "\(style)")

            for _ in 0..<taps { try tapControl(keys) }
            XCTAssertEqual(keys.controlOnly.startCount, 2, "\(style)")
        }
    }

    /// The previous recording can end while the next shortcut is being pressed.
    func testShortcutBeingPressedWhileThePreviousRecordingEnds() throws {
        let keys = makeControlKeys()
        let controlShift = BindingCounters()
        let controlOnly = keys.controlOnly
        let bindings = [
            makeToggleBinding(keyCode: 59, counters: controlOnly),
            makeToggleBinding(keyCode: 56, modifiers: .maskControl, counters: controlShift),
        ]
        keys.manager.registerBindings(bindings)
        for (reset, keepsPress) in [({ keys.manager.resetActiveState() }, true), ({ keys.manager.registerBindings(bindings) }, false)] {
            controlShift.reset()
            _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
            reset()
            _ = try send(.flagsChanged, 56, ControlKeys.both, to: keys.manager)
            _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
            _ = try send(.flagsChanged, 59, to: keys.manager)
            XCTAssertEqual(controlShift.startCount, 1)
            XCTAssertEqual(controlOnly.startCount, 0)
            keys.manager.resetActiveState()

            // Shift is already down as well. New bindings forget the press.
            _ = try send(.flagsChanged, 59, ControlKeys.control, to: keys.manager)
            _ = try send(.flagsChanged, 56, ControlKeys.both, to: keys.manager)
            reset()
            _ = try send(.flagsChanged, 56, ControlKeys.control, to: keys.manager)
            _ = try send(.flagsChanged, 59, to: keys.manager)
            XCTAssertEqual(controlShift.startCount, keepsPress ? 2 : 1)
            XCTAssertEqual(controlOnly.startCount, 0)
            keys.manager.resetActiveState()
        }
    }

    /// Once a shortcut has fired, more modifiers do not make another one of it.
    func testAddingModifiersAfterTheRecordingEndedStartsNothing() throws {
        for pressesEscape in [false, true] {
            let (manager, chord, controlShift) = (makeManager(), BindingCounters(), BindingCounters())
            manager.onESCAbort = { true }
            manager.registerBindings([
                makeToggleBinding(keyCode: 49, modifiers: .maskControl, counters: chord),
                makeToggleBinding(keyCode: 56, modifiers: .maskControl, counters: controlShift),
            ])
            _ = try send(.flagsChanged, 59, ControlKeys.control, to: manager)
            XCTAssertFalse(try send(.keyDown, 49, ControlKeys.control, to: manager))
            if pressesEscape { XCTAssertFalse(try send(.keyDown, 53, ControlKeys.control, to: manager)) }
            manager.resetActiveState()
            _ = try send(.flagsChanged, 56, ControlKeys.both, to: manager)
            _ = try send(.flagsChanged, 56, ControlKeys.control, to: manager)
            _ = try send(.flagsChanged, 59, to: manager)
            XCTAssertEqual(chord.startCount, 1)
            XCTAssertEqual(controlShift.startCount, 0)
        }
    }

    /// Releases that no event reported do not swallow the next press.
    func testMissedReleaseAfterTheRecordingEndedDoesNotBlockTheNextTap() throws {
        for resetsBefore in [true, false] {
            let keys = makeControlKeys()
            try pressChord(keys)
            if resetsBefore { keys.manager.resetActiveState() }
            keys.manager.recoverStuckHolds(currentFlags: [], isKeyDown: { _ in false })
            keys.manager.resetActiveState()
            try tapControl(keys)
            XCTAssertEqual(keys.controlOnly.startCount, 1)
        }
    }

    /// Escape that the app has no use for goes on to the front app.
    func testUnusedEscapeIsPassedOn() throws {
        let manager = makeManager()
        manager.onESCAbort = { false }
        XCTAssertTrue(try send(.keyDown, 53, to: manager))
    }

    func testHoldSafetyTimerDoesNotRetainManager() {
        weak var retained: HotkeyManager?
        do {
            let manager = makeManager()
            retained = manager
            let binding = makeHoldBinding(counters: BindingCounters())
            manager.registerBindings([binding])
            manager.simulateBindingEvent(binding, pressed: true)
            XCTAssertTrue(manager.hasPendingSafetyTimer(for: binding.bindingId))
        }
        XCTAssertNil(retained)
    }

    // MARK: - Fixtures

    private func makeManager() -> HotkeyManager {
        let manager = HotkeyManager()
        manager.registerBindings([]) // initialize dictionaries + media key session
        return manager
    }

    func testKeyboardHotkeysPreferSessionTap() {
        XCTAssertEqual(
            HotkeyManager.tapLocationPriority.map(\.rawValue),
            [
                CGEventTapLocation.cgSessionEventTap.rawValue,
            ]
        )
    }

    private func makeHoldBinding(
        modeId: UUID = UUID(),
        keyCode: CGKeyCode = 42,
        modifiers: CGEventFlags = [],
        counters: BindingCounters
    ) -> ModeBinding {
        ModeBinding(
            bindingId: UUID(),
            modeId: modeId,
            keyCode: keyCode,
            modifiers: modifiers,
            style: .hold,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
    }

    private func makeToggleBinding(
        modeId: UUID = UUID(),
        keyCode: CGKeyCode = 43,
        modifiers: CGEventFlags = [],
        counters: BindingCounters
    ) -> ModeBinding {
        ModeBinding(
            bindingId: UUID(),
            modeId: modeId,
            keyCode: keyCode,
            modifiers: modifiers,
            style: .toggle,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
    }

    private func makeFnBinding(
        style: ProcessingMode.HotkeyStyle,
        modeId: UUID = UUID(),
        counters: BindingCounters
    ) -> ModeBinding {
        ModeBinding(
            bindingId: UUID(),
            modeId: modeId,
            keyCode: 63,
            modifiers: [],
            style: style,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
    }

    private func makeFnShiftBinding(
        modeId: UUID = UUID(),
        counters: BindingCounters
    ) -> ModeBinding {
        ModeBinding(
            bindingId: UUID(),
            modeId: modeId,
            keyCode: 56,
            modifiers: .maskSecondaryFn,
            style: .toggle,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
    }

    // MARK: - Suite 1: Non-Modifier Stop Paths & Ghost Hold Prevention

    /// Direct stop path: hold press → stopActiveRecording.
    func testStopActiveRecordingClearsHoldStateAndSafetyTimer() {
        let manager = makeManager()
        let counters = BindingCounters()
        let binding = makeHoldBinding(counters: counters)

        manager.registerBindings([binding])
        manager.simulateBindingEvent(binding, pressed: true)

        XCTAssertTrue(manager.isHoldActive(for: binding.bindingId))
        XCTAssertTrue(manager.isActiveRecordingBinding(binding.bindingId))
        XCTAssertTrue(manager.hasPendingSafetyTimer(for: binding.bindingId))
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertEqual(counters.stopCount, 0)

        manager.simulateStopActiveRecording()

        XCTAssertFalse(manager.isHoldActive(for: binding.bindingId))
        XCTAssertFalse(manager.isActiveRecordingBinding(binding.bindingId))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: binding.bindingId))
        XCTAssertEqual(counters.stopCount, 1, "onStop must be called exactly once")
    }

    /// Path 1: hold recording → same-mode second toggle press.
    func testHoldRecording_sameModeSecondTogglePressStopsWithoutGhostHold() {
        let manager = makeManager()
        let counters = BindingCounters()
        let modeId = UUID()
        let hold = makeHoldBinding(modeId: modeId, keyCode: 42, counters: counters)
        let toggle = makeToggleBinding(modeId: modeId, keyCode: 43, counters: counters)

        manager.registerBindings([hold, toggle])
        manager.simulateBindingEvent(hold, pressed: true)

        XCTAssertEqual(counters.startCount, 1)
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertTrue(manager.isHoldActive(for: hold.bindingId))
        XCTAssertTrue(manager.hasPendingSafetyTimer(for: hold.bindingId))

        manager.simulateBindingEvent(toggle, pressed: true)

        XCTAssertFalse(manager.isHoldActive(for: hold.bindingId),
                       "same-mode second binding must clear the hold binding's holdState")
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: hold.bindingId),
                       "same-mode second binding must cancel the hold binding's safety timer")
        XCTAssertFalse(manager.isActiveRecordingBinding(hold.bindingId))
        XCTAssertEqual(counters.startCount, 1, "second binding in same mode must not start a new recording")
        XCTAssertEqual(counters.stopCount, 1, "onStop must fire exactly once for the hold recording")
    }

    /// Path 2: hold recording (mode A) → cross-mode toggle press (mode B).
    func testHoldRecording_crossModeToggleFinishesOnceAndClearsState() {
        let manager = makeManager()
        let counters = BindingCounters()
        let modeA = UUID()
        let modeB = UUID()
        let holdA = makeHoldBinding(modeId: modeA, keyCode: 42, counters: counters)
        let toggleB = makeToggleBinding(modeId: modeB, keyCode: 43, counters: counters)

        var crossModeFinishes: [UUID] = []
        manager.onCrossModeFinish = { crossModeFinishes.append($0) }

        manager.registerBindings([holdA, toggleB])
        manager.simulateBindingEvent(holdA, pressed: true)

        XCTAssertTrue(manager.isHoldActive(for: holdA.bindingId))
        XCTAssertTrue(manager.hasPendingSafetyTimer(for: holdA.bindingId))

        manager.simulateBindingEvent(toggleB, pressed: true)

        XCTAssertFalse(manager.isHoldActive(for: holdA.bindingId))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: holdA.bindingId))
        XCTAssertFalse(manager.isActiveRecordingBinding(holdA.bindingId))
        XCTAssertFalse(manager.isActiveRecordingBinding(toggleB.bindingId))
        XCTAssertEqual(crossModeFinishes, [modeB])
        XCTAssertEqual(counters.stopCount, 0)
    }

    /// Path 3: hold recording (mode A) → cross-mode hold press (mode B).
    func testHoldRecording_crossModeHoldClearsFormerHold() {
        let manager = makeManager()
        let counters = BindingCounters()
        let modeA = UUID()
        let modeB = UUID()
        let holdA = makeHoldBinding(modeId: modeA, keyCode: 42, counters: counters)
        let holdB = makeHoldBinding(modeId: modeB, keyCode: 43, counters: counters)

        var crossModeFinishes: [UUID] = []
        manager.onCrossModeFinish = { crossModeFinishes.append($0) }

        manager.registerBindings([holdA, holdB])
        manager.simulateBindingEvent(holdA, pressed: true)

        XCTAssertTrue(manager.isHoldActive(for: holdA.bindingId))
        XCTAssertTrue(manager.hasPendingSafetyTimer(for: holdA.bindingId))

        manager.simulateBindingEvent(holdB, pressed: true)

        XCTAssertFalse(manager.isHoldActive(for: holdA.bindingId))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: holdA.bindingId))
        XCTAssertFalse(manager.isHoldActive(for: holdB.bindingId))
        XCTAssertEqual(crossModeFinishes, [modeB])
        XCTAssertEqual(counters.stopCount, 0)
    }

    /// Normal hold release clears state and fires onStop exactly once.
    func testHoldReleaseClearsStateAndStopsOnce() {
        let manager = makeManager()
        let counters = BindingCounters()
        let binding = makeHoldBinding(counters: counters)

        manager.registerBindings([binding])
        manager.simulateBindingEvent(binding, pressed: true)

        XCTAssertTrue(manager.isHoldActive(for: binding.bindingId))
        XCTAssertTrue(manager.hasPendingSafetyTimer(for: binding.bindingId))

        manager.simulateBindingEvent(binding, pressed: false)

        XCTAssertFalse(manager.isHoldActive(for: binding.bindingId))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: binding.bindingId))
        XCTAssertFalse(manager.isActiveRecordingBinding(binding.bindingId))
        XCTAssertEqual(counters.stopCount, 1, "onStop must be called exactly once on release")
    }

    /// Cross mode stop while in revise recording.
    func testCrossModeStopWhileInReviseRecording() {
        let manager = makeManager()
        let reviseCounters = BindingCounters()
        let modeCounters = BindingCounters()

        let reviseBinding = ModeBinding(
            bindingId: UUID(),
            owner: .globalAction(.revise),
            keyCode: 15,
            modifiers: [.maskSecondaryFn],
            style: .toggle,
            onStart: { reviseCounters.recordStart() },
            onStop: { reviseCounters.recordStop() },
            onAbort: { reviseCounters.recordAbort() }
        )

        let modeBinding = ModeBinding(
            bindingId: UUID(),
            owner: .mode(UUID()),
            keyCode: 42,
            modifiers: [],
            style: .toggle,
            onStart: { modeCounters.recordStart() },
            onStop: { modeCounters.recordStop() },
            onAbort: { modeCounters.recordAbort() }
        )

        manager.registerBindings([reviseBinding, modeBinding])

        // Enter Revise via regular binding press
        manager.simulateBindingEvent(reviseBinding, pressed: true)
        manager.simulateBindingEvent(reviseBinding, pressed: false)
        XCTAssertEqual(reviseCounters.startCount, 1)
        XCTAssertEqual(reviseCounters.stopCount, 0)
        XCTAssertTrue(manager.isActiveRecordingBinding(reviseBinding.bindingId))

        // Press standard mode hotkey -> exits revise recording
        manager.simulateBindingEvent(modeBinding, pressed: true)
        manager.simulateBindingEvent(modeBinding, pressed: false)

        XCTAssertEqual(reviseCounters.stopCount, 1)
        XCTAssertFalse(manager.isActiveRecordingBinding(reviseBinding.bindingId))
    }

    func testPasteLastResultRunsOncePerPressWithoutOwningRecording() {
        let manager = makeManager()
        let paste = BindingCounters()
        let voice = BindingCounters()
        let shortcut = ModeBinding(
            bindingId: UUID(), owner: .globalAction(.pasteLastResult), keyCode: 9,
            modifiers: [.maskAlternate], style: .toggle,
            onStart: { paste.recordStart() }, onStop: { paste.recordStop() }
        )
        let voiceShortcut = makeToggleBinding(modeId: UUID(), counters: voice)
        manager.registerBindings([voiceShortcut, shortcut])
        defer { manager.resetActiveState() }
        for _ in 0..<2 {
            manager.simulateBindingEvent(shortcut, pressed: true)
            manager.simulateBindingEvent(shortcut, pressed: false)
        }
        XCTAssertEqual(paste.startCount, 2)
        XCTAssertEqual(paste.stopCount, 0)
        XCTAssertFalse(manager.isActiveRecordingBinding(shortcut.bindingId))

        manager.simulateBindingEvent(voiceShortcut, pressed: true)
        manager.simulateBindingEvent(shortcut, pressed: true)
        manager.simulateBindingEvent(shortcut, pressed: false)
        XCTAssertEqual(paste.startCount, 2)
        XCTAssertEqual(voice.abortCount, 0)
        XCTAssertTrue(manager.isActiveRecordingBinding(voiceShortcut.bindingId))
    }

    // MARK: - Suite 2: Standalone Modifier Hotkey State Machine (Issue #243 / MSOR-7 Scenarios 1-13)

    /// Scenario 1: Toggle Left Command + 'M' Key Contamination.
    /// Cmd down -> candidate -> 'M' down -> disqualified -> Cmd up -> no callbacks; clean tap afterwards commits.
    func testScenario1_ToggleLeftCommand_MChordDisqualifiesAndDoesNotTriggerOnRelease() {
        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .toggle,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdBinding])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Press Left Command down -> candidate armed
        let swallowedCmd = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertTrue(swallowedCmd)
        XCTAssertEqual(counters.startCount, 0, "Toggle candidate must not start on key down")
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertEqual(counters.abortCount, 0)

        // 2. Press regular non-modifier key 'M' (keyCode 46) -> disqualifies modifier gesture
        manager.simulateRegularKeyDown(keyCode: 46)
        XCTAssertEqual(counters.startCount, 0)
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertEqual(counters.abortCount, 0)

        // 3. Release Left Command -> clean release is suppressed due to disqualification
        let swallowedRelease = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertFalse(swallowedRelease)
        XCTAssertEqual(counters.startCount, 0, "Disqualified toggle must not commit on release")
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertEqual(counters.abortCount, 0)
        XCTAssertFalse(manager.isActiveRecordingBinding(leftCmdBinding.bindingId))

        // 4. Subsequent clean Left Command tap (Cmd down -> Cmd up) commits normally
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertEqual(counters.startCount, 0)
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.startCount, 1, "Clean tap after release must commit")
        XCTAssertTrue(manager.isActiveRecordingBinding(leftCmdBinding.bindingId))
    }

    /// Scenario 2: Hold Left Command + 'M' Key Contamination Before 250ms Delay.
    /// Cancels candidate timer without any callbacks.
    func testScenario2_HoldLeftCommand_MChordBeforeClassificationDelayCancelsTimerWithoutCallbacks() {
        let defaults = UserDefaults.standard
        let key = HotkeyManager.modifierPrefixTriggerDelayKey
        let priorValue = defaults.object(forKey: key)
        defaults.set(0.05, forKey: key)
        defer {
            if let priorValue { defaults.set(priorValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .hold,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdHold])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Press Left Command down -> candidate armed, timer running
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertTrue(manager.hasPendingCandidateTimer())
        XCTAssertEqual(counters.startCount, 0)

        // 2. Press 'M' down before delay expires -> cancels timer and sets disqualified
        manager.simulateRegularKeyDown(keyCode: 46)
        XCTAssertFalse(manager.hasPendingCandidateTimer())
        XCTAssertEqual(counters.startCount, 0)
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertEqual(counters.abortCount, 0)

        // 3. Wait past stale timer deadline
        let delayExp = expectation(description: "stale timer deadline")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { delayExp.fulfill() }
        wait(for: [delayExp], timeout: 0.5)

        XCTAssertEqual(counters.startCount, 0, "Cancelled timer must never fire")
        XCTAssertEqual(counters.abortCount, 0)

        // 4. Release Left Command
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.stopCount, 0)
    }

    /// Scenario 3: Hold Left Command + 'M' Key Contamination After Activation (Active Hold Abort).
    /// Invokes onAbort without normal stop, clearing recording and safety timer.
    func testScenario3_HoldLeftCommand_MChordAfterActivationInvokesAbortWithoutStopFeedback() {
        let defaults = UserDefaults.standard
        let key = HotkeyManager.modifierPrefixTriggerDelayKey
        let priorValue = defaults.object(forKey: key)
        defaults.set(0.02, forKey: key)
        defer {
            if let priorValue { defaults.set(priorValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .hold,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdHold])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Press Left Command down -> wait for activation
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        let delayExp = expectation(description: "hold delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { delayExp.fulfill() }
        wait(for: [delayExp], timeout: 0.5)

        XCTAssertEqual(counters.startCount, 1, "Hold should become active after delay")
        XCTAssertTrue(manager.isHoldActive(for: leftCmdHold.bindingId))
        XCTAssertTrue(manager.isActiveRecordingBinding(leftCmdHold.bindingId))
        XCTAssertTrue(manager.hasPendingSafetyTimer(for: leftCmdHold.bindingId))

        // 2. Press 'M' down while active -> triggers abort
        manager.simulateRegularKeyDown(keyCode: 46)
        XCTAssertEqual(counters.abortCount, 1, "Chord contamination on active hold must invoke onAbort")
        XCTAssertEqual(counters.stopCount, 0, "Must not invoke normal onStop on abort")
        XCTAssertFalse(manager.isHoldActive(for: leftCmdHold.bindingId))
        XCTAssertFalse(manager.isActiveRecordingBinding(leftCmdHold.bindingId))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: leftCmdHold.bindingId))

        // 3. Release Left Command -> clean release does not trigger duplicate stop
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.stopCount, 0, "Release after abort must not fire onStop")
        XCTAssertEqual(counters.abortCount, 1)
    }

    /// Scenario 4: Clean Left / Right Toggle Taps Commit on Exact Combo Reduction.
    func testScenario4_CleanLeftAndRightToggleTapsCommitOnExactComboReduction() {
        let manager = makeManager()
        let leftCounters = BindingCounters()
        let rightCounters = BindingCounters()

        let leftCmdBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .toggle,
            onStart: { leftCounters.recordStart() },
            onStop: { leftCounters.recordStop() },
            onAbort: { leftCounters.recordAbort() }
        )
        let rightCmdBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 54, // Right Command
            modifiers: [],
            style: .toggle,
            onStart: { rightCounters.recordStart() },
            onStop: { rightCounters.recordStop() },
            onAbort: { rightCounters.recordAbort() }
        )
        manager.registerBindings([leftCmdBinding, rightCmdBinding])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue
        let rightCmdRaw = ModeBinding.deviceRightCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Left Command tap (toggle on)
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertEqual(leftCounters.startCount, 0)
        let swallowedLeftStart = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertTrue(swallowedLeftStart, "A modifier release that dispatches a hotkey must be swallowed")
        XCTAssertEqual(leftCounters.startCount, 1)
        XCTAssertTrue(manager.isActiveRecordingBinding(leftCmdBinding.bindingId))

        // 2. Left Command tap (toggle off)
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        let swallowedLeftStop = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertTrue(swallowedLeftStop, "The stop release must not reach the target application")
        XCTAssertEqual(leftCounters.stopCount, 1)
        XCTAssertFalse(manager.isActiveRecordingBinding(leftCmdBinding.bindingId))

        // 3. Right Command tap (toggle on)
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: rightCmdRaw, keyCode: 54)
        XCTAssertEqual(rightCounters.startCount, 0)
        let swallowedRightStart = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 54)
        XCTAssertTrue(swallowedRightStart)
        XCTAssertEqual(rightCounters.startCount, 1)
        XCTAssertTrue(manager.isActiveRecordingBinding(rightCmdBinding.bindingId))

        // 4. Right Command tap (toggle off)
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: rightCmdRaw, keyCode: 54)
        let swallowedRightStop = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 54)
        XCTAssertTrue(swallowedRightStop)
        XCTAssertEqual(rightCounters.stopCount, 1)
        XCTAssertFalse(manager.isActiveRecordingBinding(rightCmdBinding.bindingId))
    }

    /// Scenario 5: Clean Hold Past Delay Starts and Stops Normally on Reduction.
    func testScenario5_CleanHoldPastDelayStartsAndStopsNormallyOnReduction() {
        let defaults = UserDefaults.standard
        let key = HotkeyManager.modifierPrefixTriggerDelayKey
        let priorValue = defaults.object(forKey: key)
        defaults.set(0.02, forKey: key)
        defer {
            if let priorValue { defaults.set(priorValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .hold,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdHold])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Hold Left Command down past delay
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        let delayExp = expectation(description: "hold delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { delayExp.fulfill() }
        wait(for: [delayExp], timeout: 0.5)

        XCTAssertEqual(counters.startCount, 1)
        XCTAssertTrue(manager.isHoldActive(for: leftCmdHold.bindingId))

        // 2. Release Left Command -> clean stop
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.stopCount, 1)
        XCTAssertEqual(counters.abortCount, 0)
        XCTAssertFalse(manager.isHoldActive(for: leftCmdHold.bindingId))
    }

    /// Scenario 6: Multi-Modifier Step-Down Release: Toggle `Ctrl + Shift -> Ctrl -> empty`.
    /// Commits once at first transition and suppresses Ctrl-only prefix.
    func testScenario6_MultiModifierStepDown_ToggleCtrlShift_CommitsOnceAtFirstTransitionAndSuppressesPrefix() {
        let manager = makeManager()
        let ctrlCounters = BindingCounters()
        let ctrlShiftCounters = BindingCounters()

        let ctrlBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 59, // Left Control
            modifiers: [],
            style: .toggle,
            onStart: { ctrlCounters.recordStart() },
            onStop: { ctrlCounters.recordStop() },
            onAbort: { ctrlCounters.recordAbort() }
        )
        let ctrlShiftBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 56, // Left Shift
            modifiers: [.maskControl],
            style: .toggle,
            onStart: { ctrlShiftCounters.recordStart() },
            onStop: { ctrlShiftCounters.recordStop() },
            onAbort: { ctrlShiftCounters.recordAbort() }
        )
        manager.registerBindings([ctrlBinding, ctrlShiftBinding])

        let ctrlRaw = ModeBinding.deviceLeftControlMask | CGEventFlags.maskControl.rawValue
        let comboRaw = ModeBinding.deviceLeftControlMask | ModeBinding.deviceLeftShiftMask | CGEventFlags.maskControl.rawValue | CGEventFlags.maskShift.rawValue

        // 1. Press Control down -> Ctrl candidate
        _ = manager.simulateModifierFlags(.maskControl, rawFlags: ctrlRaw, keyCode: 59)
        XCTAssertEqual(ctrlCounters.startCount, 0)

        // 2. Press Shift down -> builds to Ctrl+Shift candidate
        _ = manager.simulateModifierFlags([.maskControl, .maskShift], rawFlags: comboRaw, keyCode: 56)
        XCTAssertEqual(ctrlShiftCounters.startCount, 0)
        XCTAssertEqual(ctrlCounters.startCount, 0)

        // 3. Release Shift (step-down to Ctrl) -> commits Ctrl+Shift toggle, enters settling
        _ = manager.simulateModifierFlags(.maskControl, rawFlags: ctrlRaw, keyCode: 56)
        XCTAssertEqual(ctrlShiftCounters.startCount, 1, "Ctrl+Shift toggle must commit on first step-down reduction")
        XCTAssertEqual(ctrlCounters.startCount, 0, "Ctrl binding must be suppressed during settling")

        // 4. Release Control (step-down to empty) -> resets to idle
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 59)
        XCTAssertEqual(ctrlCounters.startCount, 0, "Releasing remaining modifier must not trigger Ctrl binding")
        XCTAssertEqual(ctrlShiftCounters.startCount, 1)
    }

    /// Scenario 7: Multi-Modifier Step-Down Release: Hold `Ctrl + Shift -> Ctrl -> empty`.
    /// Stops once at first transition and leaves no ghost hold state.
    func testScenario7_MultiModifierStepDown_HoldCtrlShift_StopsOnceAtFirstTransitionAndLeavesNoGhostState() {
        let defaults = UserDefaults.standard
        let key = HotkeyManager.modifierPrefixTriggerDelayKey
        let priorValue = defaults.object(forKey: key)
        defaults.set(0.02, forKey: key)
        defer {
            if let priorValue { defaults.set(priorValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let manager = makeManager()
        let ctrlCounters = BindingCounters()
        let ctrlShiftCounters = BindingCounters()

        let ctrlHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 59, // Left Control
            modifiers: [],
            style: .hold,
            onStart: { ctrlCounters.recordStart() },
            onStop: { ctrlCounters.recordStop() },
            onAbort: { ctrlCounters.recordAbort() }
        )
        let ctrlShiftHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 56, // Left Shift
            modifiers: [.maskControl],
            style: .hold,
            onStart: { ctrlShiftCounters.recordStart() },
            onStop: { ctrlShiftCounters.recordStop() },
            onAbort: { ctrlShiftCounters.recordAbort() }
        )
        manager.registerBindings([ctrlHold, ctrlShiftHold])

        let ctrlRaw = ModeBinding.deviceLeftControlMask | CGEventFlags.maskControl.rawValue
        let comboRaw = ModeBinding.deviceLeftControlMask | ModeBinding.deviceLeftShiftMask | CGEventFlags.maskControl.rawValue | CGEventFlags.maskShift.rawValue

        // 1. Press Control then Shift down -> combo candidate
        _ = manager.simulateModifierFlags(.maskControl, rawFlags: ctrlRaw, keyCode: 59)
        _ = manager.simulateModifierFlags([.maskControl, .maskShift], rawFlags: comboRaw, keyCode: 56)

        // Wait for classification delay to start Ctrl+Shift hold
        let delayExp = expectation(description: "combo hold delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { delayExp.fulfill() }
        wait(for: [delayExp], timeout: 0.5)

        XCTAssertEqual(ctrlShiftCounters.startCount, 1)
        XCTAssertEqual(ctrlCounters.startCount, 0)
        XCTAssertTrue(manager.isHoldActive(for: ctrlShiftHold.bindingId))

        // 2. Release Shift (step-down to Ctrl) -> clean stop for Ctrl+Shift hold, enters settling
        _ = manager.simulateModifierFlags(.maskControl, rawFlags: ctrlRaw, keyCode: 56)
        XCTAssertEqual(ctrlShiftCounters.stopCount, 1)
        XCTAssertEqual(ctrlShiftCounters.abortCount, 0)
        XCTAssertFalse(manager.isHoldActive(for: ctrlShiftHold.bindingId))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: ctrlShiftHold.bindingId))
        XCTAssertEqual(ctrlCounters.startCount, 0)

        // 3. Release Control (step-down to empty) -> resets settling to idle
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 59)
        XCTAssertEqual(ctrlCounters.startCount, 0)
        XCTAssertEqual(ctrlCounters.stopCount, 0)
        XCTAssertFalse(manager.isHoldActive(for: ctrlHold.bindingId))
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: ctrlHold.bindingId))
    }

    /// Scenario 8: Larger combo reached in either modifier order produces the same candidate.
    func testScenario8_LargerComboFormedInEitherOrderProducesSameCandidate() {
        let manager = makeManager()
        let counters = BindingCounters()
        let fnLeftShiftBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 56, // Left Shift
            modifiers: [.maskSecondaryFn],
            style: .toggle,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([fnLeftShiftBinding])

        let fnFlags: CGEventFlags = [.maskSecondaryFn]
        let fnRaw: UInt64 = CGEventFlags.maskSecondaryFn.rawValue
        let leftShiftFlags: CGEventFlags = [.maskShift]
        let leftShiftRaw: UInt64 = ModeBinding.deviceLeftShiftMask | CGEventFlags.maskShift.rawValue
        let comboFlags: CGEventFlags = [.maskSecondaryFn, .maskShift]
        let comboRaw: UInt64 = ModeBinding.deviceLeftShiftMask | CGEventFlags.maskShift.rawValue | CGEventFlags.maskSecondaryFn.rawValue

        // Order 1: Fn down (63), then Left Shift down (56) -> combo candidate -> clean release to []
        _ = manager.simulateModifierFlags(fnFlags, rawFlags: fnRaw, keyCode: 63)
        _ = manager.simulateModifierFlags(comboFlags, rawFlags: comboRaw, keyCode: 56)
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 56)
        XCTAssertEqual(counters.startCount, 1)

        manager.resetActiveState()
        counters.reset()

        // Order 2: Left Shift down (56), then Fn down (63) -> combo candidate -> clean release to []
        _ = manager.simulateModifierFlags(leftShiftFlags, rawFlags: leftShiftRaw, keyCode: 56)
        _ = manager.simulateModifierFlags(comboFlags, rawFlags: comboRaw, keyCode: 63)
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 63)
        XCTAssertEqual(counters.startCount, 1)
    }

    /// Scenario 9: Releasing a larger unowned combo through a registered smaller combo never arms it.
    func testScenario9_ReleasingLargerUnownedComboThroughRegisteredSmallerComboNeverArmsIt() {
        let manager = makeManager()
        let ctrlCounters = BindingCounters()

        let ctrlBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 59, // Left Control
            modifiers: [],
            style: .toggle,
            onStart: { ctrlCounters.recordStart() },
            onStop: { ctrlCounters.recordStop() },
            onAbort: { ctrlCounters.recordAbort() }
        )
        manager.registerBindings([ctrlBinding])

        let ctrlRaw = ModeBinding.deviceLeftControlMask | CGEventFlags.maskControl.rawValue
        let comboRaw = ModeBinding.deviceLeftControlMask | ModeBinding.deviceLeftShiftMask | CGEventFlags.maskControl.rawValue | CGEventFlags.maskShift.rawValue

        // 1. Press unowned combo Ctrl + Shift directly
        _ = manager.simulateModifierFlags([.maskControl, .maskShift], rawFlags: comboRaw, keyCode: 56)
        XCTAssertEqual(ctrlCounters.startCount, 0)

        // 2. Release Shift (Ctrl + Shift -> Ctrl) -> step-down transient
        _ = manager.simulateModifierFlags(.maskControl, rawFlags: ctrlRaw, keyCode: 56)
        XCTAssertEqual(ctrlCounters.startCount, 0, "Step-down from unowned combo must not arm Ctrl binding")

        // 3. Release Control (Ctrl -> empty)
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 59)
        XCTAssertEqual(ctrlCounters.startCount, 0)
    }

    /// Scenario 10: Regular key-up and later modifier changes do not re-arm a disqualified gesture;
    /// complete release followed by a new press does.
    func testScenario10_DisqualifiedStatePersistsUntilAllModifiersReleased() {
        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .toggle,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdBinding])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue
        let cmdShiftRaw = ModeBinding.deviceLeftCommandMask | ModeBinding.deviceLeftShiftMask | CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue

        // 1. Cmd down -> 'M' down -> disqualified
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        manager.simulateRegularKeyDown(keyCode: 46)

        // 2. Press Shift down while disqualified (Cmd + Shift) -> still disqualified
        _ = manager.simulateModifierFlags([.maskCommand, .maskShift], rawFlags: cmdShiftRaw, keyCode: 56)
        XCTAssertEqual(counters.startCount, 0)

        // 3. Release Shift (back to Cmd) -> still disqualified
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 56)
        XCTAssertEqual(counters.startCount, 0)

        // 4. Release Cmd (flags become empty) -> resets to idle
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.startCount, 0)

        // 5. New clean tap now commits
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.startCount, 1)
    }

    /// Scenario 11: Toggle candidates have no classification timer; waiting beyond delay causes no callback.
    func testScenario11_ToggleCandidateHasNoClassificationTimer() {
        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .toggle,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdBinding])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Press Cmd down
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertFalse(manager.hasPendingCandidateTimer(), "Toggle candidate must not schedule a classification timer")

        // 2. Wait 0.05s
        let waitExp = expectation(description: "wait while holding toggle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { waitExp.fulfill() }
        wait(for: [waitExp], timeout: 0.5)

        XCTAssertEqual(counters.startCount, 0, "Toggle candidate must not commit while modifier is held")

        // 3. Release Cmd -> clean release commit
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.startCount, 1)
    }

    /// Scenario 12: Raw-device-mask and key-code-fallback inputs both preserve side matching.
    func testScenario12_RawDeviceMaskAndKeyCodeFallbackBothPreserveSideMatching() {
        let manager = makeManager()
        let leftCounters = BindingCounters()
        let rightCounters = BindingCounters()

        let leftCmdBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .toggle,
            onStart: { leftCounters.recordStart() },
            onStop: { leftCounters.recordStop() },
            onAbort: { leftCounters.recordAbort() }
        )
        let rightCmdBinding = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 54, // Right Command
            modifiers: [],
            style: .toggle,
            onStart: { rightCounters.recordStart() },
            onStop: { rightCounters.recordStop() },
            onAbort: { rightCounters.recordAbort() }
        )
        manager.registerBindings([leftCmdBinding, rightCmdBinding])

        // Path A: Raw flags mask
        let leftRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftRaw, keyCode: 55)
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(leftCounters.startCount, 1)
        XCTAssertEqual(rightCounters.startCount, 0)

        manager.resetActiveState()

        // Path B: Key-code fallback (rawFlags = 0)
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: 0, keyCode: 54)
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 54)
        XCTAssertEqual(rightCounters.startCount, 1)
        XCTAssertEqual(leftCounters.startCount, 1)
    }

    /// Scenario 13: Edge Case Resets, Autorepeat, and Disqualified Stuck Hold Recovery.
    func testScenario13_EdgeCaseResetsAutorepeatAndStuckHoldRecovery() {
        let defaults = UserDefaults.standard
        let key = HotkeyManager.modifierPrefixTriggerDelayKey
        let priorValue = defaults.object(forKey: key)
        defaults.set(0.02, forKey: key)
        defer {
            if let priorValue { defaults.set(priorValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .hold,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdHold])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // Autorepeat regular key ignored by reducer
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        manager.simulateRegularKeyDown(keyCode: 46, isRepeat: true)
        XCTAssertTrue(manager.hasPendingCandidateTimer(), "Autorepeat regular key must not disqualify")

        // Wait for hold to activate
        let delayExp = expectation(description: "hold delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { delayExp.fulfill() }
        wait(for: [delayExp], timeout: 0.5)
        XCTAssertEqual(counters.startCount, 1)

        // Disqualify with non-repeat regular key
        manager.simulateRegularKeyDown(keyCode: 46, isRepeat: false)
        XCTAssertEqual(counters.abortCount, 1)

        // Reset active state
        manager.resetActiveState()
        XCTAssertFalse(manager.isHoldActive(for: leftCmdHold.bindingId))
        XCTAssertFalse(manager.hasPendingCandidateTimer())
        XCTAssertFalse(manager.hasPendingSafetyTimer(for: leftCmdHold.bindingId))
    }

    // MARK: - Suite 3: App/Session Abort & SoundFeedback Cancellation Tests

    func testSoundFeedbackCancelActiveFeedbackDoesNotCrash() {
        SoundFeedback.cancelActiveFeedback()
    }

    func testReviseCoordinatorCancelActiveTransaction() async {
        await ReviseCoordinator.shared.cancelActiveTransaction()
    }

    @MainActor
    func testAppStateCancelSetsBarPhaseToHidden() {
        let appState = AppState()
        appState.startRecording()
        XCTAssertEqual(appState.barPhase, .preparing)

        appState.cancel()
        XCTAssertEqual(appState.barPhase, .hidden)
    }

    /// Scenario 14: Redundant flagsChanged and Caps Lock during active hold preserves hold state.
    func testScenario14_RedundantFlagsChangedAndCapsLockDuringActiveHoldPreservesHold() {
        let defaults = UserDefaults.standard
        let key = HotkeyManager.modifierPrefixTriggerDelayKey
        let priorValue = defaults.object(forKey: key)
        defaults.set(0.02, forKey: key)
        defer {
            if let priorValue { defaults.set(priorValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .hold,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdHold])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Press Left Command
        let swallowedPress = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertTrue(swallowedPress)

        // 2. Wait for hold classification timer to fire and activate hold
        let delayExp = expectation(description: "hold delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { delayExp.fulfill() }
        wait(for: [delayExp], timeout: 0.5)
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertTrue(manager.isHoldActive(for: leftCmdHold.bindingId))

        // 3. Send Caps Lock flagsChanged event (flags include maskAlphaShift)
        let capsFlags: CGEventFlags = [.maskCommand, .maskAlphaShift]
        let swallowedCaps = manager.simulateModifierFlags(capsFlags, rawFlags: leftCmdRaw, keyCode: 57)
        XCTAssertTrue(swallowedCaps)
        XCTAssertTrue(manager.isHoldActive(for: leftCmdHold.bindingId), "Hold must remain active across Caps Lock event")
        XCTAssertEqual(counters.stopCount, 0, "No premature stop callback should occur on Caps Lock")
        XCTAssertEqual(counters.startCount, 1)

        // 4. Send redundant same-key flagsChanged event
        let swallowedRedundant = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertTrue(swallowedRedundant)
        XCTAssertTrue(manager.isHoldActive(for: leftCmdHold.bindingId), "Hold must remain active across redundant flagsChanged")
        XCTAssertEqual(counters.stopCount, 0)

        // 5. Clean release of Left Command stops the hold cleanly
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.stopCount, 1)
        XCTAssertFalse(manager.isHoldActive(for: leftCmdHold.bindingId))
    }

    /// Scenario 15: Redundant flagsChanged and Caps Lock during toggle candidate preserves candidate.
    func testScenario15_RedundantFlagsChangedAndCapsLockDuringToggleCandidatePreservesCandidate() {
        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdToggle = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .toggle,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdToggle])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Press Left Command (arms toggle candidate)
        let swallowedPress = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertTrue(swallowedPress)
        XCTAssertEqual(counters.startCount, 0)

        // 2. Send Caps Lock flagsChanged event
        let capsFlags: CGEventFlags = [.maskCommand, .maskAlphaShift]
        let swallowedCaps = manager.simulateModifierFlags(capsFlags, rawFlags: leftCmdRaw, keyCode: 57)
        XCTAssertTrue(swallowedCaps)
        XCTAssertEqual(counters.startCount, 0, "Toggle should not commit prematurely on Caps Lock")

        // 3. Send redundant same-key flagsChanged event
        let swallowedRedundant = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertTrue(swallowedRedundant)
        XCTAssertEqual(counters.startCount, 0)

        // 4. Release Left Command cleanly -> toggle commits
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.startCount, 1, "Toggle must commit on clean release")
        XCTAssertEqual(counters.stopCount, 0)
        XCTAssertEqual(counters.abortCount, 0)
    }

    /// Scenario 16: Redundant flagsChanged during hold candidate classification allows normal activation.
    func testScenario16_RedundantFlagsChangedDuringHoldCandidateAllowsTimerActivation() {
        let defaults = UserDefaults.standard
        let key = HotkeyManager.modifierPrefixTriggerDelayKey
        let priorValue = defaults.object(forKey: key)
        defaults.set(0.05, forKey: key)
        defer {
            if let priorValue { defaults.set(priorValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let manager = makeManager()
        let counters = BindingCounters()
        let leftCmdHold = ModeBinding(
            bindingId: UUID(),
            modeId: UUID(),
            keyCode: 55, // Left Command
            modifiers: [],
            style: .hold,
            onStart: { counters.recordStart() },
            onStop: { counters.recordStop() },
            onAbort: { counters.recordAbort() }
        )
        manager.registerBindings([leftCmdHold])

        let leftCmdRaw = ModeBinding.deviceLeftCommandMask | CGEventFlags.maskCommand.rawValue

        // 1. Press Left Command (arms hold candidate)
        _ = manager.simulateModifierFlags(.maskCommand, rawFlags: leftCmdRaw, keyCode: 55)
        XCTAssertTrue(manager.hasPendingCandidateTimer())

        // 2. Send Caps Lock flagsChanged event before timer expiration
        let capsFlags: CGEventFlags = [.maskCommand, .maskAlphaShift]
        _ = manager.simulateModifierFlags(capsFlags, rawFlags: leftCmdRaw, keyCode: 57)

        // 3. Wait for timer delay to expire
        let delayExp = expectation(description: "classification delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { delayExp.fulfill() }
        wait(for: [delayExp], timeout: 0.5)

        // 4. Verify candidate successfully activated hold
        XCTAssertEqual(counters.startCount, 1)
        XCTAssertTrue(manager.isHoldActive(for: leftCmdHold.bindingId))

        // 5. Release
        _ = manager.simulateModifierFlags([], rawFlags: 0, keyCode: 55)
        XCTAssertEqual(counters.stopCount, 1)
    }

    /// Test AppDelegate onAbort bridge: start gate race invalidation and session cancel discard chain end-to-end.
    @MainActor
    func testAppDelegateOnAbortBridgeEndToEnd() async {
        // 1. Start gate unit validation
        var startGate = RecordingStartGate()
        let startToken = startGate.begin()
        XCTAssertTrue(startGate.allowsStart(token: startToken))

        // Invalidate via abort
        startGate.invalidate()
        XCTAssertFalse(startGate.allowsStart(token: startToken), "Invalidated start token must block queued recording start")

        // 2. Full session cancellation discard chain
        let appState = AppState()
        let session = RecognitionSession()

        var receivedEvents: [RecognitionEvent] = []
        let (recognitionEvents, recognitionEventContinuation) = AsyncStream<RecognitionEvent>.makeStream()
        await session.setOnASREvent { event in
            recognitionEventContinuation.yield(event)
        }

        let eventCollectorTask = Task { @MainActor in
            for await event in recognitionEvents {
                receivedEvents.append(event)
            }
        }

        // Put app state into preparing/recording
        appState.startRecording()
        XCTAssertEqual(appState.barPhase, .preparing)
        await session.setState(.recording)
        let recordingState = await session.state
        XCTAssertEqual(recordingState, .recording)

        // Execute composed AppDelegate onAbort bridge
        startGate.invalidate()
        appState.cancel()
        SoundFeedback.cancelActiveFeedback()
        await session.cancelRecording()

        // Verify side effects
        XCTAssertEqual(appState.barPhase, .hidden, "AppState must transition to .hidden without entering .processing")
        let idleState = await session.state
        XCTAssertEqual(idleState, .idle, "RecognitionSession must return to .idle")

        // Yield time for any async events
        recognitionEventContinuation.finish()
        await eventCollectorTask.value

        // Ensure no completed or finalized events were emitted
        let completedOrFinalized = receivedEvents.contains { event in
            switch event {
            case .completed, .finalized, .processingResult:
                return true
            default:
                return false
            }
        }
        XCTAssertFalse(completedOrFinalized, "Full discard abort must not emit completion or processing events")
    }

    // MARK: - Event Tap Recovery Policy & Lifecycle Tests

    func testEventTapRecoveryActionPolicy() {
        XCTAssertEqual(
            HotkeyManager.recoveryAction(for: .tapDisabledByUserInput, isAccessibilityTrusted: false),
            .revoke
        )
        XCTAssertEqual(
            HotkeyManager.recoveryAction(for: .tapDisabledByTimeout, isAccessibilityTrusted: false),
            .revoke
        )
        XCTAssertEqual(
            HotkeyManager.recoveryAction(for: .tapDisabledByUserInput, isAccessibilityTrusted: true),
            .reenable
        )
        XCTAssertEqual(
            HotkeyManager.recoveryAction(for: .tapDisabledByTimeout, isAccessibilityTrusted: true),
            .reenable
        )
        XCTAssertEqual(
            HotkeyManager.recoveryAction(for: .keyDown, isAccessibilityTrusted: false),
            .passThrough
        )
        XCTAssertEqual(
            HotkeyManager.recoveryAction(for: .keyDown, isAccessibilityTrusted: true),
            .passThrough
        )
    }

    func testRepeatedStopLeavesStoppedStateWithoutRevocationCallback() {
        let manager = makeManager()
        var revocationCount = 0
        manager.onAccessibilityRevoked = {
            revocationCount += 1
        }

        XCTAssertEqual(manager.eventTapLifecycleStateDescription, "stopped")
        manager.stop()
        XCTAssertEqual(manager.eventTapLifecycleStateDescription, "stopped")
        manager.stop()
        XCTAssertEqual(manager.eventTapLifecycleStateDescription, "stopped")

        let exp = expectation(description: "No async revocation callback")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            exp.fulfill()
        }
        wait(for: [exp], timeout: 0.2)
        XCTAssertEqual(revocationCount, 0)
    }

    func testSimulatedPermissionLossLifecycleAndOneShotRevocationCallback() {
        let manager = makeManager()
        var revocationCount = 0
        manager.onAccessibilityRevoked = {
            revocationCount += 1
        }

        // First transition to revoked
        manager.simulateRevocationForTesting()
        XCTAssertEqual(manager.eventTapLifecycleStateDescription, "revoked")

        let exp1 = expectation(description: "First revocation callback dispatched")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            exp1.fulfill()
        }
        wait(for: [exp1], timeout: 0.2)
        XCTAssertEqual(revocationCount, 1)

        // Second simulated loss in the same generation must not emit again
        manager.simulateRevocationForTesting()
        XCTAssertEqual(manager.eventTapLifecycleStateDescription, "revoked")

        let exp2 = expectation(description: "Duplicate revocation suppressed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            exp2.fulfill()
        }
        wait(for: [exp2], timeout: 0.2)
        XCTAssertEqual(revocationCount, 1)

        // Reset generation after simulated successful start
        manager.resetRevocationGenerationForTesting()
        XCTAssertEqual(manager.eventTapLifecycleStateDescription, "running")

        // Next revocation in new generation should emit once more
        manager.simulateRevocationForTesting()
        XCTAssertEqual(manager.eventTapLifecycleStateDescription, "revoked")

        let exp3 = expectation(description: "New generation revocation callback dispatched")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            exp3.fulfill()
        }
        wait(for: [exp3], timeout: 0.2)
        XCTAssertEqual(revocationCount, 2)
    }

    func testInitialStartWithoutPermissionDoesNotEmitRevocationCallback() {
        let manager = makeManager()
        var revocationCount = 0
        manager.onAccessibilityRevoked = {
            revocationCount += 1
        }

        // If permission is absent, calling start() should transition to revoked but NOT emit revocation callback
        if !PermissionManager.hasAccessibilityPermission {
            let started = manager.start()
            XCTAssertFalse(started)
            XCTAssertEqual(manager.eventTapLifecycleStateDescription, "revoked")

            let exp = expectation(description: "No revocation callback on initial start")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                exp.fulfill()
            }
            wait(for: [exp], timeout: 0.2)
            XCTAssertEqual(revocationCount, 0, "Initial denial must not trigger onAccessibilityRevoked")
        }
    }
}
