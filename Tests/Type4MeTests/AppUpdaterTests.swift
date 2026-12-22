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

    func testReleaseWithoutChecksumOrFromElsewhereIsNotDownloaded() throws {
        let ours = UpdatePolicy.official.downloadPrefix
        for (sha, url) in [(nil, nil), ("abc", "https://example.com/a.dmg"), ("abc", "http" + ours.dropFirst(5) + "a.dmg"),
                           ("abc", ours + "../../../../other/repo/a.dmg"), ("abc", ours + "%2e%2e/a.dmg")] as [(String?, String?)] {
            let updater = AppUpdater(canInstallUpdates: true)
            updater.downloadUpdate(release: try release("9.0", sha: sha, url: url))
            XCTAssertEqual(updater.state, .failed(.invalidRelease), url ?? "no checksum")
        }
        XCTAssertTrue(UpdatePolicy.official.allowsDownload(from: try release("9.0", sha: "a").downloadURL(isLocalInstallation: true)))
    }

    func testImplausibleSizesAreInvalidAndHideNothingElse() throws {
        for size in ["9223372036854775807", "-9223372036854775808", "0", "-1", "10000000001", "1e300", "99999999999999999999", "\"big\""] {
            let broken = try release("9.0", sha: "abc", size: size)
            let updater = AppUpdater(canInstallUpdates: true)
            updater.downloadUpdate(release: broken)
            XCTAssertEqual(updater.state, .failed(.invalidRelease), size)
            XCTAssertNil(broken.formattedSize(isLocalInstallation: false), size)
        }
        XCTAssertEqual(try release("9.0", sha: "abc", size: "718189665").dmgSize(isLocalInstallation: false), 718_189_665)
    }

    func testRetryUsesTheCorrectedRelease() throws {
        let local = "http://127.0.0.1:9/"
        let updater = AppUpdater(policy: UpdatePolicy(
            bundleID: "x", teamID: "x", requiresNotarization: false, downloadPrefix: local,
            fallbackInstallPath: stateURL.appendingPathComponent("Some.app").path), canInstallUpdates: true)
        updater.downloadUpdate(release: try release("9.0", sha: nil, url: local + "a.dmg"))
        XCTAssertEqual(updater.state, .failed(.invalidRelease))
        updater.retryDownload(latest: nil)
        XCTAssertEqual(updater.state, .failed(.invalidRelease), "nothing newer is known")

        updater.retryDownload(latest: try release("9.0", sha: "abc", url: local + "a.dmg"))
        defer { updater.cancelDownload() }
        XCTAssertNotEqual(updater.state, .failed(.invalidRelease))
    }

    func testAppOwnedByAnotherAdministratorIsNotReplaceable() throws {
        let app = stateURL.appendingPathComponent("Some.app")
        XCTAssertTrue(AppUpdater.canReplaceApp(at: app), "not installed yet")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        XCTAssertTrue(AppUpdater.canReplaceApp(at: app))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: app.path)
        XCTAssertFalse(AppUpdater.canReplaceApp(at: app))
        XCTAssertFalse(AppUpdater.canReplaceApp(at: URL(fileURLWithPath: "/System/Applications/Calculator.app")))
    }

    func testChecksFreeSpace() {
        XCTAssertTrue(AppUpdater.hasRoom(for: 1, at: stateURL))
        XCTAssertFalse(AppUpdater.hasRoom(for: .max, at: stateURL))
    }

    // MARK: - Quitting for the update

    func testQuitsOnlyWhenNothingIsInProgress() async throws {
        let installer = try startInstaller()
        defer { installer.terminate() }
        let updater = AppUpdater()
        var busy = true, quits = 0
        updater.isBusy = { busy }
        updater.quit = { quits += 1 }

        updater.checkPostUpdateStatus()
        XCTAssertEqual(updater.state, .installing, "reopened during an update: follow it")
        XCTAssertTrue(files.contains("installer"), "the running installer still needs its files")
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertFalse(updater.isWaitingForIdle, "still checking")

        try write("1\n", to: "ready")
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(quits, 0, "left behind by another installer")

        try write("\(installer.processIdentifier)\n", to: "ready")
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(quits, 0)
        XCTAssertTrue(updater.isWaitingForIdle)

        busy = false
        try await wait { quits > 0 }

        try write("app_did_not_quit\n", to: "result")
        installer.terminate()
        try await wait { updater.state == .failed(.install(.appDidNotQuit)) }
        XCTAssertFalse(updater.isWaitingForIdle)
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

    func testLaunchIsConfirmedOnlyWhileTheInstallerWaitsForThisVersion() async throws {
        let updater = AppUpdater()
        try write(AppUpdater.currentVersion + "\n", to: "awaiting-launch")
        updater.confirmLaunch()
        XCTAssertEqual(files, ["awaiting-launch"], "no installer")

        let installer = try startInstaller()
        defer { installer.terminate() }
        try write("99.0\n", to: "awaiting-launch")
        updater.confirmLaunch()
        XCTAssertEqual(files, ["awaiting-launch", "installer"], "the previous version must not confirm the new one")

        try write(AppUpdater.currentVersion + "\n", to: "awaiting-launch")
        updater.checkPostUpdateStatus()
        XCTAssertEqual(files, ["awaiting-launch", "installer"], "not before it has run for a moment")
        try await wait { self.files.contains("launched") }
        XCTAssertEqual(try String(contentsOf: stateURL.appendingPathComponent("launched"), encoding: .utf8),
                       AppUpdater.currentVersion)
    }

    func testQuittingIsReportedOnlyToARunningInstaller() throws {
        let updater = AppUpdater()
        updater.appWillTerminate()
        XCTAssertEqual(files, [])

        let installer = try startInstaller()
        defer { installer.terminate() }
        try write(AppUpdater.currentVersion + "\n", to: "awaiting-launch")
        updater.appWillTerminate()
        XCTAssertEqual(files, ["awaiting-launch", "installer", "launched", "quitting.\(ProcessInfo.processInfo.processIdentifier)"])
    }

    func testLeftoversOfAnInterruptedInstallAreRemoved() throws {
        // The PID is in use, but not by an installer.
        try write("\(ProcessInfo.processInfo.processIdentifier)\n", to: "installer")
        try write("9.0\n", to: "awaiting-launch")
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

    func testAPreviousVersionThatWasPutBackStillKnowsTheUpdate() async throws {
        let suite = "AppUpdaterTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let feed = stateURL.appendingPathComponent("updates.json")
        try write(#"{"latest":"2.1","releases":[{"version":"1.0","date":"d","notes":"n"},{"version":"2.1","date":"d","notes":"n"}]}"#,
                  to: "updates.json")
        let new = AppState()
        await UpdateChecker(url: feed, defaults: defaults, currentVersion: "2.1").checkNow(appState: new)
        XCTAssertTrue(new.availableUpdates.isEmpty)

        let previous = AppState()
        UpdateChecker(url: feed, defaults: defaults, currentVersion: "2.0").restoreAvailableUpdates(appState: previous)
        XCTAssertEqual(previous.availableUpdates.map(\.version), ["2.1"])
        XCTAssertTrue(AppUpdater().canRetry(latest: previous.availableUpdates.first))
        XCTAssertFalse(AppUpdater().canRetry(latest: nil))
    }

    func testMalformedVersionsAreIgnored() async throws {
        let suite = "AppUpdaterTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let releases = ["9.0/../../x", "9", "9.0-beta", "", "2.1"]
            .map { #"{"version":"\#($0)","date":"d","notes":"n"}"# }.joined(separator: ",")
        try write(#"{"latest":"9","releases":[\#(releases)]}"#, to: "updates.json")
        let state = AppState()
        await UpdateChecker(url: stateURL.appendingPathComponent("updates.json"), defaults: defaults, currentVersion: "2.0")
            .checkNow(appState: state)
        XCTAssertEqual(state.availableUpdates.map(\.version), ["2.1"])
    }

    // MARK: - Helpers

    /// Stands in for the install script, which runs in /bin/bash.
    private func startInstaller() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "read"]
        process.standardInput = Pipe()
        try process.run()
        try write("\(process.processIdentifier)\n", to: "installer")
        return process
    }

    private func wait(line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(condition(), line: line)
    }

    private var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stateURL.path)) ?? []).sorted()
    }

    private func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: stateURL.appendingPathComponent(name))
    }

    private func release(_ version: String, sha: String?, url: String? = nil, size: String? = nil) throws -> UpdateInfo {
        let hash = (sha.map { ",\"cloud_dmg_sha256\":\"\($0)\"" } ?? "") + (url.map { ",\"cloud_dmg_url\":\"\($0)\"" } ?? "")
            + (size.map { ",\"cloud_dmg_size\":\($0)" } ?? "")
        return try JSONDecoder().decode(
            UpdateInfo.self, from: Data("{\"version\":\"\(version)\",\"date\":\"d\",\"notes\":\"n\"\(hash)}".utf8))
    }
}
