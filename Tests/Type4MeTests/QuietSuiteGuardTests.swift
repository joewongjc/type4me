import AppKit
import AVFoundation
import CoreAudio
import Speech
import TestBootstrap
import XCTest
@testable import Type4Me

/// Fails every test that would have disturbed the user of this Mac: one that
/// leaves a window on the screen, changes the general pasteboard, or tries to
/// press keys, read or control other apps, come to the front, ask for a
/// permission or change the volume.
///
/// `TestBootstrap` prevents all of it and installs this guard before the first
/// test. For windows it asks the window server, so it also catches those that
/// reach the screen in a way `TestBootstrap` does not intercept. The general
/// pasteboard is private to the test process, so copying something while the
/// suite runs does not fail a test.
@objc(Type4MeQuietSuiteGuard)
final class QuietSuiteGuard: NSObject {
    nonisolated(unsafe) private(set) static var isInstalled = false

    /// Wraps `invokeTest`, which returns after `tearDown()` but while failures
    /// still count for the test. Teardown blocks run before `tearDown()`, and
    /// an observer hears of the end of a test too late to fail it.
    @objc static func install() {
        let selector = NSSelectorFromString("invokeTest")
        guard let method = class_getInstanceMethod(XCTestCase.self, selector) else {
            fatalError("XCTestCase has no invokeTest to wrap")
        }
        typealias InvokeTest = @convention(c) (XCTestCase, Selector) -> Void
        let invokeTest = unsafeBitCast(method_getImplementation(method), to: InvokeTest.self)
        let guarded: @convention(block) (XCTestCase) -> Void = { testCase in
            if pasteboardChangeCount == nil {
                pasteboardChangeCount = NSPasteboard.general.changeCount
            }
            invokeTest(testCase, selector)
            check(testCase)
        }
        method_setImplementation(method, imp_implementationWithBlock(guarded))
        isInstalled = true
    }

    private static func check(_ testCase: XCTestCase) {
        var problems: [String] = []
        // Windows ordered in just now are not on screen before this.
        CATransaction.flush()
        // Blame a window that stays only on the test that opened it.
        let windows = onScreenWindows().filter { reported.insert($0.key).inserted }
        if !windows.isEmpty { problems.append("put windows on the user's screen: \(windows.values.sorted())") }

        let changeCount = NSPasteboard.general.changeCount
        if changeCount != pasteboardChangeCount { problems.append("changed the general pasteboard") }
        pasteboardChangeCount = changeCount

        let blocked = type4me_take_blocked_output()
        if !blocked.isEmpty { problems.append("tried to " + blocked.joined(separator: ", ")) }

        // XCTest drops failures of a skipped test, so the next one reports them.
        if testCase.testRun?.hasBeenSkipped == true {
            ofSkippedTests += problems.map { "\(testCase.name), which was skipped, \($0)" }
            return
        }
        for problem in problems {
            XCTFail("The test, or work an earlier one left running, \(problem). Inject a stand-in instead")
        }
        ofSkippedTests.forEach { XCTFail($0) }
        ofSkippedTests = []
    }

    nonisolated(unsafe) private static var ofSkippedTests: [String] = []
    nonisolated(unsafe) private static var reported: Set<Int> = []
    /// Kept from one test to the next, so a write that comes late is caught too.
    nonisolated(unsafe) private static var pasteboardChangeCount: Int?

    /// What the window server shows for this process, by window number.
    /// Needs no permission.
    static func onScreenWindows() -> [Int: String] {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.reduce(into: [:]) { windows, info in
            guard (info[kCGWindowOwnerPID] as? pid_t) == getpid(), let number = info[kCGWindowNumber] as? Int else { return }
            let bounds = (info[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            windows[number] = "layer \(info[kCGWindowLayer] ?? "?"), \(bounds.map { "\($0)" } ?? "?")"
        }
    }
}

@MainActor
final class QuietSuiteGuardTests: XCTestCase {
    func testGuardChecksEveryTest() {
        XCTAssertTrue(QuietSuiteGuard.isInstalled)
    }

    func testGeneralPasteboardIsPrivateToTheTestProcess() {
        XCTAssertNotEqual(NSPasteboard.general.name, .general)
        XCTAssertTrue(NSPasteboard.general === NSPasteboard.general)
    }

    /// The test process usually has the Accessibility permission of the terminal
    /// that started it, so nothing but `TestBootstrap` holds these back.
    func testNothingReachesOtherAppsOrTheSystem() async throws {
        XCTAssertEqual(type4me_take_blocked_output(), [])

        try SystemReviseAccessibilityClient.shared.paste()
        let keys = type4me_take_blocked_output()
        XCTAssertEqual(keys.count, 2)
        XCTAssertTrue(keys.allSatisfy { $0.contains("key code 9,") }, "\(keys)")

        func assertBlocked(_ expected: String, line: UInt = #line, _ attempt: () async -> Void) async {
            await attempt()
            let blocked = type4me_take_blocked_output()
            XCTAssertTrue(blocked.count == 1 && blocked[0].contains(expected), "\(expected): \(blocked)", line: line)
        }
        let event = try XCTUnwrap(CGEvent(source: nil))
        await assertBlocked("post to a process") { event.postToPid(getpid()) }
        await assertBlocked("event tap") {
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                eventsOfInterest: 0, callback: { _, _, event, _ in .passUnretained(event) }, userInfo: nil
            )
            XCTAssertNil(tap)
        }
        let ownApp = AXUIElementCreateApplication(getpid())
        await assertBlocked("set Test") {
            _ = AXUIElementSetAttributeValue(ownApp, "Test" as CFString, true as CFTypeRef)
        }
        await assertBlocked("perform Test") { _ = AXUIElementPerformAction(ownApp, "Test" as CFString) }
        await assertBlocked("read Test") {
            var value: CFTypeRef?
            XCTAssertNotEqual(AXUIElementCopyAttributeValue(ownApp, "Test" as CFString, &value), .success)
        }
        await assertBlocked("read Test") {
            var value: CFTypeRef?
            let status = AXUIElementCopyParameterizedAttributeValue(ownApp, "Test" as CFString, 0 as CFNumber, &value)
            XCTAssertNotEqual(status, .success)
        }
        await assertBlocked("read Test") {
            var settable: DarwinBoolean = true
            XCTAssertNotEqual(AXUIElementIsAttributeSettable(ownApp, "Test" as CFString, &settable), .success)
        }
        await assertBlocked("observe an app") {
            var observer: AXObserver?
            XCTAssertNotEqual(AXObserverCreate(getpid(), { _, _, _, _ in }, &observer), .success)
            XCTAssertNil(observer)
        }
        await assertBlocked("Accessibility permission") { PermissionManager.promptAccessibilityPermission() }
        await assertBlocked("microphone") {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            XCTAssertFalse(granted)
        }
        await assertBlocked("Speech Recognition") {
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            XCTAssertEqual(status, .denied)
        }
        await assertBlocked("come to the front") { NSApplication.shared.activate(ignoringOtherApps: true) }
        await assertBlocked("come to the front") { NSApplication.shared.activate() }
        await assertBlocked("audio device") {
            var address = AudioObjectPropertyAddress(), value: UInt32 = 0
            _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectUnknown), &address, 0, nil, 4, &value)
        }
        let url = try XCTUnwrap(URL(string: "type4me-test://nothing"))
        await assertBlocked("scheme type4me-test") { XCTAssertFalse(NSWorkspace.shared.open(url)) }
        await assertBlocked("open an app") {
            let opened = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init())
            XCTAssertNil(opened)
        }
        await assertBlocked("Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        await assertBlocked("to the front") { XCTAssertFalse(NSRunningApplication.current.activate(options: [])) }
        await assertBlocked("run /usr/bin/osascript") {
            let result = try? await AppleScriptRunner.runScript("return 1")
            XCTAssertNil(result)
        }
        await assertBlocked("run /usr/bin/pmset") {
            let result = try? await AppleScriptRunner.runShell("/usr/bin/pmset -g batt")
            XCTAssertNil(result)
        }
        // Tests may still ask whether a permission is there.
        XCTAssertEqual(PermissionManager.accessibilityAccess(allAppsOption: nil) != .none, AXIsProcessTrusted())
        // And run commands of their own.
        let echoed = try await AppleScriptRunner.runShell("echo open")
        XCTAssertEqual(echoed, "open")
        XCTAssertEqual(type4me_take_blocked_output(), [])
    }

    /// Several checkouts are often tested at once on one Mac, and the shared
    /// settings of `xctest` once held those of an installed app.
    func testSettingsAndDataArePrivateToTheTestProcess() throws {
        let key = "quietSuiteGuard.\(UUID())"
        UserDefaults.standard.set("test", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "test")
        XCTAssertNil(CFPreferencesCopyAppValue(key as CFString, kCFPreferencesCurrentApplication))

        let suite = try XCTUnwrap(UserDefaults(suiteName: key))
        suite.set("test", forKey: key)
        XCTAssertEqual(suite.persistentDomain(forName: key)?[key] as? String, "test")
        XCTAssertNil(CFPreferencesCopyAppValue(key as CFString, key as CFString))
        suite.removePersistentDomain(forName: key)
        XCTAssertNil(suite.object(forKey: key))
        // Not XCTAssertNil, which would print the user's settings.
        let appSettings = UserDefaults(suiteName: "com.type4me.app")?.persistentDomain(forName: "com.type4me.app")
        XCTAssertTrue(appSettings == nil, "Tests can read the installed app's settings")

        let temporary = FileManager.default.temporaryDirectory.path
        for directory in [AppDataLocation.profileDirectory, AppDataLocation.runtimeDirectory, DataBackupManager.backupRoot] {
            XCTAssertTrue(directory.path.hasPrefix(temporary), directory.path)
            XCTAssertTrue(directory.path.contains("Type4MeTests-\(getpid())-"), directory.path)
        }
    }

    func testOrderedInWindowsReportVisibleButStayOffScreen() {
        // Would be next to invisible if this ever regressed.
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0

        let waysIn: [(String, () -> Void)] = [
            ("orderFront", { window.orderFront(nil) }),
            ("orderBack", { window.orderBack(nil) }),
            ("orderFrontRegardless", { window.orderFrontRegardless() }),
            ("makeKeyAndOrderFront", { window.makeKeyAndOrderFront(nil) }),
            ("order(_:relativeTo:)", { window.order(.above, relativeTo: 0) }),
            ("setIsVisible", { window.setIsVisible(true) }),
        ]
        let waysOut: [(String, () -> Void)] = [
            ("orderOut", { window.orderOut(nil) }),
            ("order(.out)", { window.order(.out, relativeTo: 0) }),
            ("close", { window.close() }),
        ]
        XCTAssertFalse(window.isVisible)
        for (index, wayIn) in waysIn.enumerated() {
            wayIn.1()
            XCTAssertTrue(window.isVisible, wayIn.0)
            // A window reaches the screen a moment after it was ordered in.
            RunLoop.main.run(until: Date() + 0.05)
            XCTAssertEqual(QuietSuiteGuard.onScreenWindows(), [:], wayIn.0)

            let wayOut = waysOut[index % waysOut.count]
            wayOut.1()
            XCTAssertFalse(window.isVisible, wayOut.0)
        }
    }
}
