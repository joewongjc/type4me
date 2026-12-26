#!/bin/bash
# End-to-end drill of the in-app updater with small throwaway apps.
#
#   bash scripts/updater-drill/run.sh <new empty output directory>
#
# Every case has its own bundle ID (com.type4me.updaterdrill.*), install
# location and update feed on 127.0.0.1, so the cases run side by side and never
# touch an installed Type4Me, its data or its permissions.
#
# Signs with the Developer ID certificate of team T98LK79X2K in the login keychain.
# CODESIGN_IDENTITY overrides it with the full SHA-1 fingerprint of another one.
# Names are not accepted: several certificates can share one, and using a key from
# another keychain can open a password window for every codesign call.
# FOREIGN_APP is any installed app signed by another team.
# SLOW_START is how many seconds the slow new version needs to start (default 30).
# With 200 it is slower than the installer waits, and has to stay all the same.
# ONLY is a list of cases to run instead of all, such as "update inuse".
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/../.." && /bin/pwd -P)"
OUT="${1:?output directory}"
FOREIGN_APP="${FOREIGN_APP:-}"
SUPPORT="$HOME/Library/Application Support/Type4Me Updater Drill"
PREFIX=com.type4me.updaterdrill
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
SIGN_TIMEOUT=10
SLOW_START="${SLOW_START:-30}"
fail() { echo "ERROR: $*" >&2; exit 1; }
[ ! -e "$OUT" ] || fail "$OUT already exists."
[[ "$SLOW_START" =~ ^[0-9]+$ ]] || fail "SLOW_START must be a number of seconds."

# team_fingerprints [keychain]
team_fingerprints() {
    security find-identity -v -p codesigning "$@" \
        | awk '/"Developer ID Application:.*\(T98LK79X2K\)"/ {print $2}' | sort -u
}
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    IDENTITY=$(printf '%s' "$CODESIGN_IDENTITY" | tr '[:lower:]' '[:upper:]')
    [[ "$IDENTITY" =~ ^[0-9A-F]{40}$ ]] || fail "CODESIGN_IDENTITY must be a full SHA-1 fingerprint, not a name."
    team_fingerprints | grep -Fx "$IDENTITY" >/dev/null || fail "$IDENTITY is not a valid Developer ID of team T98LK79X2K."
else
    IDENTITY=$(team_fingerprints "$LOGIN_KEYCHAIN")
    [ -n "$IDENTITY" ] || fail "No Developer ID of team T98LK79X2K in the login keychain. Set CODESIGN_IDENTITY to a fingerprint."
    [[ "$IDENTITY" != *$'\n'* ]] || fail "Several certificates in the login keychain. Set CODESIGN_IDENTITY to one of: $(echo $IDENTITY)"
fi

# sign <path> <identity>: one codesign at a time, across all cases. After one of
# them hangs, no other is started.
SIGN_DIR=$(mktemp -d)
trap 'rm -rf "$SIGN_DIR"' EXIT
sign() {
    local pid deadline status=0
    until mkdir "$SIGN_DIR/lock" 2>/dev/null; do sleep 0.1; done
    if [ -e "$SIGN_DIR/hung" ]; then
        status=1
    else
        codesign --force --options runtime --timestamp=none --sign "$2" "$1" 2>>"$SIGN_DIR/codesign.log" &
        pid=$!
        deadline=$((SECONDS + SIGN_TIMEOUT))
        while kill -0 "$pid" 2>/dev/null; do
            if [ "$SECONDS" -ge "$deadline" ]; then
                touch "$SIGN_DIR/hung"
                kill "$pid" 2>/dev/null || true
                break
            fi
            sleep 0.1
        done
        wait "$pid" 2>/dev/null || status=$?
    fi
    rmdir "$SIGN_DIR/lock"
    return "$status"
}

# Try the certificate once before anything else starts.
cp /usr/bin/true "$SIGN_DIR/trial"
if ! sign "$SIGN_DIR/trial" "$IDENTITY"; then
    if [ -e "$SIGN_DIR/hung" ]; then
        fail "codesign did not finish within $SIGN_TIMEOUT seconds with $IDENTITY, most likely because macOS is asking for a keychain password. It was stopped and nothing else was started. The window may still be open: choose Deny."
    fi
    cat "$SIGN_DIR/codesign.log" >&2
    fail "codesign failed with $IDENTITY. Nothing else was started."
fi
echo "Signing with $IDENTITY"

mkdir -p "$OUT/www"
OUT="$(cd "$OUT" && /bin/pwd -P)"

swiftc -swift-version 5 -o "$OUT/drill" "$PROJECT_DIR/scripts/updater-drill/main.swift" \
    "$PROJECT_DIR/Sources/Type4Me/Services/"{AppUpdater,UpdateChecker,UpdatePolicy,UpdateInstallScript}.swift 2>"$OUT/build.log" \
    || { cat "$OUT/build.log" >&2; exit 1; }

PORT_FILE="$OUT/port"
/usr/bin/python3 -I -u - "$OUT/www" "$PORT_FILE" >"$OUT/server.log" 2>&1 <<'PY' &
import functools, http.server, sys
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[1])
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
open(sys.argv[2], "w").write(str(server.server_port))
server.serve_forever()
PY
SERVER=$!

stop_apps() { pkill -f "^$OUT/cases/.*/Contents/MacOS/drill" 2>/dev/null || true; }
# attached <part of a path>: one device of every attached image with that path. While
# other images come and go, the system sometimes leaves one out of its list, so there
# is none only if it is missing three times. Fails if there is no list.
attached() {
    local devices attempt
    for attempt in 1 2 3; do
        [ "$attempt" = 1 ] || sleep 0.2
        devices=$(hdiutil info | awk -v part="$1" '
            function report() { if (ours) print device; ours = 0; device = "unknown" }
            /^=====/ { report() }
            /^image-path/ { ours = index($0, part) }
            device == "unknown" && /^\/dev\/disk[0-9]+[ \t]/ { device = $1 }
            END { report() }') || return 1
        [ -z "$devices" ] || break
    done
    echo "$devices"
}
none_attached() { local devices; devices=$(attached "$1") && [ -z "$devices" ]; }
# `hdiutil create` sometimes leaves its image attached when several run at once.
detach_images() { # path prefix
    local devices disk attempt
    for attempt in 1 2 3 4 5; do
        devices=$(attached "$1") || continue
        [ -n "$devices" ] || break
        for disk in $devices; do hdiutil detach -quiet "$disk" 2>/dev/null || true; done
    done
}
cleanup() { rm -rf "$SIGN_DIR"; kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; stop_apps; detach_images "$OUT/"; }
trap cleanup EXIT
for _ in $(seq 50); do [ -s "$PORT_FILE" ] && break; sleep 0.1; done
PORT=$(cat "$PORT_FILE")

# make_app <path> <case> <version> <signing identity> [Info.plist key=value...]
make_app() {
    local app="$1" name="$2" version="$3" identity="$4" pair
    shift 4
    mkdir -p "$app/Contents/MacOS"
    cp "$OUT/drill" "$app/Contents/MacOS/drill"
    local plist="$app/Contents/Info.plist"
    plutil -create xml1 "$plist"
    for pair in CFBundleIdentifier="$PREFIX.$name" CFBundleExecutable=drill CFBundlePackageType=APPL \
        CFBundleName="Updater Drill" CFBundleShortVersionString="$version" CFBundleVersion=1 \
        DrillFeed="http://127.0.0.1:$PORT/$name.json" "$@"; do
        plutil -insert "${pair%%=*}" -string "${pair#*=}" "$plist"
    done
    plutil -insert LSUIElement -bool YES "$plist"
    plutil -insert NSAppTransportSecurity -json '{"NSAllowsArbitraryLoads":true}' "$plist"
    sign "$app" "$identity" || { echo "  FAIL  could not sign $app"; tail -3 "$SIGN_DIR/codesign.log"; exit 1; }
}

# publish <case> <announced version> <app or disk image> [sha256]
# DMG_IDENTITY signs the disk image with something else than the certificate.
publish() {
    local name="$1" version="$2" content="$3" dmg="$OUT/www/$1.dmg" sha
    if [ -d "$content" ]; then
        mkdir -p "$OUT/dmg/$name"
        ditto "$content" "$OUT/dmg/$name/Updater Drill.app"
        hdiutil create -quiet -volname "Updater Drill" -srcfolder "$OUT/dmg/$name" "$dmg"
    else
        cp "$content" "$dmg"
    fi
    detach_images "$dmg"
    sign "$dmg" "${DMG_IDENTITY:-$IDENTITY}" || { echo "  FAIL  could not sign $dmg"; exit 1; }
    sha="${4-$(shasum -a 256 "$dmg" | cut -d' ' -f1)}"
    cat > "$OUT/www/$name.json" <<JSON
{"latest":"$version","releases":[{"version":"$version","date":"2026-12-21","notes":"drill",
"cloud_dmg_url":"http://127.0.0.1:$PORT/$name.dmg","cloud_dmg_sha256":"$sha"}]}
JSON
}

# The slow start gets a path that is awkward for tools that compare text.
app_name() { case "$1" in slowstart) echo "更新 演练.app" ;; *) echo "Updater Drill.app" ;; esac; }
installed() { echo "$OUT/cases/$1/Apps/$(app_name "$1")"; }
state_dir() { echo "$SUPPORT/$PREFIX.$1/Updates"; }
events() { cat "$OUT/cases/$1/events.log" 2>/dev/null || true; }
version_of() { plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"; }
wait_for() { # case, pattern, seconds
    local deadline=$((SECONDS + $3))
    until events "$1" | grep -E "$2" >/dev/null; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.3
    done
}

# check <case> <description> <command...>
check() {
    local name="$1" what="$2"
    shift 2
    if "$@"; then echo "  ok    $what"; else echo "  FAIL  $what"; fi
}
has() { events "$1" | grep -E "$2" >/dev/null; }
hasnt() { ! has "$1" "$2"; }
is_version() { [ "$(version_of "$(installed "$1")")" = "$2" ]; }
intact() { codesign --verify --deep --strict -R="certificate leaf[subject.OU] = \"T98LK79X2K\"" "$(installed "$1")"; }
one_running() { [ "$(lsof -w -t -a -d txt -- "$(installed "$1")/Contents/MacOS/drill" | wc -l | tr -d ' ')" = 1 ]; }
no_leftovers() { local files; files=("$OUT/cases/$1/Apps"/* "$OUT/cases/$1/Apps"/.[!.]*); [ -d "${files[0]}" ] && [ "${#files[@]}" = 2 ] && [ ! -e "${files[1]}" ]; }
# line <case> <pattern>: number of the first matching event
line() { events "$1" | grep -nE "$2" | head -1 | cut -d: -f1; }
before() { local a b; a=$(line "$1" "$2"); b=$(line "$1" "$3"); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }
wait_until_ready() {
    local deadline=$((SECONDS + 60))
    until [ -e "$(state_dir "$1")/ready" ]; do [ "$SECONDS" -lt "$deadline" ] || return 1; sleep 0.1; done
}
launches() { [ "$(events "$1" | grep -c " launched, ")" = "$2" ]; }

# watch_open <case>: notes in the events when the installer's `open -W` for this
# case starts and when it is gone, to see that it does not return early.
watch_open() {
    local deadline=$((SECONDS + 120 + SLOW_START)) seen=0 now
    while [ "$SECONDS" -lt "$deadline" ] && [ ! -e "$OUT/finished" ]; do
        now=0
        # The app calls /private/tmp and /private/var by their short names.
        ps -axww -o args= | grep -F "open -W " | grep -vF grep | grep -F "${OUT#/private}/cases/$1/" >/dev/null && now=1
        if [ "$now" != "$seen" ]; then
            [ "$now" = 1 ] && note "$1" "open -W started" || { note "$1" "open -W gone"; return 0; }
            seen=1
        fi
        sleep 0.1
    done
}
note() { echo "$(date -u +%H:%M:%S.000Z) [drill] $2" >> "$OUT/cases/$1/events.log"; }
# seconds_between <case> <pattern> <pattern>: between the first match of each
seconds_between() {
    local a b
    a=$(events "$1" | grep -E "$2" | head -1 | cut -c1-8)
    b=$(events "$1" | grep -E "$3" | head -1 | cut -c1-8)
    [ -n "$a" ] && [ -n "$b" ] || { echo -1; return; }
    echo $(( ($(date -j -f %H:%M:%S "$b" +%s) - $(date -j -f %H:%M:%S "$a" +%s) + 86400) % 86400 ))
}
# log_seconds <case> <pattern> <pattern>: the same in the installer's own log. A
# process that lives for a moment is easily missed from outside.
log_seconds() {
    local log a b
    log="$(state_dir "$1")/update.log"
    a=$(grep -E "$2" "$log" | tail -1 | cut -c1-19)
    b=$(grep -E "$3" "$log" | tail -1 | cut -c1-19)
    [ -n "$a" ] && [ -n "$b" ] || { echo -1; return; }
    echo $(( $(date -j -f "%Y-%m-%d %H:%M:%S" "$b" +%s) - $(date -j -f "%Y-%m-%d %H:%M:%S" "$a" +%s) ))
}
log_within() { local s; s=$(log_seconds "$1" "$2" "$3"); echo "          $s seconds"; [ "$s" -ge "$4" ] && [ "$s" -le "$5" ]; }
within() { local s; s=$(seconds_between "$1" "$2" "$3"); echo "          $s seconds"; [ "$s" -ge "$4" ] && [ "$s" -le "$5" ]; }

# start <case> [Info.plist key=value...]: installs version 1.0 and opens it
start() {
    local name="$1"
    shift
    make_app "$(installed "$name")" "$name" 1.0 "$IDENTITY" "$@"
    open "$(installed "$name")"
}

# blocked <case> <reason>: the running app was never closed or changed
blocked() {
    wait_for "$1" "FAILED" 60 || true
    sleep 1
    check "$1" "reason: $2" has "$1" "FAILED .*$2"
    check "$1" "still 1.0, signature intact" eval "is_version $1 1.0 && intact $1"
    check "$1" "never closed, still running" eval "launches $1 1 && one_running $1 && hasnt $1 quitting"
    check "$1" "nothing left next to the app" no_leftovers "$1"
}

case_update() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"
    watch_open "$1" & start "$1"
    wait_for "$1" "\[2.0 .*launched" 60 || true
    for _ in $(seq 40); do no_leftovers "$1" && break; sleep 0.3; done
    wait_for "$1" "open -W gone" 10 || true
    check "$1" "open -W did not return before 2.0 was up" before "$1" "\[2.0 .*launched" "open -W gone"
    check "$1" "2.0 installed and running" eval "is_version $1 2.0 && intact $1 && one_running $1"
    check "$1" "previous version removed after the launch was confirmed" no_leftovers "$1"
    check "$1" "download carried no quarantine flag" eval "! xattr -r '$(installed "$1")' | grep quarantine"
}
# The new version needs longer to report in than the installer once allowed.
case_slowstart() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY" DrillSlowStart="$SLOW_START"; publish "$1" 2.0 "$OUT/new/$1.app"
    watch_open "$1" & start "$1"
    wait_for "$1" "starting slowly" 60 || true
    wait_for "$1" "\[2.0 .*launched" $((SLOW_START + 30)) || true
    if [ "$SLOW_START" -le 170 ]; then
        check "$1" "previous version kept until the new one reports in" eval "! no_leftovers $1"
        for _ in $(seq 40); do no_leftovers "$1" && break; sleep 0.3; done
        wait_for "$1" "open -W gone" 10 || true
        check "$1" "open -W did not return before 2.0 was up" before "$1" "\[2.0 .*launched" "open -W gone"
    elif [ "$SLOW_START" -ge 190 ]; then
        check "$1" "the installer stopped waiting after 3 minutes, not earlier" within "$1" "open -W started" "open -W gone" 175 195
    fi
    check "$1" "2.0 stays, in a path with Chinese and a space" eval "is_version $1 2.0 && intact $1 && one_running $1 && no_leftovers $1"
    check "$1" "1.0 was not opened again" eval "[ \"\$(events $1 | grep -c '\[1.0 .*launched')\" = 1 ]"
}
case_busy() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1" DrillBusySeconds=45
    wait_until_ready "$1" || true
    check "$1" "ready while the app is busy" hasnt "$1" "no longer busy"
    wait_for "$1" "\[2.0 .*launched" 60 || true
    check "$1" "quit only after it was no longer busy" before "$1" "no longer busy" quitting
    check "$1" "2.0 installed and running" eval "is_version $1 2.0 && one_running $1"
}
case_reopened() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1" DrillBusySeconds=30
    wait_until_ready "$1" || true
    open -n "$(installed "$1")"
    for _ in $(seq 30); do launches "$1" 2 && break; sleep 0.3; done
    check "$1" "a second 1.0 was opened during the update and follows it" eval "launches $1 2 && has $1 'state: installing'"
    wait_for "$1" "\[2.0 .*launched" 60 || true
    for _ in $(seq 40); do no_leftovers "$1" && break; sleep 0.3; done
    check "$1" "both quit by themselves before 2.0 was opened" eval "[ \"\$(events $1 | sed '/\[2.0 /,\$d' | grep -c quitting)\" = 2 ]"
    check "$1" "only 2.0 is running" eval "is_version $1 2.0 && one_running $1 && no_leftovers $1"
}
case_hangs() { # 1.0 never finishes quitting
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1" DrillHangsOnQuit=1
    wait_for "$1" "hanging" 60 || true
    wait_for "$1" "\[2.0 .*launched" 90 || true
    check "$1" "ended after about a minute" within "$1" hanging "\[2.0 .*launched" 58 80
    check "$1" "2.0 installed, and the only one running" eval "is_version $1 2.0 && intact $1 && one_running $1"
}
case_tampered() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1" DrillBusySeconds=30
    wait_until_ready "$1" || true
    local copy
    for copy in "$OUT/cases/$1/Apps"/.*-update.*/new.app; do echo changed >> "$copy/Contents/MacOS/drill"; done
    wait_for "$1" "FAILED" 60 || true
    sleep 1
    check "$1" "changed after the check, found before opening" eval "has $1 'FAILED .*signatureInvalid' && hasnt $1 '\[2.0 '"
    check "$1" "1.0 is back, signature intact, reopened" eval "is_version $1 1.0 && intact $1 && one_running $1 && no_leftovers $1"
}
case_dmgsigner() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; DMG_IDENTITY=- publish "$1" 2.0 "$OUT/new/$1.app"; start "$1"; blocked "$1" wrongSigner
}
case_adhoc() { make_app "$OUT/new/$1.app" "$1" 2.0 -; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1"; blocked "$1" wrongSigner; }
case_otherteam() { publish "$1" 2.0 "$FOREIGN_APP"; start "$1"; blocked "$1" wrongSigner; }
case_unnotarized() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"
    start "$1" DrillRequiresNotarization=1; blocked "$1" notNotarized
}
case_wrongversion() { make_app "$OUT/new/$1.app" "$1" 1.5 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1"; blocked "$1" wrongVersion; }
case_downgrade() { make_app "$OUT/new/$1.app" "$1" 0.9 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1"; blocked "$1" wrongVersion; }
case_olderoffered() {
    make_app "$OUT/new/$1.app" "$1" 0.9 "$IDENTITY"; publish "$1" 0.9 "$OUT/new/$1.app"; start "$1"
    wait_for "$1" "nothing to install" 30 || true
    check "$1" "an older version is not offered" eval "has $1 'nothing to install' && is_version $1 1.0"
}
# hold_device <case>: reads the device of the mounted disk image until 2 seconds
# after the installer's first attempt to detach it is over. That takes several
# seconds when another program is slow to agree, and must not succeed. The installer
# is stopped in short steps, or it would be done with the image before this can open it.
hold_device() {
    local state image installer device="" step deadline=$((SECONDS + 60))
    state="$(state_dir "$1")"; image="$state/Type4Me-v2.0-cloud.dmg"
    until installer=$(cat "$state/installer" 2>/dev/null) && [ -n "$installer" ]; do
        [ "$SECONDS" -lt "$deadline" ] || return 0
        sleep 0.05
    done
    while [ -z "$device" ] && [ "$SECONDS" -lt "$deadline" ] && kill -STOP "$installer" 2>/dev/null; do
        for step in 1 2 3 4 5; do
            if mount | grep -F "$state/mount" >/dev/null; then
                device=$(hdiutil info | awk -v image="$image" '/^image-path/ { ours = index($0, image) } ours && /^\/dev\/disk/ { print $1; exit }')
                break
            fi
            sleep 0.2
        done
        [ -z "$device" ] || exec 7<"$device"
        kill -CONT "$installer"
        sleep 0.05
    done
    [ -n "$device" ] || return 0
    note "$1" "holding $device"
    while mount | grep -F "$state/mount" >/dev/null && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.1; done
    # The installer gives up after 20 seconds, and still has to detach it by its device.
    [ "$deadline" -lt $((SECONDS + 10)) ] || deadline=$((SECONDS + 10))
    while ps -axww -o args= | grep -F "hdiutil detach $state/mount" | grep -vF grep >/dev/null \
        && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.1; done
    note "$1" "the first attempt to detach it is over"
    sleep 2
    note "$1" "attached while held: $(attached "$image" | grep -c . || true)"
    exec 7<&-
}
case_inuse() { # something reads the disk image's device while it is detached
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"
    hold_device "$1" & start "$1" DrillBusySeconds=45
    wait_until_ready "$1" || true
    cp "$(state_dir "$1")/update.log" "$OUT/cases/$1/update-when-ready.log" || true
    check "$1" "the image stayed attached while its device was in use" has "$1" "attached while held: 1"
    check "$1" "then detached by the name of its device" grep "The disk image was detached as /dev/disk" "$(state_dir "$1")/update.log"
    check "$1" "not attached any more" none_attached "$(state_dir "$1")/"
    wait_for "$1" "\[2.0 .*launched" 90 || true
    for _ in $(seq 40); do no_leftovers "$1" && break; sleep 0.3; done
    check "$1" "2.0 installed and running" eval "is_version $1 2.0 && intact $1 && one_running $1 && no_leftovers $1"
}
case_mountfailure() { # a signed disk image without a volume
    dd if=/dev/zero of="$OUT/new/$1.img" bs=1m count=1 2>/dev/null
    hdiutil convert -quiet "$OUT/new/$1.img" -format UDZO -o "$OUT/new/$1.dmg"
    publish "$1" 2.0 "$OUT/new/$1.dmg"; start "$1" DrillLanguage=en; blocked "$1" mountFailed
}
case_damaged() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"
    printf 'x' | dd of="$OUT/www/$1.dmg" bs=1 seek=2000 conv=notrunc 2>/dev/null
    start "$1"; blocked "$1" checksumMismatch
}
case_nochecksum() { make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app" ""; start "$1"; blocked "$1" invalidRelease; }
case_newfails() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY" DrillFailsToLaunch=1; publish "$1" 2.0 "$OUT/new/$1.app"
    start "$1"
    wait_for "$1" "FAILED" 90 || true
    sleep 1
    check "$1" "2.0 was tried" has "$1" "\[2.0 .*exiting right away"
    check "$1" "open -W returned soon after the crash" log_within "$1" "Launching the new version" "reports that the new version has exited" 0 3
    check "$1" "1.0 back about 10 seconds after the crash" within "$1" "exiting right away" "FAILED" 9 25
    check "$1" "1.0 is back, signature intact, reopened" eval "is_version $1 1.0 && intact $1 && one_running $1 && launches $1 3"
    check "$1" "the reopened app reports the failure" eval "has $1 'FAILED .*launchFailed' && has $1 'asked to show the failure'"
    check "$1" "nothing left next to the app" no_leftovers "$1"
}
case_remembered() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"
    start "$1" DrillOnlyChecks=1
    wait_for "$1" "available updates: \[\"2.0\"\]" 30 || true
    osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationsWithBundleIdentifier('$PREFIX.$1').js.forEach(a => a.terminate)" >/dev/null
    wait_for "$1" quitting 15 || true
    rm "$OUT/www/$1.json"
    sleep 1
    open "$(installed "$1")"
    for _ in $(seq 30); do launches "$1" 2 && break; sleep 0.3; done
    sleep 1
    check "$1" "shown again after a relaunch, without asking the server" \
        eval "launches $1 2 && is_version $1 1.0 && [ \"\$(events $1 | grep -c 'restored updates: \\[\"2.0\"\\], badge: true')\" = 1 ]"
}

CASES="update slowstart busy reopened hangs tampered dmgsigner adhoc unnotarized wrongversion downgrade olderoffered inuse mountfailure damaged nochecksum newfails remembered"
[ -z "$FOREIGN_APP" ] || CASES="$CASES otherteam"
CASES="${ONLY:-$CASES}"
mkdir -p "$OUT/new" "$OUT/results"
running=0
for name in $CASES; do
    defaults delete "$PREFIX.$name" >/dev/null 2>&1 || true
    mkdir -p "$OUT/cases/$name/Apps"
    ( "case_$name" "$name" > "$OUT/results/$name.txt" 2>&1 || echo "  FAIL  the drill itself stopped" >> "$OUT/results/$name.txt" ) &
    running=$((running + 1))
    [ $((running % 4)) != 0 ] || sleep 3
done
for job in $(jobs -p); do [ "$job" = "$SERVER" ] || wait "$job" || true; done

# Ending an app before its installer has seen it start looks like a crash, and the
# installer would put 1.0 back and open it after the drill is over.
installers() {
    local name pid
    for name in $CASES; do
        pid=$(cat "$(state_dir "$name")/installer" 2>/dev/null) || continue
        kill -0 "$pid" 2>/dev/null && echo "$name"
    done
    return 0
}
for _ in $(seq 60); do [ -n "$(installers)" ] || break; sleep 0.5; done
{
    check all "every installer has finished" [ -z "$(installers)" ]
    check all "no disk image left attached" none_attached "$SUPPORT/"
} > "$OUT/results/afterwards.txt"
stop_apps
touch "$OUT/finished" # ends any watch_open that is left
detach_images "$SUPPORT/"
sleep 1

for name in $CASES; do
    log="$(state_dir "$name")/update.log"
    [ ! -f "$log" ] || cp "$log" "$OUT/cases/$name/update.log"
    defaults delete "$PREFIX.$name" >/dev/null 2>&1 || true
    rm -rf "$HOME/Library/Caches/$PREFIX.$name" "$HOME/Library/HTTPStorages/$PREFIX.$name" "$HOME/Library/Preferences/$PREFIX.$name.plist"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -u "$(installed "$name")" >/dev/null 2>&1 || true
done
rm -rf "$SUPPORT"

for name in $CASES afterwards; do
    echo "== $name"
    cat "$OUT/results/$name.txt"
    events "$name" | sed 's/^/    | /'
done | tee "$OUT/summary.txt"
! grep -q FAIL\  "$OUT/summary.txt" || { echo "Some checks failed."; exit 1; }
echo "All checks passed. Evidence: $OUT"
