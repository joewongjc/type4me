import XCTest
@testable import Type4Me

/// Runs the real script against throwaway ad-hoc signed apps in a temporary
/// directory. `open` is replaced by a stub, so nothing is launched.
final class UpdateInstallScriptTests: XCTestCase {

    private static let bundleID = "com.type4me.updatertest"
    private static let adHocRequirement = "identifier \"\(bundleID)\""

    private var root: URL!
    private var appURL: URL { root.appendingPathComponent("Apps/Sample.app") }
    private var stateURL: URL { root.appendingPathComponent("state") }
    private var openLog: URL { root.appendingPathComponent("open.log") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString)")
        for name in ["Apps", "state", "bin"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try makeApp(at: appURL, version: "1.0")
        try stub("open", """
        echo "$1" >> '\(openLog.path)'
        [ "$1" = "$APP_PATH" ] && [ -n "${CONFIRM:-}" ] && printf '%s' "$CONFIRM" > "$STATE_DIR/launched"
        exit 0
        """)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Success

    func testReplacesTheAppAfterItQuitsAndTheNewVersionReportsIn() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), overrides: ["CONFIRM": "2.0"])

        XCTAssertTrue(run.askedToQuit)
        XCTAssertEqual(run.versionWhenAskedToQuit, "1.0", "must not touch the app while it runs")
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertEqual(opened, [appURL.path])
        XCTAssertEqual(leftovers, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    // MARK: - Rejected while the app is still running

    func testRejectsAnotherSigner() throws {
        let run = try install(dmg: makeDMG(version: "2.0"),
                              overrides: ["REQUIREMENT": UpdatePolicy.official.requirement])
        assertRejected(run, .wrongSigner)
    }

    func testRejectsAModifiedApp() throws {
        let dmg = try makeDMG(version: "2.0") { app in
            try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/Resources/data.txt"))
        }
        assertRejected(try install(dmg: dmg), .signatureInvalid)
    }

    func testRejectsAnAppThatIsNotNotarized() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), overrides: ["REQUIRE_NOTARIZED": "1"])
        assertRejected(run, .notNotarized)
    }

    func testRejectsAnotherBundleID() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), overrides: ["BUNDLE_ID": "com.type4me.other"])
        assertRejected(run, .wrongBundleID)
    }

    func testRejectsAVersionOtherThanTheAnnouncedOne() throws {
        assertRejected(try install(dmg: makeDMG(version: "1.5")), .wrongVersion)
    }

    func testRejectsADowngradeAndTheSameVersion() throws {
        assertRejected(try install(dmg: makeDMG(version: "0.9"), version: "0.9"), .notNewer)
        assertRejected(try install(dmg: makeDMG(version: "1.0.0"), version: "1.0.0"), .notNewer)
    }

    func testComparesVersionsNumerically() throws {
        try FileManager.default.removeItem(at: appURL)
        try makeApp(at: appURL, version: "1.9")
        let run = try install(dmg: makeDMG(version: "1.10"), version: "1.10", overrides: ["CONFIRM": "1.10"])
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "1.10")
    }

    func testReportsADiskImageThatCannotBeMounted() throws {
        assertRejected(try install(dmg: brokenDMG()), .mountFailed)
    }

    // MARK: - Failures after the app has quit

    func testReopensTheAppWhenItIsAlreadyGone() throws {
        let run = try install(dmg: brokenDMG(), appAlreadyQuit: true)
        XCTAssertEqual(run.reason, .mountFailed)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path])
    }

    func testRestoresThePreviousVersionWhenTheNewOneDoesNotLaunch() throws {
        let run = try install(dmg: makeDMG(version: "2.0"))
        XCTAssertEqual(run.reason, .launchFailed)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path, appURL.path])
        XCTAssertEqual(leftovers, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.appendingPathComponent("awaiting-launch").path))
    }

    func testRestoresThePreviousVersionWhenTheNewOneCannotBeMoved() throws {
        try stub("mv", #"case "$1" in */new.app) exit 1 ;; esac; exec /bin/mv "$@""#)
        let run = try install(dmg: makeDMG(version: "2.0"))
        XCTAssertEqual(run.reason, .replaceFailed)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path])
    }

    func testKeepsAndOpensThePreviousVersionWhenItCannotBePutBack() throws {
        try stub("mv", #"case "$1" in */new.app|*/previous.app) exit 1 ;; esac; exec /bin/mv "$@""#)
        let run = try install(dmg: makeDMG(version: "2.0"))
        XCTAssertEqual(run.reason, .restoreFailed)
        let kept = try XCTUnwrap(opened.first)
        XCTAssertTrue(kept.hasSuffix("/previous.app"), kept)
        XCTAssertEqual(version(of: URL(fileURLWithPath: kept)), "1.0")
    }

    func testLeavesARunningAppAloneWhenItDoesNotQuit() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), quits: false, overrides: ["QUIT_TIMEOUT": "1"])
        XCTAssertTrue(run.askedToQuit)
        XCTAssertEqual(run.reason, .appDidNotQuit)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [])
        XCTAssertEqual(leftovers, [])
    }

    func testCleansUpWhenInterrupted() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), quits: false, interrupt: true)
        XCTAssertEqual(run.reason, .unexpected)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(leftovers, [])
    }

    // MARK: - Contract with the app

    func testEveryReasonInTheScriptIsKnownToTheApp() throws {
        let pattern = try NSRegularExpression(pattern: #"\b(?:fail |REASON=)([a-z_]+)"#)
        let source = UpdateInstallScript.source
        let used = Set(pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).map {
            String(source[Range($0.range(at: 1), in: source)!])
        })
        XCTAssertEqual(used, Set(UpdateFailure.InstallReason.allCases.map(\.rawValue)))
    }

    // MARK: - Helpers

    private struct Run {
        var status: Int32
        var askedToQuit: Bool
        var versionWhenAskedToQuit: String?
        var reason: UpdateFailure.InstallReason?
    }

    private func install(
        dmg: URL, version: String = "2.0", appAlreadyQuit: Bool = false, quits: Bool = true,
        interrupt: Bool = false, overrides: [String: String] = [:]
    ) throws -> Run {
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/sleep")
        app.arguments = ["60"]
        try app.run()
        defer { app.terminate() }
        if appAlreadyQuit { app.terminate(); app.waitUntilExit() }

        let plan = UpdateInstallScript.Plan(
            appPID: app.processIdentifier, appPath: appURL.path, runningPath: appURL.path,
            dmgPath: dmg.path, version: version, stateDirectory: stateURL.path,
            policy: UpdatePolicy(bundleID: Self.bundleID, teamID: "NONE", requiresNotarization: false,
                                 fallbackInstallPath: appURL.path))
        let process = UpdateInstallScript.makeProcess(plan, overrides: [
            "PATH": root.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "REQUIREMENT": Self.adHocRequirement,
            "LAUNCH_TIMEOUT": "1",
        ].merging(overrides) { $1 })
        let output = Pipe()
        process.standardOutput = output
        try process.run()

        let asked = try output.fileHandleForReading.read(upToCount: 5) == Data("READY".utf8)
        let versionWhenAsked = asked ? installedVersion : nil
        if asked, quits { app.terminate() }
        if asked, interrupt { process.terminate() }
        process.waitUntilExit()

        let result = try? String(contentsOf: stateURL.appendingPathComponent("result"), encoding: .utf8)
        return Run(status: process.terminationStatus, askedToQuit: asked, versionWhenAskedToQuit: versionWhenAsked,
                   reason: result.flatMap { .init(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) })
    }

    private func assertRejected(_ run: Run, _ reason: UpdateFailure.InstallReason, line: UInt = #line) {
        XCTAssertEqual(run.reason, reason, line: line)
        XCTAssertFalse(run.askedToQuit, "the app must keep running", line: line)
        XCTAssertEqual(installedVersion, "1.0", line: line)
        XCTAssertEqual(opened, [], line: line)
        XCTAssertEqual(leftovers, [], line: line)
    }

    private var installedVersion: String? { version(of: appURL) }

    private func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    private var opened: [String] {
        ((try? String(contentsOf: openLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Working copies next to the app that should have been removed.
    private var leftovers: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: appURL.deletingLastPathComponent().path)) ?? [])
            .filter { $0 != "Sample.app" }
    }

    private func stub(_ name: String, _ body: String) throws {
        let url = root.appendingPathComponent("bin/\(name)")
        try "#!/bin/bash\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func makeApp(at url: URL, version: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: url.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: url.appendingPathComponent("Contents/MacOS/Sample").path)
        try Data("original".utf8).write(to: url.appendingPathComponent("Contents/Resources/data.txt"))
        let info: NSDictionary = [
            "CFBundleIdentifier": Self.bundleID, "CFBundleExecutable": "Sample",
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version,
        ]
        try info.write(to: url.appendingPathComponent("Contents/Info.plist"))
        try run("/usr/bin/codesign", "--force", "--sign", "-", url.path)
    }

    private func makeDMG(version: String, tamper: (URL) throws -> Void = { _ in }) throws -> URL {
        let folder = root.appendingPathComponent("dmg-\(UUID().uuidString)")
        let app = folder.appendingPathComponent("Sample.app")
        try makeApp(at: app, version: version)
        try tamper(app)
        let dmg = folder.appendingPathExtension("dmg")
        try run("/usr/bin/hdiutil", "create", "-quiet", "-volname", "Sample", "-srcfolder", folder.path, dmg.path)
        return dmg
    }

    private func brokenDMG() throws -> URL {
        let url = root.appendingPathComponent("broken.dmg")
        try Data("not a disk image".utf8).write(to: url)
        return url
    }

    private func run(_ tool: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, tool)
    }
}
