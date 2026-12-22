import Foundation

/// The part of an update that has to outlive the app.
///
/// Everything that can go wrong with the download is checked on a copy next to
/// the installed app while the app is still running. Only then does the script
/// ask the app to quit (`READY` on stdout), swap the two bundles by renaming
/// them, and wait for the new version to report that it launched. Every other
/// exit goes through `finish`, which puts the previous version back, reopens it
/// and leaves the reason in `result` for the app to show.
///
/// Files in the state directory, shared with `AppUpdater`:
/// - `awaiting-launch`: the script's PID. While it runs, the new version should create `launched`, containing its
///   version. Keep this working: the *previous* release waits for it.
/// - `result`: an `UpdateFailure.InstallReason` raw value.
/// - `update.log`
enum UpdateInstallScript {

    struct Plan {
        var appPID: Int32
        var appPath: String
        var runningPath: String
        var dmgPath: String
        var version: String
        var stateDirectory: String
        var policy: UpdatePolicy

        /// The script gets this environment and nothing else. Values are never
        /// pasted into its source.
        var environment: [String: String] {
            [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "APP_PID": "\(appPID)",
                "APP_PATH": appPath,
                "RUNNING_PATH": runningPath,
                "DMG_PATH": dmgPath,
                "EXPECTED_VERSION": version,
                "STATE_DIR": stateDirectory,
                "BUNDLE_ID": policy.bundleID,
                "REQUIREMENT": policy.requirement,
                "REQUIRE_NOTARIZED": policy.requiresNotarization ? "1" : "0",
            ]
        }
    }

    /// `overrides` is for tests.
    static func makeProcess(_ plan: Plan, overrides: [String: String] = [:]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        // Passed as an argument, so there is no script file to tamper with.
        process.arguments = ["-c", source]
        process.environment = plan.environment.merging(overrides) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// Runs in macOS's bash 3.2.
    static let source = #"""
    set -uo pipefail
    mkdir -p "$STATE_DIR"
    exec 3>&1 >"$STATE_DIR/update.log" 2>&1

    PARENT=$(dirname "$APP_PATH")
    NAME=$(basename "$APP_PATH" .app)
    MOUNT="$STATE_DIR/mount"
    WORK=""
    REASON=unexpected
    CONFIRMING=0
    TOUCHED=0

    log() { echo "$(date '+%F %T') $*"; }
    fail() { REASON="$1"; exit 1; }
    plist() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null; }
    app_running() { kill -0 "$APP_PID" 2>/dev/null; }

    # is_newer A B: dotted version A > B
    is_newer() {
        awk -v a="$1" -v b="$2" 'BEGIN {
            n = split(a, x, "."); m = split(b, y, ".")
            for (i = 1; i <= (n > m ? n : m); i++)
                if (x[i] + 0 != y[i] + 0) exit !(x[i] + 0 > y[i] + 0)
            exit 1
        }'
    }

    new_app_running() {
        local dir
        dir=$(cd "$APP_PATH/Contents/MacOS" 2>/dev/null && pwd -P) || return 1
        ps -axo comm= | grep -Fx -- "$dir/$(plist "$APP_PATH" CFBundleExecutable)" >/dev/null
    }
    launch_confirmed() { [ "$(cat "$STATE_DIR/launched" 2>/dev/null)" = "$EXPECTED_VERSION" ]; }

    detach() {
        [ -d "$MOUNT" ] || return 0
        hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach -force "$MOUNT" >/dev/null 2>&1
        rmdir "$MOUNT" 2>/dev/null
        return 0
    }

    # Puts the previous version back. Fails only if there is one and it could not be moved.
    restore() {
        [ "$TOUCHED" = 1 ] || return 0
        if [ -d "$WORK/previous.app" ]; then
            if [ -e "$APP_PATH" ]; then
                mv "$APP_PATH" "$WORK/failed.app" || rm -rf "$APP_PATH"
            fi
            mv "$WORK/previous.app" "$APP_PATH" || return 1
            log "Previous version restored."
        elif [ -z "$PREVIOUS_VERSION" ] && [ -e "$APP_PATH" ]; then
            mv "$APP_PATH" "$WORK/failed.app"
        fi
        return 0
    }

    finish() {
        trap - EXIT
        trap '' HUP INT TERM
        # Interrupted (for example by a logout) after the new version came up.
        if [ "$CONFIRMING" = 1 ] && [ "$REASON" = unexpected ] && { launch_confirmed || new_app_running; }; then
            REASON=""
        fi
        detach
        if [ -z "$REASON" ]; then
            rm -rf "$WORK"
            log "SUCCESS: now on $EXPECTED_VERSION"
            rm -rf "$STATE_DIR"
            exit 0
        fi

        log "FAILED: $REASON"
        local reopen="$APP_PATH"
        if restore; then
            [ -z "$WORK" ] || rm -rf "$WORK"
        else
            REASON=restore_failed
            reopen="$WORK/previous.app"
            log "FAILED: $REASON, previous version kept at $reopen"
        fi
        rm -f "$STATE_DIR/awaiting-launch" "$STATE_DIR/launched"
        mkdir -p "$STATE_DIR"
        echo "$REASON" > "$STATE_DIR/result.tmp" && mv "$STATE_DIR/result.tmp" "$STATE_DIR/result"
        if app_running; then
            log "The app is still running and will show the reason."
        else
            [ -d "$reopen" ] || reopen="$RUNNING_PATH"
            log "Reopening $reopen"
            open_app "$reopen"
        fi
        exit 1
    }

    # Launch Services can refuse for a moment after the old instance quits.
    open_app() {
        local attempt
        for attempt in 1 2 3 4 5; do
            open "$1" && return 0
            sleep 1
        done
        return 1
    }

    verify() {
        local app="$1" version
        codesign --verify --deep --strict --all-architectures "$app" || fail signature_invalid
        codesign --verify --all-architectures -R="$REQUIREMENT" "$app" || fail wrong_signer
        if [ "$REQUIRE_NOTARIZED" != 0 ]; then
            codesign --verify --all-architectures -R="notarized" "$app" || fail not_notarized
        fi
        [ "$(plist "$app" CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail wrong_bundle_id
        version=$(plist "$app" CFBundleShortVersionString)
        log "Downloaded version: $version, expected: $EXPECTED_VERSION, installed: ${PREVIOUS_VERSION:-none}"
        [ "$version" = "$EXPECTED_VERSION" ] || fail wrong_version
        [ -z "$PREVIOUS_VERSION" ] || is_newer "$version" "$PREVIOUS_VERSION" || fail not_newer
    }

    # Succeeds once the new version reports in, or is at least still running at the deadline.
    wait_for_launch() {
        local seen=0 missing=0 deadline=$((SECONDS + ${LAUNCH_TIMEOUT:-60}))
        while [ "$SECONDS" -lt "$deadline" ]; do
            launch_confirmed && return 0
            if new_app_running; then
                seen=1; missing=0
            else
                missing=$((missing + 1))
                [ "$seen" = 1 ] && [ "$missing" -ge 6 ] && return 1
                [ "$missing" -ge 40 ] && return 1
            fi
            sleep 0.5
        done
        new_app_running
    }

    trap finish EXIT
    trap 'exit 1' HUP INT TERM
    trap '' PIPE

    log "Updating $APP_PATH to $EXPECTED_VERSION"
    PREVIOUS_VERSION=$(plist "$APP_PATH" CFBundleShortVersionString) || PREVIOUS_VERSION=""
    rm -rf "$STATE_DIR/result" "$STATE_DIR/launched" "$STATE_DIR/awaiting-launch"

    # Left behind if an earlier run was killed.
    for stale in "$PARENT/.$NAME-update."*; do
        case "$RUNNING_PATH/" in "$stale"/*) continue ;; esac
        [ -d "$stale" ] && rm -rf "$stale"
    done

    # 1. Copy and check, with the app still running.
    detach
    mkdir -p "$MOUNT"
    hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MOUNT" "$DMG_PATH" </dev/null 3>&- \
        || fail mount_failed
    SOURCE=""
    for candidate in "$MOUNT"/*.app; do
        if [ -d "$candidate" ] && [ ! -L "$candidate" ]; then SOURCE="$candidate"; break; fi
    done
    [ -n "$SOURCE" ] || fail app_missing
    WORK=$(mktemp -d "$PARENT/.$NAME-update.XXXXXX") || fail copy_failed
    ditto "$SOURCE" "$WORK/new.app" || fail copy_failed
    detach
    verify "$WORK/new.app"
    # Only now. Normally there is none: the app's own downloads are not quarantined.
    xattr -dr com.apple.quarantine "$WORK/new.app" 2>/dev/null

    # 2. Wait for the app to quit.
    log "Checks passed, waiting for the app to quit."
    echo READY >&3
    exec 3>&-
    deadline=$((SECONDS + ${QUIT_TIMEOUT:-60}))
    while app_running; do
        [ "$SECONDS" -lt "$deadline" ] || fail app_did_not_quit
        sleep 0.2
    done

    # 3. Swap.
    TOUCHED=1
    if [ -e "$APP_PATH" ]; then
        mv "$APP_PATH" "$WORK/previous.app" || fail replace_failed
    fi
    mv "$WORK/new.app" "$APP_PATH" || fail replace_failed

    # 4. The previous version is deleted only after the new one is up.
    mkdir -p "$STATE_DIR"
    echo $$ > "$STATE_DIR/awaiting-launch"
    log "Launching the new version."
    CONFIRMING=1
    open_app "$APP_PATH" || fail launch_failed
    wait_for_launch || fail launch_failed
    REASON=""
    """#
}
