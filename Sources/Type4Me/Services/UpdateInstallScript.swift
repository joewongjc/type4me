import Foundation

/// The part of an update that has to outlive the app.
///
/// Everything that can go wrong with the download is checked on a copy next to
/// the installed app while the app is still running. Only then does the script
/// ask the app to quit, swap the two bundles by renaming them, check the new one
/// again where it will run from, open it, and wait until it is up. Every other
/// exit goes through `finish`, which puts the previous version back, reopens it
/// and leaves the reason for the app to show.
///
/// Files in the state directory, shared with `AppUpdater`:
/// - `installer`: the script's PID. Any instance of the app that finds it alive
///   follows along instead of cleaning up.
/// - `ready`: the script's PID, once it waits for the app to quit.
/// - `quitting.<PID>`: written by an instance of the app that is really quitting.
/// - `awaiting-launch`: the version being launched. That version should create
///   `launched`, containing its own version. Keep this working: the *previous*
///   release waits for it.
/// - `result`: an `UpdateFailure.InstallReason` raw value.
/// - `update.log`: deleted after a successful update, unless the disk image could
///   not be detached.
enum UpdateInstallScript {

    struct Plan {
        var appPID: Int32
        /// The process's own name, to recognize it by if its PID is reused.
        var appName: String
        var appPath: String
        var runningPath: String
        var dmgPath: String
        var version: String
        var stateDirectory: String
        var isLocal: Bool
        var policy: UpdatePolicy

        /// The script gets this environment and nothing else. Values are never
        /// pasted into its source.
        var environment: [String: String] {
            [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "APP_PID": "\(appPID)",
                "APP_NAME": appName,
                "APP_PATH": appPath,
                "RUNNING_PATH": runningPath,
                "DMG_PATH": dmgPath,
                "EXPECTED_VERSION": version,
                "STATE_DIR": stateDirectory,
                "BUNDLE_ID": policy.bundleID,
                "IS_LOCAL": isLocal ? "1" : "0",
                "REQUIREMENT": policy.requirement,
                "DMG_REQUIREMENT": policy.teamRequirement,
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
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// Runs in macOS's bash 3.2.
    static let source = #"""
    set -uo pipefail
    mkdir -p "$STATE_DIR"
    exec >"$STATE_DIR/update.log" 2>&1

    PARENT=$(dirname "$APP_PATH")
    NAME=$(basename "$APP_PATH" .app)
    MOUNT="$STATE_DIR/mount"
    DEVICE=""
    WORK=""
    REASON=unexpected
    CONFIRMING=0
    TOUCHED=0
    HAD_APP=0

    log() { echo "$(date '+%F %T') $*"; }
    fail() { REASON="$1"; exit 1; }
    plist() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null; }
    put() { mkdir -p "$STATE_DIR"; echo "$2" > "$STATE_DIR/$1.tmp" && mv "$STATE_DIR/$1.tmp" "$STATE_DIR/$1"; }

    # is_newer A B: dotted version A > B
    is_newer() {
        awk -v a="$1" -v b="$2" 'BEGIN {
            n = split(a, x, "."); m = split(b, y, ".")
            for (i = 1; i <= (n > m ? n : m); i++)
                if (x[i] + 0 != y[i] + 0) exit !(x[i] + 0 > y[i] + 0)
            exit 1
        }'
    }

    # named <name> <pid,...>: those of the processes that were started from a file with
    # this name. ps shows the path each was started with, so only its last part counts.
    named() {
        ps -ww -p "$2" -o pid=,comm= \
            | NAME="$1" awk '{ pid = $1; sub(/^ *[0-9]+ +/, ""); sub(/.*\//, "") } $0 == ENVIRON["NAME"] { print pid }'
    }

    # pids <bundle>: processes running its main executable. lsof compares files, not
    # names: it works for any path, and still tells the two versions apart after
    # they were renamed. It also lists processes that only read the file through
    # mmap (Spotlight, virus scanners), which have another name.
    pids() {
        local name users
        name=$(plist "$1" CFBundleExecutable)
        [ -f "$1/Contents/MacOS/$name" ] || return 0
        users=$(lsof -w -t -a -d txt -- "$1/Contents/MacOS/$name" | paste -sd, -)
        [ -z "$users" ] || named "$name" "$users"
    }
    running() { [ -n "$(pids "$1")" ]; }

    # Every instance of the installed app: `staying` ones can be used, `leaving` ones
    # have started to quit. The one that started this script may run from another
    # place. Its PID can belong to something else once it is gone.
    instances() { { named "$APP_NAME" "$APP_PID"; pids "$APP_PATH"; } | sort -u; }
    staying() { local pid; for pid in $(instances); do [ -e "$STATE_DIR/quitting.$pid" ] || echo "$pid"; done; }
    leaving() { local pid; for pid in $(instances); do [ ! -e "$STATE_DIR/quitting.$pid" ] || echo "$pid"; done; }

    # stop <command...>: ends the processes the command lists, until it lists none.
    stop() {
        local signal attempt found
        for signal in TERM KILL; do
            found=$("$@")
            [ -n "$found" ] || return 0
            log "Stopping $(echo $found) with $signal"
            kill -"$signal" $found 2>/dev/null
            for attempt in $(seq 25); do
                [ -n "$("$@")" ] || return 0
                sleep 0.2
            done
        done
        return 1
    }

    launch_confirmed() { [ "$(cat "$STATE_DIR/launched" 2>/dev/null)" = "$EXPECTED_VERSION" ]; }

    # before <deadline> <command...>: ends the command if it takes longer.
    before() {
        local deadline="$1" pid
        shift
        "$@" </dev/null &
        pid=$!
        while kill -0 "$pid" 2>/dev/null; do
            [ "$SECONDS" -lt "$deadline" ] || { kill -KILL "$pid" 2>/dev/null; return 1; }
            sleep 0.1
        done
        wait "$pid"
    }

    # is_ours <hdiutil info>: whether $DEVICE still is our disk image. The system gives
    # the name of a device that is gone to the next image, which may be the user's.
    is_ours() {
        echo "$1" | DMG="$DMG_PATH" DEVICE="$DEVICE" awk '
            /^=====/ { ours = 0 }
            /^image-path/ { ours = index($0, ENVIRON["DMG"]) }
            ours && $1 == ENVIRON["DEVICE"] { found = 1 }
            END { exit !found }'
    }

    # is_gone <hdiutil info>: whether $DEVICE is not our disk image any more. While other
    # images come and go, the system sometimes leaves one out of its list. Missing there
    # is therefore not enough: another image must have the name, or nothing at all.
    is_gone() {
        ! is_ours "$1" || return 1
        [ -e "$DEVICE" ] || return 0
        echo "$1" | DEVICE="$DEVICE" awk '$1 == ENVIRON["DEVICE"] { found = 1 } END { exit !found }'
    }

    # detach <seconds>: something else can be reading the device for a moment. The
    # volume is unmounted then, but the image stays attached, and only the name of
    # its device still leads to it. Only without that name, for an image left by an
    # earlier run, the volume is tried again. Never fails: the image is only in the way.
    detach() {
        [ -d "$MOUNT" ] || [ -n "$DEVICE" ] || return 0
        local images deadline=$((SECONDS + $1))
        if before "$deadline" hdiutil detach "$MOUNT" >/dev/null 2>&1; then
            DEVICE=""
        elif [ -z "$DEVICE" ]; then
            before "$deadline" hdiutil detach -force "$MOUNT" >/dev/null 2>&1
        fi
        while [ -n "$DEVICE" ]; do
            if [ "$SECONDS" -ge "$deadline" ]; then
                log "The disk image may still be attached as $DEVICE."
                break
            fi
            if ! images=$(before "$deadline" hdiutil info 2>/dev/null); then
                sleep 0.5
            elif is_gone "$images"; then
                log "The disk image is no longer listed as $DEVICE."
                DEVICE=""
            elif is_ours "$images" && before "$deadline" hdiutil detach -force "$DEVICE" >/dev/null 2>&1; then
                log "The disk image was detached as $DEVICE."
                DEVICE=""
            else
                sleep 0.5
            fi
        done
        rmdir "$MOUNT" 2>/dev/null
        return 0
    }

    # Puts the previous version back, but never next to a running new one: both would
    # use the same data. Fails if the previous version could not be put back.
    restore() {
        [ "$TOUCHED" = 1 ] || return 0
        # Never got moved, so it is still in place.
        if [ "$HAD_APP" = 1 ] && [ ! -d "$WORK/previous.app" ]; then return 0; fi
        if [ -e "$APP_PATH" ]; then
            stop pids "$APP_PATH" || return 1
            mv "$APP_PATH" "$WORK/failed.app" || return 1
            # Opened in the meantime.
            if ! stop pids "$WORK/failed.app"; then
                mv "$WORK/failed.app" "$APP_PATH"
                return 1
            fi
        fi
        [ -d "$WORK/previous.app" ] || return 0
        mv "$WORK/previous.app" "$APP_PATH" || return 1
        log "Previous version restored."
    }

    finish() {
        trap - EXIT
        trap '' HUP INT TERM
        # Whatever went wrong while waiting, a new version that is up stays.
        if [ "$CONFIRMING" = 1 ] && { launch_confirmed || running "$APP_PATH"; }; then
            REASON=""
        fi
        detach 5
        if [ -z "$REASON" ]; then
            rm -rf "$WORK"
            log "SUCCESS: now on $EXPECTED_VERSION"
            if [ -n "$DEVICE" ]; then
                find "$STATE_DIR" -mindepth 1 -maxdepth 1 ! -name update.log -exec rm -rf {} +
            else
                rm -rf "$STATE_DIR"
            fi
            exit 0
        fi

        log "FAILED: $REASON"
        local reopen="$APP_PATH" attempt
        if restore; then
            [ -z "$WORK" ] || rm -rf "$WORK"
        else
            REASON=restore_failed
            reopen="$WORK/previous.app"
            log "FAILED: $REASON, previous version kept at $reopen"
        fi
        put result "$REASON"
        rm -f "$STATE_DIR/ready" "$STATE_DIR/awaiting-launch" "$STATE_DIR/launched" "$STATE_DIR/installer"
        # One that is just quitting will not show anything, and has to be gone first.
        for attempt in $(seq 25); do
            [ -n "$(leaving)" ] || break
            sleep 0.2
        done
        if [ -n "$(staying)" ]; then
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
            running "$1" && return 0
            sleep 1
        done
        return 1
    }

    # verify <bundle>: ours, and what was announced
    verify() {
        local app="$1" version minimum bundled=0
        codesign --verify --deep --strict --all-architectures "$app" || fail signature_invalid
        codesign --verify --all-architectures -R="$REQUIREMENT" "$app" || fail wrong_signer
        if [ "$REQUIRE_NOTARIZED" != 0 ]; then
            codesign --verify --all-architectures -R="notarized" "$app" || fail not_notarized
        fi
        [ "$(plist "$app" CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail wrong_bundle_id
        version=$(plist "$app" CFBundleShortVersionString)
        log "Checked version: $version, expected: $EXPECTED_VERSION, installed: ${PREVIOUS_VERSION:-none}"
        [ "$version" = "$EXPECTED_VERSION" ] || fail wrong_version
        [ -z "$PREVIOUS_VERSION" ] || is_newer "$version" "$PREVIOUS_VERSION" || fail not_newer
        [ ! -d "$app/Contents/Resources/qwen3-asr-server-dist" ] || bundled=1
        [ "$bundled" = "$IS_LOCAL" ] || fail wrong_variant
        minimum=$(plist "$app" LSMinimumSystemVersion) || minimum=""
        if [ -n "$minimum" ] && is_newer "$minimum" "$(sw_vers -productVersion)"; then fail system_too_old; fi
    }

    # Opens the new version. Succeeds once it reports in, or if it is still running
    # at the deadline. Waiting too long is better than replacing a version that
    # works, so not having seen it is no reason to give up: it has to have been
    # there and be gone for 10 seconds. `open -W` returns 0 when the app has exited,
    # which also covers one that crashes before it can be seen. As long as it has
    # not returned, the app is not gone. An error from `open` proves nothing, the
    # app may have started anyway.
    launch() {
        local opener="" errors=0 seen=0 gone_since="" deadline=$((SECONDS + ${LAUNCH_TIMEOUT:-180}))
        while [ "$SECONDS" -lt "$deadline" ]; do
            launch_confirmed && break
            if running "$APP_PATH"; then
                seen=1; gone_since=""
            elif [ "$seen" = 1 ] && [ -z "$opener" ]; then
                [ -n "$gone_since" ] || gone_since=$SECONDS
                [ $((SECONDS - gone_since)) -lt 10 ] || break
            elif [ "$seen" = 0 ] && [ -z "$opener" ] && [ "$errors" -lt 5 ]; then
                open -W "$APP_PATH" &
                opener=$!
            fi
            sleep 0.3
            if [ -n "$opener" ] && ! kill -0 "$opener" 2>/dev/null; then
                if wait "$opener"; then
                    seen=1
                    log "The system reports that the new version has exited."
                else
                    errors=$((errors + 1))
                    log "The system reported an error opening the app ($errors)."
                    [ "$errors" -lt 5 ] || deadline=$((SECONDS + ${LAUNCH_TIMEOUT:-180} / 3))
                    sleep 0.7
                fi
                opener=""
            fi
        done
        [ -z "$opener" ] || kill "$opener" 2>/dev/null
        launch_confirmed || running "$APP_PATH"
    }

    trap finish EXIT
    trap 'exit 1' HUP INT TERM

    rm -rf "$STATE_DIR/result" "$STATE_DIR/ready" "$STATE_DIR/launched" "$STATE_DIR/awaiting-launch" \
        "$STATE_DIR"/quitting.*
    put installer $$
    log "Updating $APP_PATH to $EXPECTED_VERSION"
    PREVIOUS_VERSION=$(plist "$APP_PATH" CFBundleShortVersionString) || PREVIOUS_VERSION=""

    # Left behind if an earlier run was killed.
    for stale in "$PARENT/.$NAME-update."*; do
        case "$RUNNING_PATH/" in "$stale"/*) continue ;; esac
        [ -d "$stale" ] && rm -rf "$stale"
    done

    # 1. Copy and check, with the app still running. The disk image is signed too, so
    #    one that is not ours is never handed to the system to mount.
    codesign --verify -R="$DMG_REQUIREMENT" "$DMG_PATH" || fail wrong_signer
    detach 5
    mkdir -p "$MOUNT"
    # The first device it lists. Any device of the image detaches all of it.
    DEVICE=$(hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MOUNT" "$DMG_PATH" </dev/null \
        | awk '!found && match($0, "^/dev/disk[0-9]+") { print substr($0, RSTART, RLENGTH); found = 1 }') \
        || fail mount_failed
    SOURCE=""
    for candidate in "$MOUNT"/*.app; do
        if [ -d "$candidate" ] && [ ! -L "$candidate" ]; then SOURCE="$candidate"; break; fi
    done
    [ -n "$SOURCE" ] || fail app_missing
    WORK=$(mktemp -d "$PARENT/.$NAME-update.XXXXXX") || fail copy_failed
    ditto "$SOURCE" "$WORK/new.app" || fail copy_failed
    # The app can still be used meanwhile.
    detach "${DETACH_TIMEOUT:-20}"
    verify "$WORK/new.app"
    # Only now. Normally there is none: the app's own downloads are not quarantined.
    xattr -dr com.apple.quarantine "$WORK/new.app" 2>/dev/null

    # 2. Wait until no instance is left, including one the user opened in the
    #    meantime. The app may be finishing a dictation first, and can be used for
    #    as long as that takes. One that hangs while quitting cannot, and the system
    #    would not open another one next to it, so it is ended after a minute.
    log "Checks passed, waiting for the app to quit."
    put ready $$
    deadline=$((SECONDS + ${QUIT_TIMEOUT:-900}))
    leaving_since=""
    while [ -n "$(instances)" ]; do
        if [ -n "$(staying)" ]; then
            leaving_since=""
            [ "$SECONDS" -lt "$deadline" ] || fail app_did_not_quit
        else
            [ -n "$leaving_since" ] || leaving_since=$SECONDS
            if [ $((SECONDS - leaving_since)) -ge "${EXIT_TIMEOUT:-60}" ]; then
                log "The app hangs while quitting."
                stop leaving || fail app_did_not_quit
            fi
        fi
        sleep 0.2
    done
    put awaiting-launch "$EXPECTED_VERSION"
    rm -f "$STATE_DIR/ready"

    # 3. Swap, then check again: the copy was out of our hands while waiting.
    TOUCHED=1
    if [ -e "$APP_PATH" ]; then
        HAD_APP=1
        mv "$APP_PATH" "$WORK/previous.app" || fail replace_failed
    fi
    mv "$WORK/new.app" "$APP_PATH" || fail replace_failed
    verify "$APP_PATH"
    running "$WORK/previous.app" && fail app_did_not_quit

    # 4. The previous version is deleted only after the new one is up.
    log "Launching the new version."
    CONFIRMING=1
    launch || fail launch_failed
    REASON=""
    """#
}
