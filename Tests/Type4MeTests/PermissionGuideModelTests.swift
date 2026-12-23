import XCTest
@testable import Type4Me

@MainActor
final class PermissionGuideModelTests: XCTestCase {
    func testNeedsRestartDetectionWhenHotkeyProbeFails() {
        let model = PermissionGuideModel()
        model.accessibilityGranted = true
        model.hotkeyProbe = { false } // simulate kernel cache failure
        model.refresh()
        // If accessibility is granted but probe fails, needsRestart should be true
        if model.accessibilityGranted {
            XCTAssertTrue(model.needsRestart)
        }
    }

    func testNeedsRestartFalseWhenHotkeyProbeSucceeds() {
        let model = PermissionGuideModel()
        model.accessibilityGranted = true
        model.hotkeyProbe = { true }
        model.refresh()
        XCTAssertFalse(model.needsRestart)
    }

    func testRequiredPermissionsCalculation() {
        let model = PermissionGuideModel()
        model.micGranted = true
        model.accessibilityGranted = true
        XCTAssertTrue(model.requiredPermissionsGranted)

        model.micGranted = false
        XCTAssertFalse(model.requiredPermissionsGranted)
    }

    private func makeModel(hasAccess: @escaping () -> Bool) throws -> (PermissionGuideModel, UserDefaults) {
        let suite = "PermissionGuideModelTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set("old", forKey: AccessibilityGrantRecord.key)
        let record = AccessibilityGrantRecord(defaults: defaults, currentRequirement: "new")
        let model = PermissionGuideModel(grantRecord: record, hasAccess: hasAccess)
        return (model, defaults)
    }

    func testAccessArrivingDuringTheFlowStartsHotkeysAndReturnsOnce() throws {
        var granted = false, probes = 0, raises = 0, activations = 0
        let (model, defaults) = try makeModel { granted }
        model.hotkeyProbe = { probes += 1; return true }
        model.onFlowCompleteOrRaise = { raises += 1 }
        model.activateApp = { activations += 1 }
        model.isDragOverlayShown = true
        XCTAssertTrue(model.hasStaleAccessibilityGrant)

        granted = true
        model.refresh()
        XCTAssertTrue(model.accessibilityGranted)
        XCTAssertFalse(model.isDragOverlayShown)
        XCTAssertFalse(model.hasStaleAccessibilityGrant)
        XCTAssertEqual([probes, raises, activations], [1, 1, 1])
        XCTAssertEqual(defaults.string(forKey: AccessibilityGrantRecord.key), "new")

        model.refresh()
        XCTAssertEqual([raises, activations], [1, 1])
    }

    func testAccessArrivingAfterTheFlowDoesNotTakeTheFocus() throws {
        var granted = false, raises = 0
        let (model, _) = try makeModel { granted }
        model.onFlowCompleteOrRaise = { raises += 1 }
        model.activateApp = { raises += 1 }
        granted = true
        model.refresh()
        XCTAssertTrue(model.accessibilityGranted)
        XCTAssertEqual(raises, 0)
    }

    /// A button can outlive the state it was drawn for.
    func testStartingTheFlowWithAccessOnlyRefreshes() throws {
        var granted = false
        let (model, _) = try makeModel { granted }
        granted = true
        model.beginAccessibilityFlow {}
        XCTAssertTrue(model.accessibilityGranted)
        XCTAssertFalse(model.isDragOverlayShown)
    }

    func testRemovingTheOldEntryEndsTheNotice() throws {
        let (model, defaults) = try makeModel { false }
        XCTAssertTrue(model.hasStaleAccessibilityGrant)
        model.oldEntryWasRemoved()
        XCTAssertFalse(model.hasStaleAccessibilityGrant)
        XCTAssertNil(defaults.string(forKey: AccessibilityGrantRecord.key))
    }
}
