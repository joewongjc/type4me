import AppKit
import XCTest
@testable import Type4Me

/// Fails every test that would have disturbed the user of this Mac: one that
/// leaves a window on the screen or changes the general pasteboard.
///
/// `TestBootstrap` prevents both and installs this guard before the first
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
            check()
        }
        method_setImplementation(method, imp_implementationWithBlock(guarded))
        isInstalled = true
    }

    private static func check() {
        // Windows ordered in just now are not on screen before this.
        CATransaction.flush()
        // Blame a window that stays only on the test that opened it.
        let windows = onScreenWindows().filter { reported.insert($0.key).inserted }
        XCTAssertTrue(
            windows.isEmpty,
            "The test, or work an earlier one left running, put windows on the user's screen: \(windows.values.sorted())"
        )

        let changeCount = NSPasteboard.general.changeCount
        XCTAssertEqual(
            changeCount, pasteboardChangeCount,
            "The test, or work an earlier one left running, changed the general pasteboard; inject one of its own instead"
        )
        pasteboardChangeCount = changeCount
    }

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
