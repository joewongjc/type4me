import XCTest
@testable import Type4Me

@MainActor
final class AccessibilityGrantRemovalTests: XCTestCase {
    private var removed = 0

    private func remove() async -> Bool {
        removed += 1
        return true
    }

    func testTheFirstClickOnlyAsks() async {
        let removal = AccessibilityGrantRemoval()
        await removal.confirm(remove)
        XCTAssertEqual(removed, 0, "nothing was asked yet")

        removal.ask()
        XCTAssertTrue(removal.isAsking)
        XCTAssertEqual(removed, 0)

        await removal.confirm(remove)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(removal.phase, .idle)
    }

    func testCancellingRemovesNothing() async {
        let removal = AccessibilityGrantRemoval()
        removal.ask()
        removal.cancel()
        await removal.confirm(remove)
        XCTAssertEqual(removed, 0)
        XCTAssertEqual(removal.phase, .idle)
    }

    func testAFailureIsShownUntilTheNextTry() async {
        let removal = AccessibilityGrantRemoval()
        removal.ask()
        await removal.confirm { false }
        XCTAssertEqual(removal.phase, .failed)
        XCTAssertFalse(removal.isAsking)
        removal.ask()
        XCTAssertEqual(removal.phase, .asking)
    }

    func testTheWarningNamesTheOtherCopyInBothLanguages() {
        let saved = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(saved, forKey: "tf_language") }

        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(AccessibilityGrantRemoval.warning(affectsAnotherCopy: false), "删掉后不能撤回")
        XCTAssertEqual(AccessibilityGrantRemoval.warning(affectsAnotherCopy: true), "另一份也会失去授权，不能撤回")
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(AccessibilityGrantRemoval.warning(affectsAnotherCopy: false), "This can't be undone")
        XCTAssertEqual(
            AccessibilityGrantRemoval.warning(affectsAnotherCopy: true),
            "The other copy loses access too. This can't be undone")
    }
}
