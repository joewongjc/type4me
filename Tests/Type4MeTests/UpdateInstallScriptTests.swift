import XCTest
@testable import Type4Me

/// Runs the real script against throwaway ad-hoc signed apps in a temporary
/// directory. `open` is replaced by a stub; where a test needs a running app, the
/// stub starts its executable, which only sleeps.
final class UpdateInstallScriptTests: XCTestCase {

    private static let bundleID = "com.type4me.updatertest"
    private static let adHocRequirement = "identifier \"\(bundleID)\""

    private var root: URL!
    private var appURL: URL!
    private var stateURL: URL { root.appendingPathComponent("state") }
    private var readerURL: URL { root.appendingPathComponent("bin/reader") }
    private var openLog: URL { root.appendingPathComponent("open.log") }

    /// `Sample <seconds> [stubborn]` sleeps, and may ignore SIGTERM.
    /// `reader <seconds> <file>` is the same program under another name and maps the
    /// file into memory, like Spotlight or a virus scanner.
    private static let executable = Result<URL, Error> {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("updater-sample-\(getpid())")
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        clang.arguments = ["-x", "c", "-o", url.path, "-"]
        let source = Pipe()
        clang.standardInput = source
        try clang.run()
        source.fileHandleForWriting.write(Data("""
        #include <fcntl.h>
        #include <signal.h>
        #include <stdlib.h>
        #include <string.h>
        #include <sys/mman.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            if (argc > 2 && !strcmp(argv[2], "stubborn")) signal(SIGTERM, SIG_IGN);
            else if (argc > 2) {
                volatile char *file = mmap(0, 4096, PROT_READ, MAP_PRIVATE, open(argv[2], O_RDONLY), 0);
                if (file == MAP_FAILED || !*file) return 1;
            }
            return argc > 1 ? sleep(atoi(argv[1])) : 0;
        }
        """.utf8))
        source.fileHandleForWriting.closeFile()
        clang.waitUntilExit()
        return url
    }

    override class func tearDown() {
        if let url = try? executable.get() { try? FileManager.default.removeItem(at: url) }
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString)")
        for name in ["Apps", "state", "bin"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        appURL = root.appendingPathComponent("Apps/Sample.app")
        try FileManager.default.copyItem(at: Self.executable.get(), to: readerURL)
        try makeApp(at: appURL, version: "1.0")
        // The new version is opened with `open -W`, which returns when it exits.
        try stub("open", """
        app="${@: -1}"
        echo "$app" >> '\(openLog.path)'
        [ "$1" = -W ] || exit 0
        [ -z "${CONFIRM:-}" ] || printf '%s' "$CONFIRM" > "$STATE_DIR/launched"
        eval "${ON_LAUNCH:-}"
        """)
    }

    private static let start = #""$app/Contents/MacOS/Sample""#

    override func tearDown() {
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        kill.arguments = ["-KILL", "-f", root.lastPathComponent]
        try? kill.run()
        kill.waitUntilExit()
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

    func testRejectsADiskImageFromAnotherSignerWithoutMountingIt() throws {
        try stub("hdiutil", "touch '\(root.path)/mounted'")
        let run = try install(dmg: makeDMGWithoutVolume(),
                              overrides: ["DMG_REQUIREMENT": UpdatePolicy.official.teamRequirement])
        assertRejected(run, .wrongSigner)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("mounted").path))
    }

    func testRejectsTheOtherEdition() throws {
        assertRejected(try install(dmg: makeDMG(version: "2.0"), overrides: ["IS_LOCAL": "1"]), .wrongVariant)
    }

    func testRejectsAVersionForANewerSystem() throws {
        assertRejected(try install(dmg: makeDMG(version: "2.0", minimumSystem: "99.0")), .systemTooOld)
    }

    func testReportsADiskImageThatCannotBeMounted() throws {
        assertRejected(try install(dmg: makeDMGWithoutVolume()), .mountFailed)
    }

    // MARK: - A disk image that cannot be detached

    private var hdiutilLog: URL { root.appendingPathComponent("hdiutil.log") }

    /// Records every call and runs the real tool. `onAttach` and `onDetach` run
    /// after it, with the image's device in `$device` and the exit code in `$status`.
    private func wrapHdiutil(onAttach: String = "", onDetach: String = "", otherwise: String = "") throws {
        try stub("hdiutil", """
        root='\(root.path)'
        case "$1" in
        attach)
            /usr/bin/hdiutil "$@" > "$root/attached"; status=$?
            device=$(grep -o '^/dev/disk[0-9]*' "$root/attached" | head -1)
            echo "$device" > "$root/device"
            \(onAttach)
            cat "$root/attached"
            exit $status ;;
        detach)
            echo "$*" >> '\(hdiutilLog.path)'
            device=$(cat "$root/device")
            \(otherwise)
            /usr/bin/hdiutil "$@"; status=$?
            \(onDetach)
            exit $status ;;
        esac
        \(otherwise)
        exec /usr/bin/hdiutil "$@"
        """)
    }

    /// Reads the device until `release` exists, like a program that checks new disks.
    private static let holdDevice = """
    (exec 7<"$device"; while [ ! -e "$root/release" ]; do sleep 0.1; done) >/dev/null 2>&1 &
    sleep 0.3
    """

    private func release() throws { try Data().write(to: root.appendingPathComponent("release")) }

    private var detachCalls: [String] {
        ((try? String(contentsOf: hdiutilLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func isAttached(_ dmg: URL) -> Bool {
        lines(of: "/usr/bin/hdiutil", "info").contains { $0.hasPrefix("image-path") && $0.contains(dmg.lastPathComponent) }
    }

    private func attachedDevice() throws -> String {
        try String(contentsOf: root.appendingPathComponent("device"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testDetachesByDeviceWhenItWasInUse() throws {
        try wrapHdiutil(onAttach: Self.holdDevice, onDetach: """
        echo "$status" >> "$root/statuses"
        case "$*" in *" $device") touch "$root/release"; sleep 0.3 ;; esac
        """)
        let dmg = try makeDMG(version: "2.0")
        defer { try? release(); try? detachImage(dmg) }
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0"])

        let mount = stateURL.appendingPathComponent("mount").path, device = try attachedDevice()
        XCTAssertEqual(Array(detachCalls.prefix(3)),
                       ["detach \(mount)", "detach -force \(device)", "detach -force \(device)"])
        let statuses = try String(contentsOf: root.appendingPathComponent("statuses"), encoding: .utf8).split(separator: "\n")
        XCTAssertNotEqual(statuses.first, "0", "the device was not in use, so this shows nothing")
        XCTAssertEqual(statuses.last, "0")
        XCTAssertFalse(isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    func testUpdatesAndKeepsTheLogWhenTheImageCannotBeDetached() throws {
        try wrapHdiutil(onAttach: Self.holdDevice)
        let dmg = try makeDMG(version: "2.0")
        defer { try? release(); Thread.sleep(forTimeInterval: 0.5); try? detachImage(dmg) }
        let start = Date()
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0", "DETACH_TIMEOUT": "6"])

        XCTAssertLessThan(Date().timeIntervalSince(start), 45)
        XCTAssertTrue(isAttached(dmg), "the device was not in use, so this shows nothing")
        XCTAssertEqual(run.status, 0)
        XCTAssertNil(run.reason)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertEqual(opened, [appURL.path])
        XCTAssertEqual(leftovers, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stateURL.path), ["update.log"])
        let log = try String(contentsOf: stateURL.appendingPathComponent("update.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("still attached as \(try attachedDevice())."), log)
        XCTAssertTrue(log.contains("SUCCESS"), log)
    }

    func testDoesNotWaitForeverForDetaching() throws {
        try wrapHdiutil(otherwise: "[ \"$1\" = attach ] || exec sleep 600")
        let dmg = try makeDMG(version: "2.0")
        defer { try? detachImage(dmg) }
        let start = Date()
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0", "DETACH_TIMEOUT": "6"])
        XCTAssertLessThan(Date().timeIntervalSince(start), 45)
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
    }

    /// Ours is gone although detaching reported an error, and the system gave its
    /// device name to an image the user opened.
    func testLeavesAnotherImageAloneThatGotTheSameDevice() throws {
        try wrapHdiutil(onDetach: "status=16", otherwise: """
        if [ "$1" = info ]; then
            printf 'image-path      : /Users/someone/Downloads/Other.dmg\\n%s\\tGUID_partition_scheme\\t\\n' "$(cat "$root/device")"
            exit 0
        fi
        """)
        let dmg = try makeDMG(version: "2.0")
        defer { try? detachImage(dmg) }
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0"])
        XCTAssertFalse(detachCalls.isEmpty)
        XCTAssertEqual(detachCalls.filter { $0.contains("/dev/") }, [])
        XCTAssertFalse(isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
    }

    // MARK: - Failures after the app has quit

    func testReopensTheAppWhenItIsAlreadyGone() throws {
        let run = try install(dmg: makeDMGWithoutVolume(), appAlreadyQuit: true)
        XCTAssertEqual(run.reason, .mountFailed)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path])
    }

    func testRestoresThePreviousVersionSoonAfterTheNewOneCrashes() throws {
        let start = Date()
        let run = try install(dmg: makeDMG(version: "2.0"), overrides: ["LAUNCH_TIMEOUT": "60"])
        XCTAssertEqual(run.reason, .launchFailed)
        XCTAssertLessThan(Date().timeIntervalSince(start), 40)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path, appURL.path])
        XCTAssertEqual(leftovers, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.appendingPathComponent("awaiting-launch").path))
    }

    func testRestoresThePreviousVersionWhenTheNewOneQuitsAfterAFewSeconds() throws {
        let run = try install(dmg: makeDMG(version: "2.0"),
                              overrides: ["LAUNCH_TIMEOUT": "60", "ON_LAUNCH": "\(Self.start) 2"])
        XCTAssertEqual(run.reason, .launchFailed)
        XCTAssertEqual(installedVersion, "1.0")
    }

    // MARK: - A new version that works must stay

    private func assertStays(_ onLaunch: String, timeout: Int, line: UInt = #line) throws {
        let run = try install(dmg: makeDMG(version: "2.0"),
                              overrides: ["LAUNCH_TIMEOUT": "\(timeout)", "ON_LAUNCH": onLaunch])
        XCTAssertEqual(run.status, 0, line: line)
        XCTAssertNil(run.reason, line: line)
        XCTAssertEqual(installedVersion, "2.0", line: line)
        XCTAssertEqual(leftovers, [], line: line)
        XCTAssertEqual(running(appURL).count, 1, line: line)
    }

    func testKeepsANewVersionThatRunsButNeverReportsIn() throws {
        try assertStays("\(Self.start) 60", timeout: 3)
    }

    func testKeepsANewVersionThatAppearsLate() throws {
        try assertStays("sleep 12; \(Self.start) 60", timeout: 15)
    }

    func testKeepsASlowNewVersionWhileAnotherProgramReadsItsFile() throws {
        try assertStays(#"reader 3 "$app/Contents/MacOS/Sample" >/dev/null 2>&1 & sleep 16; "# + "\(Self.start) 60", timeout: 30)
    }

    /// As long as `open -W` waits, the system does not consider the app gone.
    func testKeepsANewVersionThatIsReplacedByAnotherProcess() throws {
        try assertStays("\(Self.start) 1; sleep 13; \(Self.start) 60", timeout: 30)
    }

    func testKeepsANewVersionAlthoughOpeningReportedAnError() throws {
        try assertStays("mkdir \"$STATE_DIR/once\" && { (sleep 2; \(Self.start) 60) >/dev/null 2>&1 & }; exit 1", timeout: 9)
    }

    func testKeepsANewVersionInAFolderWithSpacesAndChinese() throws {
        try moveApp(to: "应用 程序/示例 App.app")
        try assertStays("\(Self.start) 60", timeout: 3)
    }

    func testKeepsANewVersionWhenInterruptedWhileItStarts() throws {
        // `open` was started by the script, which is its parent.
        try assertStays("\(Self.start) 60 & sleep 1; kill -TERM $PPID; wait", timeout: 60)
    }

    // MARK: - Two versions never run side by side

    func testEndsTheNewVersionBeforeRestoringEvenIfItIgnoresTheRequest() throws {
        // Opened by someone and damaged between the swap and the second check.
        try stub("mv", """
        /bin/mv "$@" || exit 1
        case "$1" in */new.app)
            "$2/Contents/MacOS/Sample" 60 stubborn >/dev/null 2>&1 &
            reader 60 "$2/Contents/MacOS/Sample" >/dev/null 2>&1 &
            sleep 0.5
            echo changed > "$2/Contents/Resources/data.txt"
        esac
        """)
        try moveApp(to: "应用 程序/示例 App.app")
        let run = try install(dmg: makeDMG(version: "2.0"))
        XCTAssertEqual(run.reason, .signatureInvalid)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(running(appURL), [])
        XCTAssertEqual(processNames(), ["reader"], "the new version must have ended, but nothing else")
        XCTAssertEqual(opened, [appURL.path])
    }

    func testRejectsACopyThatChangedWhileWaitingForTheAppToQuit() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), whenAsked: {
            let copy = try XCTUnwrap(self.leftovers.first)
            try Data("changed".utf8).write(to: self.appURL.deletingLastPathComponent()
                .appendingPathComponent(copy).appendingPathComponent("new.app/Contents/Resources/data.txt"))
        })
        XCTAssertEqual(run.reason, .signatureInvalid)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path], "only the previous version is opened")
        XCTAssertEqual(leftovers, [])
    }

    func testWaitsForAnInstanceOpenedInTheMeantime() throws {
        let second = try startInstalledApp()
        var versionWhileSecondRan: String?
        // The minute for an instance that is quitting is not for this one.
        let run = try install(dmg: makeDMG(version: "2.0"), marksQuitting: true,
                              overrides: ["CONFIRM": "2.0", "EXIT_TIMEOUT": "1"], afterQuit: {
            Thread.sleep(forTimeInterval: 4)
            versionWhileSecondRan = self.installedVersion
            second.terminate()
        })
        XCTAssertEqual(versionWhileSecondRan, "1.0")
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
    }

    func testDoesNotWaitForAProgramThatOnlyReadsTheApp() throws {
        let reader = Process()
        reader.executableURL = readerURL
        reader.arguments = ["60", appURL.appendingPathComponent("Contents/MacOS/Sample").path]
        try reader.run()
        let run = try install(dmg: makeDMG(version: "2.0"), overrides: ["CONFIRM": "2.0", "QUIT_TIMEOUT": "4"])
        XCTAssertNil(run.reason)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertTrue(reader.isRunning)
    }

    func testEndsAnOldVersionThatHangsWhileQuitting() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), quits: false, stubborn: true, marksQuitting: true,
                              overrides: ["CONFIRM": "2.0", "EXIT_TIMEOUT": "1"])
        XCTAssertNil(run.reason)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertEqual(processNames(), [])
    }

    /// The first instance quit and its PID went to another program, while the
    /// installer still waits for a second instance.
    func testLeavesAProgramAloneThatGotThePIDOfTheApp() throws {
        let second = try startInstalledApp()
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["600"]
        try unrelated.run()
        defer { unrelated.terminate() }
        let run = try install(dmg: makeDMG(version: "2.0"), app: unrelated, quits: false, marksQuitting: true,
                              overrides: ["CONFIRM": "2.0", "EXIT_TIMEOUT": "1"], whenAsked: {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { second.terminate() }
        })
        XCTAssertNil(run.reason)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertTrue(unrelated.isRunning)
    }

    func testReopensTheAppWhenInterruptedWhileItQuits() throws {
        let run = try install(dmg: makeDMG(version: "2.0"), quits: false, stubborn: true, marksQuitting: true, interrupt: true)
        XCTAssertEqual(run.reason, .unexpected)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path], "an instance that is quitting shows nothing")
    }

    func testRestoresWhenThePreviousVersionIsOpenedDuringTheSwap() throws {
        try stub("mv", """
        case "$2" in */previous.app) "$1/Contents/MacOS/Sample" 60 >/dev/null 2>&1 & sleep 0.5 ;; esac
        exec /bin/mv "$@"
        """)
        let run = try install(dmg: makeDMG(version: "2.0"), overrides: ["CONFIRM": "2.0"])
        XCTAssertEqual(run.reason, .appDidNotQuit)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [], "it is already running")
        XCTAssertEqual(running(appURL).count, 1)
    }

    // MARK: - Files that cannot be moved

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
        dmg: URL, version: String = "2.0", app other: Process? = nil, appAlreadyQuit: Bool = false, quits: Bool = true,
        stubborn: Bool = false, marksQuitting: Bool = false, interrupt: Bool = false, overrides: [String: String] = [:],
        whenAsked: () throws -> Void = {}, afterQuit: () throws -> Void = {}
    ) throws -> Run {
        let app = try other ?? startInstalledApp(arguments: stubborn ? ["600", "stubborn"] : ["60"])
        defer { if other == nil { kill(app.processIdentifier, SIGKILL) } }
        if appAlreadyQuit { app.terminate(); app.waitUntilExit() }

        let plan = UpdateInstallScript.Plan(
            appPID: app.processIdentifier, appName: "Sample", appPath: appURL.path, runningPath: appURL.path,
            dmgPath: dmg.path, version: version, stateDirectory: stateURL.path, isLocal: false,
            policy: UpdatePolicy(bundleID: Self.bundleID, teamID: "NONE", requiresNotarization: false,
                                 fallbackInstallPath: appURL.path))
        let process = UpdateInstallScript.makeProcess(plan, overrides: [
            "PATH": root.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "REQUIREMENT": Self.adHocRequirement,
            "DMG_REQUIREMENT": Self.adHocRequirement,
            "LAUNCH_TIMEOUT": "1",
        ].merging(overrides) { $1 })
        try process.run()
        // Ends the script as if interrupted, which no test here takes for a success.
        let limit = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: limit)
        defer { limit.cancel() }

        let ready = stateURL.appendingPathComponent("ready")
        func isAsked() -> Bool {
            (try? String(contentsOf: ready, encoding: .utf8)) == "\(process.processIdentifier)\n"
        }
        while process.isRunning, !isAsked(), !appAlreadyQuit { usleep(20_000) }
        let asked = isAsked()
        let versionWhenAsked = asked ? installedVersion : nil
        if asked { try whenAsked() }
        if asked, marksQuitting {
            try Data().write(to: stateURL.appendingPathComponent("quitting.\(app.processIdentifier)"))
        }
        if asked, quits { app.terminate(); try afterQuit() }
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

    private func startInstalledApp(arguments: [String] = ["60"]) throws -> Process {
        let app = Process()
        app.executableURL = appURL.appendingPathComponent("Contents/MacOS/Sample")
        app.arguments = arguments
        try app.run()
        return app
    }

    private func moveApp(to path: String) throws {
        let old = appURL!
        appURL = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: appURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: old, to: appURL)
    }

    /// Processes that run this bundle's executable.
    private func running(_ app: URL) -> [String] {
        lines(of: "/usr/sbin/lsof", "-w", "-t", "-a", "-d", "txt", "--",
              app.appendingPathComponent("Contents/MacOS/Sample").path)
    }

    /// The programs still running from this test's directory.
    private func processNames() -> [String] {
        lines(of: "/usr/bin/pgrep", "-f", root.lastPathComponent).flatMap { lines(of: "/bin/ps", "-ww", "-o", "comm=", "-p", $0) }
            .map { ($0 as NSString).lastPathComponent }
    }

    private func lines(of tool: String, _ arguments: String...) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try? process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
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
            .filter { $0 != appURL.lastPathComponent }
    }

    private func stub(_ name: String, _ body: String) throws {
        let url = root.appendingPathComponent("bin/\(name)")
        try "#!/bin/bash\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func makeApp(at url: URL, version: String, minimumSystem: String = "14.0") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: url.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try fm.copyItem(at: Self.executable.get(), to: url.appendingPathComponent("Contents/MacOS/Sample"))
        try Data("original".utf8).write(to: url.appendingPathComponent("Contents/Resources/data.txt"))
        let info: NSDictionary = [
            "CFBundleIdentifier": Self.bundleID, "CFBundleExecutable": "Sample",
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version,
            "LSMinimumSystemVersion": minimumSystem,
        ]
        try info.write(to: url.appendingPathComponent("Contents/Info.plist"))
        try run("/usr/bin/codesign", "--force", "--sign", "-", url.path)
    }

    private func makeDMG(version: String, minimumSystem: String = "14.0", tamper: (URL) throws -> Void = { _ in }) throws -> URL {
        let folder = root.appendingPathComponent("dmg-\(UUID().uuidString)")
        let app = folder.appendingPathComponent("Sample.app")
        try makeApp(at: app, version: version, minimumSystem: minimumSystem)
        try tamper(app)
        let dmg = folder.appendingPathExtension("dmg")
        try run("/usr/bin/hdiutil", "create", "-quiet", "-volname", "Sample", "-srcfolder", folder.path, dmg.path)
        try detachImage(dmg)
        try signDMG(dmg)
        return dmg
    }

    /// `hdiutil create` sometimes leaves its image attached when several run at once.
    private func detachImage(_ dmg: URL) throws {
        var isOurs = false
        for line in lines(of: "/usr/bin/hdiutil", "info") {
            if line.hasPrefix("image-path") { isOurs = line.contains(dmg.lastPathComponent) }
            if isOurs, line.hasPrefix("/dev/disk"), let disk = line.split(whereSeparator: \.isWhitespace).first {
                return try run("/usr/bin/hdiutil", "detach", "-quiet", String(disk))
            }
        }
    }

    private func signDMG(_ dmg: URL) throws {
        try run("/usr/bin/codesign", "--sign", "-", "--identifier", Self.bundleID, dmg.path)
    }

    private func makeDMGWithoutVolume() throws -> URL {
        let raw = root.appendingPathComponent("raw.img"), dmg = root.appendingPathComponent("empty.dmg")
        try Data(count: 1 << 20).write(to: raw)
        try run("/usr/bin/hdiutil", "convert", "-quiet", raw.path, "-format", "UDZO", "-o", dmg.path)
        try signDMG(dmg)
        return dmg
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
