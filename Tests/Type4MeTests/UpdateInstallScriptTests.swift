import XCTest
@testable import Type4Me

/// Runs the real script against throwaway ad-hoc signed apps in a temporary
/// directory. `open` is replaced by a stub; where a test needs a running app, the
/// stub starts its executable, which only sleeps.
///
/// Other tests and builds often keep the Mac busy, so no test may depend on how long
/// anything takes: wait for what has to happen first, and count how long the script
/// slept (`recordSleeps`) to show that it did not wait too long. A busy Mac makes
/// everything slower, but never makes the script sleep more often.
final class UpdateInstallScriptTests: XCTestCase {

    private static let bundleID = "com.type4me.updatertest"
    private static let adHocRequirement = "identifier \"\(bundleID)\""

    private var root: URL!
    private var appURL: URL!
    private var stateURL: URL { root.appendingPathComponent("state") }
    private var readerURL: URL { root.appendingPathComponent("bin/reader") }
    private var openLog: URL { root.appendingPathComponent("open.log") }

    /// Seconds longer than any test takes, for whatever must not end by itself. Not much
    /// longer, because a test run that is killed leaves its programs behind.
    private static let forever = "3600"

    /// `Sample <seconds> [stubborn [<file>]]` sleeps, and may ignore SIGTERM. It creates
    /// the file once it does.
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
            if (argc > 2 && !strcmp(argv[2], "stubborn")) {
                signal(SIGTERM, SIG_IGN);
                if (argc > 3) close(open(argv[3], O_CREAT | O_WRONLY, 0600));
            } else if (argc > 2) {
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
        // The real tool, but it only attaches, lists, and detaches images from this test's
        // directory, also if the script gets it wrong: the Mac has others, and device names
        // are used again.
        try stub("real-hdiutil", """
        root='\(root.path)'
        for target in "$@"; do :; done
        case "$1 $target" in
        "attach "*|"info "*|"detach $root/"*) ;;
        "detach "*)
            for attempt in 1 2 3; do
                image=$(/usr/bin/hdiutil info | awk -v device="$target" '
                    /^=====/ { image = "an image without a path" }
                    /^image-path/ { image = $0 }
                    $1 == device { found = image }
                    END { print found }')
                [ -z "$image" ] || break
                /bin/sleep 0.2
            done
            case "$image" in
            *'/\(root.lastPathComponent)/'*) ;;
            "") echo "$target is not attached." >&2; exit 1 ;;
            *) echo "$* would detach $image" | tee -a "$root/not-ours" >&2; exit 1 ;;
            esac ;;
        *) echo "$* is not allowed" | tee -a "$root/not-ours" >&2; exit 1 ;;
        esac
        exec /usr/bin/hdiutil "$@"
        """)
        try stub("hdiutil", "exec real-hdiutil \"$@\"")
        try stubSleep()
        // The new version is opened with `open -W`, which returns when it exits.
        try stub("open", """
        app="${@: -1}"
        echo "$app" >> '\(openLog.path)'
        [ "$1" = -W ] || exit 0
        [ -z "${CONFIRM:-}" ] || printf '%s' "$CONFIRM" > "$STATE_DIR/launched"
        # Reports in once the new version runs, not before.
        report_in() { until_used_by Sample "$app"; printf '%s' "$EXPECTED_VERSION" > "$STATE_DIR/launched"; }
        eval "${ON_LAUNCH:-}"
        """)
    }

    /// Runs the opened app until the test ends.
    private static let start = #""$app/Contents/MacOS/Sample" \#(forever)"#

    override func tearDown() {
        let notOurs = try? String(contentsOf: root.appendingPathComponent("not-ours"), encoding: .utf8)
        XCTAssertNil(notOurs, "tried something that could detach an image that is not from this test")
        if testRun?.hasSucceeded == false, let log = try? updateLog() { print("update.log of \(name):\n\(log)") }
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
            real-hdiutil "$@" > "$root/attached"; status=$?
            device=$(grep -o '^/dev/disk[0-9]*' "$root/attached" | head -1)
            echo "$device" > "$root/device"
            if [ $status = 0 ]; then
                :
                \(onAttach)
            fi
            cat "$root/attached"
            exit $status ;;
        detach)
            echo "$*" >> '\(hdiutilLog.path)'
            device=$(cat "$root/device")
            \(otherwise)
            real-hdiutil "$@"; status=$?
            \(onDetach)
            exit $status ;;
        esac
        \(otherwise)
        exec real-hdiutil "$@"
        """)
    }

    /// Reads the device until `release` exists, like a program that checks new disks.
    /// `held` exists for as long as it does.
    private static let holdDevice = """
    hold() { exec 7<"$device"; }
    (
        wait_for 300 hold
        touch "$root/held"
        wait_for 1000 [ -e "$root/release" ]
        exec 7<&-
        rm "$root/held"
    ) >/dev/null 2>&1 &
    wait_for 300 [ -e "$root/held" ]
    """

    private func release() throws { try Data().write(to: root.appendingPathComponent("release")) }

    private var detachCalls: [String] {
        ((try? String(contentsOf: hdiutilLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func isAttached(_ dmg: URL) throws -> Bool { try device(of: dmg) != nil }

    private func attachedDevice() throws -> String {
        try String(contentsOf: root.appendingPathComponent("device"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testDetachesByDeviceWhenItWasInUse() throws {
        try wrapHdiutil(onAttach: Self.holdDevice, onDetach: """
        echo "$status" >> "$root/statuses"
        case "$*" in *" $device") touch "$root/release"; wait_for 300 [ ! -e "$root/held" ] ;; esac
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
        XCTAssertFalse(try isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    func testUpdatesAndKeepsTheLogWhenTheImageCannotBeDetached() throws {
        try wrapHdiutil(onAttach: Self.holdDevice)
        let dmg = try makeDMG(version: "2.0")
        defer { try? release(); try? detachImage(dmg) }
        try recordSleeps()
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0", "DETACH_TIMEOUT": "20"])

        // 20 seconds before the update and 5 after it.
        XCTAssertLessThan(try secondsSleptWhileDetaching(), 27)
        XCTAssertTrue(try isAttached(dmg), "the device was not in use, so this shows nothing")
        XCTAssertEqual(run.status, 0)
        XCTAssertNil(run.reason)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertEqual(opened, [appURL.path])
        XCTAssertEqual(leftovers, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stateURL.path), ["update.log"])
        let log = try updateLog()
        XCTAssertTrue(log.contains("may still be attached as \(try attachedDevice())."), log)
        XCTAssertTrue(log.contains("SUCCESS"), log)
    }

    func testDoesNotWaitForeverForDetaching() throws {
        try wrapHdiutil(otherwise: "[ \"$1\" = attach ] || wait_for \(Self.forever) false")
        let dmg = try makeDMG(version: "2.0")
        defer { try? detachImage(dmg) }
        try recordSleeps()
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0", "DETACH_TIMEOUT": "6"])
        // 6 seconds before the update and 5 after it.
        XCTAssertLessThan(try secondsSleptWhileDetaching(), 13)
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
        XCTAssertFalse(try isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
    }

    /// While other images come and go, the system's list is sometimes incomplete.
    func testDetachesByDeviceAlthoughTheListLeftTheImageOutOnce() throws {
        try wrapHdiutil(onAttach: Self.holdDevice, onDetach: """
        case "$*" in *" $device") touch "$root/release"; wait_for 300 [ ! -e "$root/held" ] ;; esac
        """, otherwise: """
        if [ "$1" = info ] && mkdir "$root/left-out"; then
            real-hdiutil info | awk -v device="$(cat "$root/device")" 'index($1, device) != 1'
            exit 0
        fi
        """)
        let dmg = try makeDMG(version: "2.0")
        defer { try? release(); try? detachImage(dmg) }
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0"])

        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("left-out").path))
        XCTAssertTrue(try XCTUnwrap(detachCalls.last).hasSuffix(" " + attachedDevice()))
        XCTAssertFalse(try isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    /// Unlike above, there still is a device of that name.
    func testLeavesADeviceAloneThatIsListedForAnotherImage() throws {
        try wrapHdiutil(onAttach: Self.holdDevice, otherwise: """
        if [ "$1" = info ]; then
            [ ! -e "$(cat "$root/device")" ] || touch "$root/still-there"
            printf 'image-path      : /Users/someone/Downloads/Other.dmg\\n%s\\tGUID_partition_scheme\\t\\n' "$(cat "$root/device")"
            exit 0
        fi
        """)
        let dmg = try makeDMG(version: "2.0")
        defer { try? release(); try? detachImage(dmg) }
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("still-there").path))
        XCTAssertFalse(detachCalls.isEmpty)
        XCTAssertEqual(detachCalls.filter { $0.contains("/dev/") }, [])
        XCTAssertTrue(try isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
    }

    /// The device can be anything then, such as a USB drive that got the name.
    func testLeavesADeviceAloneThatIsNeverListed() throws {
        try wrapHdiutil(onAttach: Self.holdDevice, otherwise: """
        if [ "$1" = info ]; then
            real-hdiutil info | awk -v device="$(cat "$root/device")" 'index($1, device) != 1'
            exit 0
        fi
        """)
        let dmg = try makeDMG(version: "2.0")
        defer { try? release(); try? detachImage(dmg) }
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0", "DETACH_TIMEOUT": "3"])
        XCTAssertFalse(detachCalls.isEmpty)
        XCTAssertEqual(detachCalls.filter { $0.contains("/dev/") }, [])
        XCTAssertTrue(try isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertNil(run.reason)
        XCTAssertEqual(installedVersion, "2.0")
        let log = try updateLog()
        XCTAssertTrue(log.contains("may still be attached as \(try attachedDevice())."), log)
    }

    /// The image listed before it is ours, and has no device any more.
    func testLeavesADeviceAloneThatIsListedWithoutAnImagePath() throws {
        try wrapHdiutil(onAttach: Self.holdDevice, otherwise: """
        if [ "$1" = info ]; then
            touch "$root/looked"
            printf '=====\\nimage-path      : %s\\n=====\\nimage-type      : read-only disk image\\n%s\\tGUID_partition_scheme\\t\\n' "$DMG_PATH" "$(cat "$root/device")"
            exit 0
        fi
        """)
        let dmg = try makeDMG(version: "2.0")
        defer { try? release(); try? detachImage(dmg) }
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0", "DETACH_TIMEOUT": "3"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("looked").path))
        XCTAssertEqual(detachCalls.filter { $0.contains("/dev/") }, [])
        XCTAssertTrue(try isAttached(dmg))
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
    }

    /// Detaching reported an error, but nothing has the device's name any more.
    func testDoesNotWaitForAnImageThatIsGone() throws {
        try wrapHdiutil(onDetach: "status=16")
        let dmg = try makeDMG(version: "2.0")
        defer { try? detachImage(dmg) }
        try recordSleeps()
        let run = try install(dmg: dmg, overrides: ["CONFIRM": "2.0"])
        // It sleeps for 0.5 seconds each time before it looks again. Another image can get
        // the name and be left out of the list, so a few are fine.
        let slept = try String(contentsOf: root.appendingPathComponent("sleeps"), encoding: .utf8)
        XCTAssertLessThanOrEqual(slept.components(separatedBy: "0.5\n").count - 1, 3)
        XCTAssertFalse(detachCalls.isEmpty)
        XCTAssertEqual(detachCalls.filter { $0.contains("/dev/") }, [])
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(installedVersion, "2.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    // MARK: - Failures after the app has quit

    func testReopensTheAppWhenItIsAlreadyGone() throws {
        let run = try install(dmg: makeDMGWithoutVolume(), appAlreadyQuit: true)
        XCTAssertEqual(run.reason, .mountFailed)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path])
    }

    func testRestoresThePreviousVersionSoonAfterTheNewOneCrashes() throws {
        try recordSleeps()
        let run = try install(dmg: makeDMG(version: "2.0"))
        XCTAssertEqual(run.reason, .launchFailed)
        // It gives up 10 seconds after the new version was gone, sleeping 0.3 at a time.
        let sinceExit = try updateLog().components(separatedBy: "The system reports that the new version has exited.")
        XCTAssertEqual(sinceExit.count, 2)
        XCTAssertLessThanOrEqual(try XCTUnwrap(sinceExit.last).components(separatedBy: "slept 0.3\n").count - 1, 35)
        XCTAssertEqual(installedVersion, "1.0")
        XCTAssertEqual(opened, [appURL.path, appURL.path])
        XCTAssertEqual(leftovers, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.appendingPathComponent("awaiting-launch").path))
    }

    func testRestoresThePreviousVersionWhenTheNewOneQuitsAfterAFewSeconds() throws {
        let run = try install(dmg: makeDMG(version: "2.0"),
                              overrides: ["ON_LAUNCH": #""$app/Contents/MacOS/Sample" 2"#])
        XCTAssertEqual(run.reason, .launchFailed)
        XCTAssertEqual(installedVersion, "1.0")
    }

    // MARK: - A new version that works must stay

    /// Without a timeout, the new version has to report in.
    private func assertStays(_ onLaunch: String, timeout: String = forever, line: UInt = #line) throws {
        let run = try install(dmg: makeDMG(version: "2.0"),
                              overrides: ["LAUNCH_TIMEOUT": timeout, "ON_LAUNCH": onLaunch])
        XCTAssertEqual(run.status, 0, line: line)
        XCTAssertNil(run.reason, line: line)
        XCTAssertEqual(installedVersion, "2.0", line: line)
        XCTAssertEqual(leftovers, [], line: line)
        XCTAssertEqual(running(appURL).count, 1, line: line)
    }

    func testKeepsANewVersionThatRunsButNeverReportsIn() throws {
        try assertStays(Self.start, timeout: "20")
    }

    func testKeepsANewVersionThatAppearsLate() throws {
        try assertStays("sleep 12; report_in & \(Self.start)")
    }

    func testKeepsASlowNewVersionWhileAnotherProgramReadsItsFile() throws {
        try assertStays(#"reader 3 "$app/Contents/MacOS/Sample"; sleep 13; report_in & "# + Self.start)
    }

    /// As long as `open -W` waits, the system does not consider the app gone.
    func testKeepsANewVersionThatIsReplacedByAnotherProcess() throws {
        try assertStays(#""$app/Contents/MacOS/Sample" 1; sleep 13; report_in & "# + Self.start)
    }

    func testKeepsANewVersionAlthoughOpeningReportedAnError() throws {
        try assertStays("mkdir \"$STATE_DIR/once\" && { (sleep 2; report_in & \(Self.start)) >/dev/null 2>&1 & }; exit 1")
    }

    func testKeepsANewVersionInAFolderWithSpacesAndChinese() throws {
        try moveApp(to: "应用 程序/示例 App.app")
        try assertStays(Self.start, timeout: "20")
    }

    func testKeepsANewVersionWhenInterruptedWhileItStarts() throws {
        // `open` was started by the script, which is its parent.
        try assertStays("\(Self.start) & until_used_by Sample \"$app\"; kill -TERM $PPID; wait")
    }

    // MARK: - Two versions never run side by side

    func testEndsTheNewVersionBeforeRestoringEvenIfItIgnoresTheRequest() throws {
        // Opened by someone and damaged between the swap and the second check.
        try stub("mv", """
        /bin/mv "$@" || exit 1
        case "$1" in */new.app)
            "$2/Contents/MacOS/Sample" \(Self.forever) stubborn '\(root.path)/stubborn' >/dev/null 2>&1 &
            reader \(Self.forever) "$2/Contents/MacOS/Sample" >/dev/null 2>&1 &
            wait_for 300 [ -e '\(root.path)/stubborn' ]
            until_used_by reader "$2"
            echo changed > "$2/Contents/Resources/data.txt"
        esac
        """)
        try moveApp(to: "应用 程序/示例 App.app")
        let run = try install(dmg: makeDMG(version: "2.0"))
        XCTAssertEqual(run.reason, .signatureInvalid)
        XCTAssertTrue(try updateLog().contains("with KILL"), "it did not ignore the request, so this shows nothing")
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
        reader.arguments = [Self.forever, appURL.appendingPathComponent("Contents/MacOS/Sample").path]
        try reader.run()
        let run = try install(dmg: makeDMG(version: "2.0"), overrides: ["CONFIRM": "2.0"])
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
        unrelated.arguments = [Self.forever]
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
        case "$2" in */previous.app)
            "$1/Contents/MacOS/Sample" \(Self.forever) >/dev/null 2>&1 &
            until_used_by Sample "$1"
        esac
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
        let run = try install(dmg: makeDMG(version: "2.0"), quits: false, overrides: ["QUIT_TIMEOUT": "5"])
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

    /// The tests use others, so nothing else would notice a change of these.
    func testTimeoutsInTheApp() throws {
        let pattern = try NSRegularExpression(pattern: #"\$\{([A-Z]+_TIMEOUT):-([0-9]+)\}"#)
        let source = UpdateInstallScript.source
        let used = Set(pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).map {
            String(source[Range($0.range(at: 1), in: source)!]) + " " + source[Range($0.range(at: 2), in: source)!]
        })
        XCTAssertEqual(used, ["DETACH_TIMEOUT 20", "QUIT_TIMEOUT 900", "EXIT_TIMEOUT 60", "LAUNCH_TIMEOUT 180"])
    }

    // MARK: - Helpers

    /// Makes the script note how long it sleeps each time, also in its log.
    private func recordSleeps() throws {
        try stubSleep(noting: """
        echo "slept $1" >&2 # The script reads the output of some commands it waits for.
        echo "$1" >> '\(root.path)/sleeps'
        """)
    }

    /// Ends a script that is still waiting although its test was killed.
    private func stubSleep(noting: String = "") throws {
        try stub("sleep", """
        test_runs || { kill -TERM $PPID; exit 1; }
        \(noting)
        exec /bin/sleep "$@"
        """)
    }

    /// Only `detach` and `before` sleep for these times.
    private func secondsSleptWhileDetaching() throws -> Double {
        try String(contentsOf: root.appendingPathComponent("sleeps"), encoding: .utf8).split(separator: "\n")
            .filter { ["0.1", "0.5"].contains($0) }.compactMap { Double($0) }.reduce(0, +)
    }

    private func updateLog() throws -> String {
        try String(contentsOf: stateURL.appendingPathComponent("update.log"), encoding: .utf8)
    }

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
        let app = try other ?? startInstalledApp(arguments: stubborn ? [Self.forever, "stubborn"] : [Self.forever])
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
            "LAUNCH_TIMEOUT": Self.forever,
            "DETACH_TIMEOUT": Self.forever,
        ].merging(overrides) { $1 })
        try process.run()
        // If this throws, the test's directory is deleted next. The script would go on without
        // the stand-ins in it, and find the system's own hdiutil instead.
        defer { end(process) }
        // Ends the script as if interrupted, which no test here takes for a success.
        let limit = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 900, execute: limit)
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

    /// Interrupts the script, so that it cleans up, and waits until it is gone.
    private func end(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    private func assertRejected(_ run: Run, _ reason: UpdateFailure.InstallReason, line: UInt = #line) {
        XCTAssertEqual(run.reason, reason, line: line)
        XCTAssertFalse(run.askedToQuit, "the app must keep running", line: line)
        XCTAssertEqual(installedVersion, "1.0", line: line)
        XCTAssertEqual(opened, [], line: line)
        XCTAssertEqual(leftovers, [], line: line)
    }

    private func startInstalledApp(arguments: [String] = [forever]) throws -> Process {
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
        try """
        #!/bin/bash
        test_runs() { [ -d '\(root.path)' ] && kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; }
        # wait_for <seconds> <command...>: until the command succeeds. Ends the stub if that
        # takes longer, or if the test was killed: nothing may keep running after it.
        wait_for() {
            local deadline=$((SECONDS + $1))
            shift
            until "$@"; do
                if [ "$SECONDS" -ge "$deadline" ] || ! test_runs; then
                    echo "Gave up waiting for: $*" >&2
                    exit 1
                fi
                /bin/sleep 0.1
            done
        }
        # until_used_by <program> <bundle>: waits until it runs or reads the executable.
        until_used_by() { wait_for 300 is_used_by "$1" "$2"; }
        is_used_by() { [ -n "$(/usr/sbin/lsof -w -t -a -c "$1" -d txt -- "$2/Contents/MacOS/Sample")" ]; }
        \(body)

        """.write(to: url, atomically: true, encoding: .utf8)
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
        try createImage(dmg, of: folder)
        try signDMG(dmg)
        return dmg
    }

    /// `hdiutil create` attaches the image to fill it. While others come and go, that
    /// sometimes fails.
    private func createImage(_ dmg: URL, of folder: URL) throws {
        var output = ""
        for _ in 0..<10 {
            let result = try execute("/usr/bin/hdiutil", [
                "create", "-ov", "-volname", folder.lastPathComponent, "-srcfolder", folder.path, dmg.path,
            ])
            try detachImage(dmg)
            if result.status == 0 { return }
            output = "\(result.status): \(result.output)"
            usleep(500_000)
        }
        XCTFail("Cannot create \(dmg.lastPathComponent), \(output)")
    }

    /// `hdiutil create` sometimes leaves its image attached when several run at once.
    /// The system or a program that checks new disks can be busy with it for a moment.
    private func detachImage(_ dmg: URL) throws {
        var output = ""
        for _ in 0..<100 {
            guard let device = try device(of: dmg) else { return }
            let result = try execute(root.appendingPathComponent("bin/real-hdiutil").path, ["detach", device])
            output = "\(result.status): \(result.output)"
            if result.status != 0 { usleep(200_000) }
        }
        XCTFail("\(dmg.lastPathComponent) is still attached, \(output)")
    }

    /// The device of a disk image that is attached. While other images come and go, the
    /// system sometimes leaves one out of its list, so it has to be missing three times.
    private func device(of dmg: URL) throws -> String? {
        for attempt in 0..<3 {
            if attempt > 0 { usleep(200_000) }
            let info = try execute("/usr/bin/hdiutil", ["info"])
            XCTAssertEqual(info.status, 0, info.output)
            var isOurs = false
            for line in info.output.split(separator: "\n") {
                if line.hasPrefix("=====") { isOurs = false }
                if line.hasPrefix("image-path") { isOurs = line.contains(dmg.lastPathComponent) }
                if isOurs, line.hasPrefix("/dev/disk") { return line.split(whereSeparator: \.isWhitespace).first.map(String.init) }
            }
        }
        return nil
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
        let result = try execute(tool, arguments)
        XCTAssertEqual(result.status, 0, "\(tool) \(arguments.joined(separator: " ")): \(result.output)")
    }

    private func execute(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
