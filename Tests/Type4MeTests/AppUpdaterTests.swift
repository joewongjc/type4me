import Security
import XCTest
@testable import Type4Me

@MainActor
final class AppUpdaterTests: XCTestCase {

    private var stateURL: URL!
    private var savedLanguage: Any?

    override func setUp() async throws {
        stateURL = AppDataLocation.runtimeDirectory.appendingPathComponent("Updates")
        XCTAssertTrue(stateURL.path.contains(AppDataLocation.testName))
        try? FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true)
        savedLanguage = UserDefaults.standard.object(forKey: "tf_language")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: stateURL)
        UserDefaults.standard.set(savedLanguage, forKey: "tf_language")
    }

    // MARK: - Who may update

    func testOfficialRequirementIsValidAndPinsTeamAndIdentifier() {
        let text = UpdatePolicy.official.requirement
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &requirement), errSecSuccess)
        XCTAssertTrue(text.contains("\"T98LK79X2K\""))
        XCTAssertTrue(text.contains("\"com.type4me.app\""))
        XCTAssertTrue(UpdatePolicy.official.requiresNotarization)
    }

    func testABuildThatIsNotOursNeverDownloads() throws {
        let updater = AppUpdater()
        XCTAssertFalse(updater.canInstallUpdates)
        updater.downloadUpdate(release: try release("9.0", sha: "abc"))
        XCTAssertEqual(updater.state, .idle)
    }

    func testReleaseWithoutChecksumIsNotDownloaded() throws {
        let updater = AppUpdater(canInstallUpdates: true)
        updater.downloadUpdate(release: try release("9.0", sha: nil))
        XCTAssertEqual(updater.state, .failed(.checksumMissing))
    }

    // MARK: - After the relaunch

    func testFailureLeftByTheInstallerIsReported() throws {
        try write("launch_failed\n", to: "result")
        try write("log", to: "update.log")
        let updater = AppUpdater()
        var notified = 0
        updater.onInstallFailure = { notified += 1 }

        updater.checkPostUpdateStatus()

        XCTAssertEqual(updater.state, .failed(.install(.launchFailed)))
        XCTAssertEqual(notified, 1)
        XCTAssertEqual(files, ["update.log"])

        let next = AppUpdater()
        next.checkPostUpdateStatus()
        XCTAssertEqual(next.state, .idle, "reported once")
    }

    func testLaunchIsConfirmedOnlyWhileTheInstallerWaits() throws {
        let updater = AppUpdater()
        updater.confirmLaunch()
        XCTAssertEqual(files, [])

        try write("\(ProcessInfo.processInfo.processIdentifier)\n", to: "awaiting-launch")
        updater.checkPostUpdateStatus()
        XCTAssertEqual(files, ["awaiting-launch"], "not before it has run for a moment")
        updater.confirmLaunch()
        XCTAssertEqual(try String(contentsOf: stateURL.appendingPathComponent("launched"), encoding: .utf8),
                       AppUpdater.currentVersion)
    }

    func testLeftoversOfAnInterruptedInstallAreRemoved() throws {
        try write("999999\n", to: "awaiting-launch")
        try write("x", to: "Type4Me-v9.0-cloud.dmg")
        let updater = AppUpdater()
        updater.checkPostUpdateStatus()
        XCTAssertEqual(updater.state, .idle)
        XCTAssertEqual(files, [])
    }

    // MARK: - Messages

    func testInstallFailureMessagesFollowTheLanguage() {
        for reason in UpdateFailure.InstallReason.allCases {
            let failure = UpdateFailure.install(reason)
            UserDefaults.standard.set("zh", forKey: "tf_language")
            let chinese = failure.message(currentVersion: "3.4.2")
            UserDefaults.standard.set("en", forKey: "tf_language")
            let english = failure.message(currentVersion: "3.4.2")

            XCTAssertTrue(chinese.contains("没有更新成功"), chinese)
            XCTAssertTrue(english.contains("update failed"), english)
            XCTAssertNil(english.range(of: "\\p{Han}", options: .regularExpression), english)
            if reason != .restoreFailed {
                XCTAssertTrue(chinese.contains("现在仍是 3.4.2"), chinese)
                XCTAssertTrue(english.contains("still on 3.4.2"), english)
            }
        }
    }

    // MARK: - Found updates survive a relaunch

    func testAvailableUpdateIsShownAgainWithinTheCooldown() async throws {
        let suite = "AppUpdaterTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let feed = stateURL.appendingPathComponent("updates.json")
        try write(#"{"latest":"2.1","releases":[{"version":"2.1","date":"d","notes":"n","cloud_dmg_sha256":"ab"},{"version":"1.0","date":"d","notes":"n"}]}"#,
                  to: "updates.json")
        await UpdateChecker(url: feed, defaults: defaults, currentVersion: "2.0").checkNow(appState: AppState())
        try FileManager.default.removeItem(at: feed)

        let relaunched = AppState()
        let checker = UpdateChecker(url: feed, defaults: defaults, currentVersion: "2.0")
        checker.startPeriodicChecking(appState: relaunched)
        XCTAssertEqual(relaunched.availableUpdates.map(\.version), ["2.1"])
        XCTAssertEqual(relaunched.availableUpdates.first?.cloudDmgSHA256, "ab")
        XCTAssertTrue(relaunched.hasUnseenUpdate)

        checker.markAsSeen(appState: relaunched)
        let seen = AppState()
        UpdateChecker(url: feed, defaults: defaults, currentVersion: "2.0").restoreAvailableUpdates(appState: seen)
        XCTAssertEqual(seen.availableUpdates.count, 1)
        XCTAssertFalse(seen.hasUnseenUpdate)

        let updated = AppState()
        UpdateChecker(url: feed, defaults: defaults, currentVersion: "2.1").restoreAvailableUpdates(appState: updated)
        XCTAssertTrue(updated.availableUpdates.isEmpty)
    }

    // MARK: - Helpers

    private var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stateURL.path)) ?? []).sorted()
    }

    private func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: stateURL.appendingPathComponent(name))
    }

    private func release(_ version: String, sha: String?) throws -> UpdateInfo {
        let hash = sha.map { ",\"cloud_dmg_sha256\":\"\($0)\"" } ?? ""
        return try JSONDecoder().decode(
            UpdateInfo.self, from: Data("{\"version\":\"\(version)\",\"date\":\"d\",\"notes\":\"n\"\(hash)}".utf8))
    }
}
