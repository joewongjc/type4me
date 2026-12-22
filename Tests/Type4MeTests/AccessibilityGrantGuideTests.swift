import XCTest
@testable import Type4Me

final class AccessibilityGrantProgressTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 754, height: 722)
    private let start = Date(timeIntervalSince1970: 0)

    private func snapshot(
        _ sheet: SystemSettingsSnapshot.Sheet? = nil, prompts: Set<CGWindowID> = []
    ) -> SystemSettingsSnapshot {
        SystemSettingsSnapshot(mainFrame: main, sheet: sheet, authenticationPrompts: prompts)
    }

    func testFollowsTheSheets() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(), now: start)
        XCTAssertEqual(progress.step, .addApp)
        progress.update(with: snapshot(.scopeChoice), now: start + 1)
        XCTAssertEqual(progress.step, .chooseOverride)
        progress.update(with: snapshot(.warnings), now: start + 2)
        XCTAssertEqual(progress.step, .confirmWarnings)
        progress.update(with: snapshot(.warnings, prompts: [7]), now: start + 3)
        XCTAssertEqual(progress.step, .authenticate)
    }

    func testHidingSystemSettingsKeepsTheStep() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(.warnings), now: start)
        progress.update(with: SystemSettingsSnapshot(), now: start + 60)
        XCTAssertEqual(progress.step, .confirmWarnings)
    }

    func testCancellingStartsOver() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(.scopeChoice), now: start)
        progress.update(with: snapshot(), now: start + 1)
        XCTAssertEqual(progress.step, .addApp)

        progress.update(with: snapshot(.warnings), now: start + 2)
        progress.update(with: snapshot(), now: start + 3)
        XCTAssertEqual(progress.step, .addApp)
        XCTAssertFalse(progress.removesOldEntry)
    }

    /// Dismissing the password prompt and then the sheet is a cancel, however
    /// long ago the prompt was.
    func testCancellingAfterThePasswordPromptIsNotAFailedGrant() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(), now: start)
        progress.update(with: snapshot(.warnings, prompts: [7]), now: start + 1)
        progress.update(with: snapshot(.warnings), now: start + 2)
        progress.update(with: snapshot(), now: start + 10)
        progress.update(with: snapshot(), now: start + 20)
        XCTAssertEqual(progress, AccessibilityGrantProgress().updated(with: snapshot(), now: start))
    }

    func testFinishingWithoutAccessSuggestsAnOldEntry() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(), now: start)
        progress.update(with: snapshot(.warnings, prompts: [7]), now: start + 1)
        progress.update(with: snapshot(), now: start + 1.2)
        XCTAssertEqual(progress.step, .authenticate, "macOS gets a moment to report the grant")
        progress.update(with: snapshot(), now: start + 5)
        XCTAssertEqual(progress.step, .removeOldEntry)
        XCTAssertTrue(progress.isGuess)
    }

    func testClosingTheSheetSoonAfterCancellingThePasswordStartsOver() {
        for delay in [0.6, 1, 1.9] {
            var progress = AccessibilityGrantProgress()
            progress.update(with: snapshot(), now: start)
            progress.update(with: snapshot(.warnings, prompts: [7]), now: start + 1)
            progress.update(with: snapshot(.warnings), now: start + 1.1)
            progress.update(with: snapshot(), now: start + 1 + delay)
            progress.update(with: snapshot(), now: start + 10)
            XCTAssertEqual(progress.step, .addApp, "\(delay)")
            XCTAssertFalse(progress.removesOldEntry, "\(delay)")
        }
    }

    func testOnlyTheUserCanSayThatTheOldEntryIsGone() {
        var progress = AccessibilityGrantProgress(removesOldEntry: true)
        progress.update(with: snapshot(), now: start)
        progress.update(with: snapshot(prompts: [7]), now: start + 1)
        progress.update(with: snapshot(), now: start + 2)
        XCTAssertEqual(progress.step, .removeOldEntry, "the prompt may have been cancelled")

        progress.finishRemoval()
        XCTAssertEqual(progress.step, .addApp)
        XCTAssertTrue(progress.removesOldEntry, "the finished step stays on the checklist")
    }

    func testOpeningTheAddSheetLeavesTheRemovalStep() {
        var progress = AccessibilityGrantProgress(removesOldEntry: true)
        progress.update(with: snapshot(.scopeChoice), now: start)
        XCTAssertEqual(progress.step, .chooseOverride)
    }

    /// Another app's keychain prompt can sit on screen the whole time.
    func testIgnoresPromptsThatWereAlreadyOpen() {
        var adding = AccessibilityGrantProgress()
        adding.update(with: snapshot(prompts: [3]), now: start)
        adding.update(with: snapshot(.warnings, prompts: [3]), now: start + 1)
        XCTAssertEqual(adding.step, .confirmWarnings)
    }
}

private extension AccessibilityGrantProgress {
    func updated(with snapshot: SystemSettingsSnapshot, now: Date) -> Self {
        var copy = self
        copy.update(with: snapshot, now: now)
        return copy
    }
}

final class AccessibilitySettingsPaneTests: XCTestCase {
    private let macOS27_4 = OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 0)
    private let macOS27_2 = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)

    private let overrideTable: [String: Any] = [
        "en": ["ACCESSIBILITY": "System & App Protection Override", "ACCESSIBILITY_ADD_BYPASS": "Override"],
        "zh_CN": ["ACCESSIBILITY": "系统与App保护覆盖", "ACCESSIBILITY_ADD_BYPASS": "覆盖系统保护"],
    ]

    func testUsesTheWordsAndLanguageOfSystemSettings() {
        let chinese = AccessibilitySettingsPane.make(
            table: overrideTable, languages: ["zh-Hans-CN", "en-CN"], osVersion: macOS27_4)
        XCTAssertEqual(chinese.layout, .protectionOverride)
        XCTAssertEqual(chinese.title, "系统与App保护覆盖")
        XCTAssertEqual(chinese.overrideButton, "覆盖系统保护")

        let english = AccessibilitySettingsPane.make(
            table: overrideTable, languages: ["en-US"], osVersion: macOS27_4)
        XCTAssertEqual(english.title, "System & App Protection Override")
    }

    func testOlderPagesKeepTheSwitchList() {
        let pane = AccessibilitySettingsPane.make(
            table: ["en": ["ACCESSIBILITY": "Device Control and Data Access"]],
            languages: ["en-US"], osVersion: macOS27_2)
        XCTAssertEqual(pane.layout, .switchList)
        XCTAssertEqual(pane.title, "Device Control and Data Access")
    }

    func testARenamedKeyDoesNotBringBackTheDragOverlay() {
        let table = ["en": ["ACCESSIBILITY": "Some New Name"]]
        for candidate in [table, [:]] {
            let pane = AccessibilitySettingsPane.make(table: candidate, languages: ["en-US"], osVersion: macOS27_4)
            XCTAssertEqual(pane.layout, .protectionOverride)
            XCTAssertEqual(pane.overrideButton, "Override System Protections")
            XCTAssertEqual(pane.chooseAppsButton, "Choose Apps")
        }
    }

    func testFallsBackToTheVersionWithoutATable() {
        let new = AccessibilitySettingsPane.make(table: nil, languages: ["zh-Hans"], osVersion: macOS27_4)
        XCTAssertEqual(new.layout, .protectionOverride)
        XCTAssertEqual(new.title, "系统与App保护覆盖")

        let old = AccessibilitySettingsPane.make(
            table: nil, languages: ["en"],
            osVersion: OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0))
        XCTAssertEqual(old.layout, .switchList)
        XCTAssertEqual(old.title, "Accessibility")
    }
}

final class SystemSettingsWindowClassificationTests: XCTestCase {
    // Sizes measured on macOS 27.4.
    private let main = CGRect(x: 746, y: 251, width: 754, height: 722)

    func testRecognizesBothSheets() {
        XCTAssertNil(SystemSettingsWindowLocator.classify([main]).sheet)
        let choice = CGRect(x: 853, y: 461, width: 540, height: 302)
        XCTAssertEqual(SystemSettingsWindowLocator.classify([choice, main]).sheet, .scopeChoice)
        let warnings = CGRect(x: 853, y: 303, width: 540, height: 765)
        let result = SystemSettingsWindowLocator.classify([warnings, main])
        XCTAssertEqual(result.sheet, .warnings)
        XCTAssertEqual(result.main, main)
    }

    /// Frames recorded during a real grant.
    func testRecognizesThePasswordPromptOfSystemSettings() {
        let main = CGRect(x: 450, y: 253, width: 754, height: 722)
        let warnings = CGRect(x: 557, y: 305, width: 540, height: 763)
        let prompt = CGRect(x: 697, y: 429, width: 260, height: 370)
        XCTAssertEqual(SystemSettingsWindowLocator.classify([prompt, warnings, main]).sheet, .warnings)
        XCTAssertTrue(SystemSettingsWindowLocator.isPasswordPrompt(prompt, over: main))
        XCTAssertFalse(SystemSettingsWindowLocator.isPasswordPrompt(warnings, over: main))
        XCTAssertFalse(SystemSettingsWindowLocator.isPasswordPrompt(main, over: main))
    }

    func testIgnoresOtherWindows() {
        let filePicker = CGRect(x: 700, y: 300, width: 700, height: 448)
        XCTAssertNil(SystemSettingsWindowLocator.classify([filePicker, main]).sheet)
        XCTAssertNil(SystemSettingsWindowLocator.classify([]).main)
    }
}

final class AccessibilityGrantRecordTests: XCTestCase {
    func testStaleOnlyWhenTheSignatureChangedAfterAGrant() throws {
        let suite = "AccessibilityGrantRecordTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let old = AccessibilityGrantRecord(defaults: defaults, currentRequirement: "old")
        XCTAssertFalse(old.isStale, "never granted")
        old.noteGranted()
        XCTAssertFalse(old.isStale, "the user turned it off")

        let new = AccessibilityGrantRecord(defaults: defaults, currentRequirement: "new")
        XCTAssertTrue(new.isStale)
        new.noteGranted()
        XCTAssertFalse(new.isStale)

        old.noteGranted()
        XCTAssertTrue(new.isStale)
        new.forget()
        XCTAssertFalse(new.isStale, "the old entry was removed")
    }

    func testReadsItsOwnRequirement() {
        XCTAssertNotNil(AccessibilityGrantRecord().currentRequirement)
    }
}

final class InstalledAppIdentityTests: XCTestCase {
    /// macOS keeps one entry per bundle ID, so only copies it treats
    /// differently from this one can lose something.
    func testFindsOnlyCopiesWithAnotherSignature() {
        let own = URL(fileURLWithPath: "/Applications/Type4Me.app")
        let backup = URL(fileURLWithPath: "/Backup/Type4Me.app")
        let selfBuilt = URL(fileURLWithPath: "/Builds/Type4Me.app")
        let unsigned = URL(fileURLWithPath: "/Unsigned/Type4Me.app")
        let requirements = [own: "team", backup: "team", selfBuilt: "ad hoc"]

        let copies = [own, backup, selfBuilt, unsigned]
        XCTAssertEqual(
            InstalledAppIdentity.conflictingCopies(among: copies, own: own) { requirements[$0] },
            ["/Builds/Type4Me.app"])
        XCTAssertEqual(
            InstalledAppIdentity.conflictingCopies(among: copies, own: selfBuilt) { requirements[$0] },
            ["/Applications/Type4Me.app", "/Backup/Type4Me.app"])
    }
}

@MainActor
final class AccessibilityGrantGuideLayoutTests: XCTestCase {
    private let inset = AccessibilityGrantGuideView.shadowInset
    private let size = CGSize(width: 368, height: 457)

    private func card(beside settings: CGRect?, in visible: CGRect) -> CGRect {
        AccessibilityGrantGuideController.panelFrame(size: size, beside: settings, in: visible)
            .insetBy(dx: inset, dy: inset)
    }

    func testSitsNextToSystemSettings() {
        let visible = CGRect(x: 0, y: 0, width: 1920, height: 1050)
        let centered = CGRect(x: 583, y: 200, width: 754, height: 722)
        let right = card(beside: centered, in: visible)
        XCTAssertGreaterThan(right.minX, centered.maxX)
        XCTAssertEqual(right.maxY, centered.maxY)

        let atRightEdge = CGRect(x: 1166, y: 200, width: 754, height: 722)
        XCTAssertLessThan(card(beside: atRightEdge, in: visible).maxX, atRightEdge.minX)
    }

    func testUsesTheScreenThatShowsMostOfTheWindow() {
        let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080), CGRect(x: 1920, y: 0, width: 1920, height: 1080)]
        let index = { AccessibilityGrantGuideController.index(ofScreenShowing: $0, in: screens) }
        XCTAssertEqual(index(CGRect(x: 1800, y: 100, width: 754, height: 722)), 1)
        XCTAssertEqual(index(CGRect(x: 1500, y: 100, width: 754, height: 722)), 0)
        XCTAssertNil(index(CGRect(x: 5000, y: 100, width: 754, height: 722)))
    }

    /// The menu of "+" opens near the lower left of the page.
    func testOnSmallScreensKeepsTheAddButtonClear() {
        let visible = CGRect(x: 0, y: 0, width: 1280, height: 775)
        let settings = CGRect(x: 263, y: 40, width: 754, height: 722)
        let addMenu = CGRect(x: settings.minX + 265, y: settings.minY - 95, width: 175, height: 120)
        let card = card(beside: settings, in: visible)
        XCTAssertTrue(visible.contains(card))
        XCTAssertFalse(card.intersects(addMenu))
    }
}
