import AppKit
import XCTest
@testable import Type4Me

/// Fails every test that leaves a window of the test process on the screen.
///
/// `TestBootstrap` keeps `NSWindow` off screen and installs this observer before
/// the first test. It asks the window server, so it also catches windows that
/// reach the screen in a way `TestBootstrap` does not intercept.
@objc(Type4MeOnScreenWindowGuard)
final class OnScreenWindowGuard: NSObject, XCTestObservation {
    nonisolated(unsafe) private(set) static var isInstalled = false

    @objc static func install() {
        XCTestObservationCenter.shared.addTestObserver(OnScreenWindowGuard())
        isInstalled = true
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        // Failures can no longer be recorded once the test has finished.
        testCase.addTeardownBlock {
            // Windows ordered in just now are not on screen before this.
            CATransaction.flush()
            // Blame a window that stays only on the test that opened it.
            let windows = Self.onScreenWindows().filter { Self.reported.insert($0.key).inserted }
            XCTAssertTrue(windows.isEmpty, "The test left windows on the user's screen: \(windows.values.sorted())")
        }
    }

    nonisolated(unsafe) private static var reported: Set<Int> = []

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
final class OnScreenWindowGuardTests: XCTestCase {
    func testGuardChecksEveryTest() {
        XCTAssertTrue(OnScreenWindowGuard.isInstalled)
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
            XCTAssertEqual(OnScreenWindowGuard.onScreenWindows(), [:], wayIn.0)

            let wayOut = waysOut[index % waysOut.count]
            wayOut.1()
            XCTAssertFalse(window.isVisible, wayOut.0)
        }
    }
}
