import AppKit
import SwiftUI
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
        XCTAssertNil(progress.oldEntry)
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
        XCTAssertEqual(progress.step, .addApp)
        XCTAssertNil(progress.oldEntry)
    }

    func testFinishingWithoutAccessSuggestsAnOldEntry() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(), now: start)
        progress.update(with: snapshot(.warnings, prompts: [7]), now: start + 1)
        progress.update(with: snapshot(), now: start + 1.2)
        XCTAssertEqual(progress.step, .authenticate, "macOS gets a moment to report the grant")
        progress.update(with: snapshot(), now: start + 5)
        XCTAssertEqual(progress.step, .removeOldEntry)
        XCTAssertEqual(progress.oldEntry, .maybeRefused)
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
            XCTAssertNil(progress.oldEntry, "\(delay)")
        }
    }

    func testOnlyTheUserCanSayThatTheOldEntryIsGone() {
        var progress = AccessibilityGrantProgress(oldEntry: .refused)
        progress.update(with: snapshot(), now: start)
        progress.update(with: snapshot(prompts: [7]), now: start + 1)
        progress.update(with: snapshot(), now: start + 2)
        XCTAssertEqual(progress.step, .removeOldEntry, "the prompt may have been cancelled")
        XCTAssertEqual(progress.closedRemovalPrompts, 1)
        progress.update(with: snapshot(), now: start + 3)
        XCTAssertEqual(progress.closedRemovalPrompts, 1, "counted once")

        progress.finishRemoval()
        XCTAssertEqual(progress.step, .addApp)
        XCTAssertEqual(progress.oldEntry, .refused, "the finished step stays on the checklist")
    }

    func testOpeningTheAddSheetLeavesTheRemovalStep() {
        var progress = AccessibilityGrantProgress(oldEntry: .refused)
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

    /// "Choose Apps" without choosing one looks like a cancel, so it is a question.
    func testAClosedSheetAsksAboutChooseApps() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(), now: start)
        XCTAssertFalse(progress.mayHaveChosenApps)
        progress.update(with: snapshot(.scopeChoice), now: start + 1)
        progress.update(with: snapshot(), now: start + 2)
        XCTAssertEqual(progress.step, .addApp)
        XCTAssertNil(progress.oldEntry)
        XCTAssertTrue(progress.mayHaveChosenApps)

        // The list of apps may be tall enough to pass for the warnings.
        progress.update(with: snapshot(.warnings), now: start + 3)
        progress.update(with: snapshot(), now: start + 4)
        XCTAssertEqual(progress.step, .addApp)
        XCTAssertTrue(progress.mayHaveChosenApps)
    }

    func testAccessToSomeAppsHasToBeRemovedFirst() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(.scopeChoice), access: .someApps, now: start)
        XCTAssertEqual(progress.step, .chooseOverride, "the sheet is still open")
        progress.update(with: snapshot(), access: .someApps, now: start + 1)
        XCTAssertEqual(progress.step, .removeOldEntry)
        XCTAssertEqual(progress.oldEntry, .choseApps)

        progress.finishRemoval()
        progress.update(with: snapshot(), access: .someApps, now: start + 2)
        XCTAssertEqual(progress.step, .addApp, "macOS may report the removed entry a little longer")
        XCTAssertFalse(progress.mayHaveChosenApps)
        progress.update(with: snapshot(), now: start + 3)
        progress.update(with: snapshot(), access: .someApps, now: start + 4)
        XCTAssertEqual(progress.step, .removeOldEntry, "picked again")
    }

    func testAnotherTryWithoutRemovingItComesBackToTheRemoval() {
        var progress = AccessibilityGrantProgress(oldEntry: .choseApps)
        progress.finishRemoval()
        progress.update(with: snapshot(), access: .someApps, now: start)
        XCTAssertEqual(progress.step, .addApp)
        progress.update(with: snapshot(.scopeChoice), access: .someApps, now: start + 1)
        progress.update(with: snapshot(), access: .someApps, now: start + 2)
        XCTAssertEqual(progress.step, .removeOldEntry)
    }

    func testFinishingWithAccessToSomeAppsWaitsForTheGrant() {
        var progress = AccessibilityGrantProgress()
        progress.update(with: snapshot(), now: start)
        progress.update(with: snapshot(.warnings, prompts: [7]), access: .someApps, now: start + 1)
        progress.update(with: snapshot(), access: .someApps, now: start + 1.2)
        XCTAssertEqual(progress.step, .authenticate)
        progress.update(with: snapshot(), access: .someApps, now: start + 5)
        XCTAssertEqual(progress.oldEntry, .choseApps)
    }
}

final class AccessibilityAccessTests: XCTestCase {
    private let allApps = ["target": "*"]

    func testOnlyAllAppsCountAsPermission() {
        func access(plain: Bool, all: Bool) -> AccessibilityAccess {
            PermissionManager.accessibilityAccess(allAppsOption: allApps) { options in
                XCTAssertEqual(options["AXTrustedCheckOptionPrompt"] as? Bool, false, "never prompts")
                return options["target"] as? String == "*" ? all : plain
            }
        }
        XCTAssertEqual(access(plain: false, all: false), .none)
        XCTAssertEqual(access(plain: true, all: false), .someApps)
        XCTAssertEqual(access(plain: true, all: true), .allApps)
    }

    func testBeforeMacOS27_3ThePlainCheckDecides() {
        var checks = 0
        let access = PermissionManager.accessibilityAccess(allAppsOption: nil) { _ in checks += 1; return true }
        XCTAssertEqual(access, .allApps)
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(PermissionManager.accessibilityAccess(allAppsOption: nil) { _ in false }, .none)
    }

    func testFindsTheConstantsOfThisMacOS() {
        XCTAssertNil(PermissionManager.constant("kAXTrustedCheckNoSuchConstant"))
        if #available(macOS 27.3, *) {
            XCTAssertNotNil(PermissionManager.allAppsOption)
        } else {
            XCTAssertNil(PermissionManager.allAppsOption)
        }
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
            InstalledAppIdentity.conflictingCopies(among: copies, own: own, ownRequirement: "team") { requirements[$0] },
            ["/Builds/Type4Me.app"])
        XCTAssertEqual(
            InstalledAppIdentity.conflictingCopies(among: copies, own: selfBuilt, ownRequirement: "ad hoc") { requirements[$0] },
            ["/Applications/Type4Me.app", "/Backup/Type4Me.app"])
    }

    /// Reading in these places makes macOS ask for access to them.
    func testNeverOpensCopiesInGuardedPlaces() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let guarded = ["Desktop", "Documents/Builds", "downloads", "Library/Mobile Documents/com~apple~CloudDocs"]
            .map { home.appendingPathComponent("\($0)/Type4Me.app") }
            + [URL(fileURLWithPath: "/Volumes/Disk/Type4Me.app")]
        var opened: [URL] = []
        let found = InstalledAppIdentity.conflictingCopies(
            among: guarded, own: URL(fileURLWithPath: "/Applications/Type4Me.app"), ownRequirement: "team"
        ) { opened.append($0); return "ad hoc" }
        XCTAssertEqual(found, [])
        XCTAssertEqual(opened, [])

        for path in ["/Applications/Type4Me.app", home.path + "/Applications/Type4Me.app", home.path + "/Downloads2/Type4Me.app"] {
            XCTAssertTrue(InstalledAppIdentity.canReadSilently(URL(fileURLWithPath: path)), path)
        }
    }

    func testALinkIntoAGuardedPlaceIsGuardedToo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let downloads = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(
            at: downloads.appendingPathComponent("Type4Me.app"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent("Builds")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: downloads)
        let home = root.resolvingSymlinksInPath()
        XCTAssertFalse(InstalledAppIdentity.canReadSilently(link.appendingPathComponent("Type4Me.app"), home: home))
        XCTAssertTrue(InstalledAppIdentity.canReadSilently(root.appendingPathComponent("Type4Me.app"), home: home))
    }
}

@MainActor
final class AccessibilityGrantGuideControllerTests: XCTestCase {
    private var access = AccessibilityAccess.none
    private var requests = 0
    private var presented = 0
    private var events: [String] = []
    private var lookups = 0
    private var settings = SystemSettingsSnapshot(mainFrame: CGRect(x: 0, y: 0, width: 754, height: 722))

    private func makeController() -> AccessibilityGrantGuideController {
        _ = NSApplication.shared
        let controller = AccessibilityGrantGuideController()
        controller.readAccess = { self.access }
        controller.requestAccess = { self.requests += 1 }
        controller.readSettings = { self.settings }
        controller.present = { _ in self.presented += 1 }
        controller.findConflictingCopies = {
            self.lookups += 1
            return ["/Builds/Type4Me.app"]
        }
        return controller
    }

    private func show(_ controller: AccessibilityGrantGuideController, hasStaleEntry: Bool = false) {
        controller.show(
            hasStaleEntry: hasStaleEntry,
            onGranted: { self.events.append("granted") },
            onDismissed: { self.events.append("dismissed") },
            onOldEntryRemoved: { self.events.append("removed") })
    }

    func testDoesNotAppearWhenAccessIsAlreadyThere() {
        access = .allApps
        let controller = makeController()
        show(controller)
        XCTAssertEqual(presented, 0)
        XCTAssertNil(controller.state)
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(events, ["dismissed", "granted"])
    }

    func testEndsOnceWhenAccessArrives() {
        let controller = makeController()
        show(controller)
        XCTAssertEqual(presented, 1)
        XCTAssertTrue(controller.isRunning)
        access = .allApps
        controller.tick()
        controller.tick()
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(events, ["dismissed", "granted"])
    }

    func testAccessToSomeAppsIsNotAGrant() throws {
        let controller = makeController()
        show(controller)
        access = .someApps
        controller.tick()
        XCTAssertTrue(controller.isRunning)
        XCTAssertEqual(events, [])
        XCTAssertEqual(try XCTUnwrap(controller.state).progress.oldEntry, .choseApps)
        access = .allApps
        controller.tick()
        XCTAssertEqual(events, ["dismissed", "granted"])
    }

    func testStartsWithTheRemovalWhenOnlySomeAppsAreAllowed() throws {
        access = .someApps
        let controller = makeController()
        show(controller, hasStaleEntry: true)
        XCTAssertEqual(presented, 1)
        let state = try XCTUnwrap(controller.state)
        XCTAssertEqual(state.progress.step, .removeOldEntry)
        XCTAssertEqual(state.progress.oldEntry, .choseApps)
        controller.dismiss()
    }

    func testEndsWhenSystemSettingsStaysClosed() {
        let controller = makeController()
        show(controller)
        settings = SystemSettingsSnapshot()
        controller.tick(now: Date() + 60)
        XCTAssertTrue(controller.isRunning)
        controller.tick(now: Date() + 130)
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(events, ["dismissed"])
    }

    func testDoesNotWatchAnOpenSystemSettingsForever() {
        let controller = makeController()
        show(controller)
        controller.tick(now: Date() + 9 * 60)
        XCTAssertTrue(controller.isRunning)
        controller.tick(now: Date() + 11 * 60)
        XCTAssertFalse(controller.isRunning)
    }

    func testAsksAgainOnceTheEntryMayHaveBeenRemovedByHand() throws {
        let controller = makeController()
        show(controller, hasStaleEntry: true)
        let state = try XCTUnwrap(controller.state)
        XCTAssertEqual(requests, 1)

        let main = settings.mainFrame
        settings = SystemSettingsSnapshot(mainFrame: main, authenticationPrompts: [7])
        controller.tick(now: Date() + 1)
        XCTAssertEqual(requests, 1)
        settings = SystemSettingsSnapshot(mainFrame: main)
        controller.tick(now: Date() + 2)
        controller.tick(now: Date() + 3)
        XCTAssertEqual(requests, 2, "the app has to be under + already")
        XCTAssertEqual(state.progress.step, .removeOldEntry, "the prompt may have been cancelled")
        XCTAssertEqual(events, [])
        controller.dismiss()
    }

    func testLooksForOtherCopiesOnlyBeforeRemovingAnEntry() async throws {
        let controller = makeController()
        show(controller)
        controller.tick()
        await Task.yield()
        XCTAssertEqual(lookups, 0)

        let state = try XCTUnwrap(controller.state)
        state.progress = AccessibilityGrantProgress(oldEntry: .refused)
        controller.tick()
        controller.tick()
        for _ in 0..<100 where state.app.conflictingCopies.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(state.app.conflictingCopies, ["/Builds/Type4Me.app"])
        controller.dismiss()
    }

    func testRemovingTheOldEntryIsReportedAndAsksAgain() throws {
        let controller = makeController()
        show(controller, hasStaleEntry: true)
        let state = try XCTUnwrap(controller.state)
        XCTAssertEqual(requests, 1)
        state.progress.finishRemoval()
        XCTAssertEqual(events, ["removed"])
        controller.tick()
        XCTAssertEqual(requests, 2, "the app has to be under Recently Requested again")
        controller.dismiss()
    }

    func testTheDragOverlayReportsGoingAway() {
        _ = NSApplication.shared
        let overlay = PermissionDragOverlayController()
        overlay.present = { _ in }
        overlay.show(appName: "Type4Me", permissionName: "Accessibility", onGranted: {}, onDismissed: {
            self.events.append("dismissed")
        })
        overlay.dismiss()
        overlay.dismiss()
        XCTAssertEqual(events, ["dismissed"])
    }
}

/// Type4Me's language can change while the guide is open.
@MainActor
final class AccessibilityGrantGuideLanguageTests: XCTestCase {
    private var savedLanguage: String?

    override func setUp() async throws {
        savedLanguage = UserDefaults.standard.string(forKey: "tf_language")
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedLanguage, forKey: "tf_language")
    }

    private func host(_ progress: AccessibilityGrantProgress) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let state = AccessibilityGrantGuideState(
            progress: progress,
            pane: .make(table: nil, languages: ["en"],
                        osVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 0)),
            app: InstalledAppIdentity(name: "Type4Me", otherEditions: ["Type4Me Dev"]))
        let view = NSHostingView(rootView: AccessibilityGrantGuideView(
            state: state, onReopenSettings: {}, onStartRemoval: { _ in }, onRemoved: {}, onClose: {}))
        view.frame = NSRect(x: 0, y: 0, width: 328, height: 460)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (window, view)
    }

    private func image(of view: NSView) throws -> Data {
        RunLoop.main.run(until: Date() + 0.1)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.tiffRepresentation)
    }

    func testAnOpenGuideFollowsTheLanguage() throws {
        var closed = AccessibilityGrantProgress()
        let main = CGRect(x: 0, y: 0, width: 754, height: 722)
        closed.update(with: SystemSettingsSnapshot(mainFrame: main, sheet: .scopeChoice))
        let choosing = closed
        closed.update(with: SystemSettingsSnapshot(mainFrame: main))
        XCTAssertTrue(closed.mayHaveChosenApps)
        let cases = [
            AccessibilityGrantProgress(), choosing, closed,
            AccessibilityGrantProgress(oldEntry: .refused), AccessibilityGrantProgress(oldEntry: .choseApps),
        ]
        for progress in cases {
            UserDefaults.standard.set("zh", forKey: "tf_language")
            let (openWindow, open) = host(progress)
            let chinese = try image(of: open)

            UserDefaults.standard.set("en", forKey: "tf_language")
            let switched = try image(of: open)
            let (freshWindow, fresh) = host(progress)
            XCTAssertNotEqual(switched, chinese)
            XCTAssertEqual(switched, try image(of: fresh), "nothing may stay in the old language")

            UserDefaults.standard.set("zh", forKey: "tf_language")
            XCTAssertEqual(try image(of: open), chinese)
            withExtendedLifetime((openWindow, freshWindow)) {}
        }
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
