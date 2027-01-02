import XCTest

/// iOS keeps the view of a keyboard it is done with, one more for every app
/// opened, until the keyboard's process ends. What we put into that view
/// must not stay with it.
@MainActor
final class KeyboardReleaseTests: XCTestCase {
    func testPanelGoesWhenOnlyTheEmptyViewIsKept() {
        var kept: [UIView] = []
        for _ in 0..<3 {
            weak var controller: KeyboardViewController?
            weak var panel: UIView?
            autoreleasepool {
                let keyboard = KeyboardViewController()
                kept.append(keyboard.view)
                controller = keyboard
                panel = keyboard.children.first?.view
                XCTAssertNotNil(panel, "The voice panel should be there")
            }
            XCTAssertNil(controller, "The controller should be gone")
            XCTAssertNil(panel, "The panel should be gone with its controller")
        }
        XCTAssertEqual(kept.count, 3)
    }

    /// In-keyboard recording puts its web view next to the panel.
    func testNothingElseStaysInTheKeptView() {
        var kept: UIView?
        weak var recorder: UIView?
        autoreleasepool {
            let keyboard = KeyboardViewController()
            let added = UIView()
            keyboard.view.insertSubview(added, at: 0)
            kept = keyboard.view
            recorder = added
        }
        XCTAssertNotNil(kept)
        XCTAssertNil(recorder, "The recording view should be gone with its controller")
    }
}
