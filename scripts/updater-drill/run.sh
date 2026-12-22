#!/bin/bash
# End-to-end drill of the in-app updater with small throwaway apps.
#
#   bash scripts/updater-drill/run.sh <new empty output directory>
#
# Every case has its own bundle ID (com.type4me.updaterdrill.*), install
# location and update feed on 127.0.0.1, so the cases run side by side and never
# touch an installed Type4Me, its data or its permissions. Needs the Developer ID
# certificate of team T98LK79X2K, found automatically or given as CODESIGN_IDENTITY.
# FOREIGN_APP is any installed app signed by another team.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/../.." && /bin/pwd -P)"
OUT="${1:?output directory}"
FOREIGN_APP="${FOREIGN_APP:-}"
SUPPORT="$HOME/Library/Application Support/Type4Me Updater Drill"
PREFIX=com.type4me.updaterdrill
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Developer ID Application:.*\(T98LK79X2K\)"/ {print $2; exit}')}"
[ -n "$IDENTITY" ] || { echo "No Developer ID of team T98LK79X2K." >&2; exit 1; }
[ ! -e "$OUT" ] || { echo "$OUT already exists." >&2; exit 1; }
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
# `hdiutil create` sometimes leaves its image attached when several run at once.
detach_images() {
    hdiutil info | awk -v out="$OUT/" '/^image-path/ { ours = index($0, out) } /^\/dev\/disk[0-9]+[ \t]/ && ours { print $1; ours = 0 }' \
        | while read -r disk; do hdiutil detach -quiet "$disk" 2>/dev/null || true; done
}
cleanup() { kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; stop_apps; detach_images; }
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
    codesign --force --options runtime --timestamp=none --sign "$identity" "$app" 2>>"$OUT/build.log"
}

# publish <case> <announced version> <app or file> [sha256]
publish() {
    local name="$1" version="$2" content="$3" dmg="$OUT/www/$1.dmg" sha
    if [ -d "$content" ]; then
        mkdir -p "$OUT/dmg/$name"
        ditto "$content" "$OUT/dmg/$name/Updater Drill.app"
        hdiutil create -quiet -volname "Updater Drill" -srcfolder "$OUT/dmg/$name" "$dmg"
    else
        cp "$content" "$dmg"
    fi
    sha="${4-$(shasum -a 256 "$dmg" | cut -d' ' -f1)}"
    cat > "$OUT/www/$name.json" <<JSON
{"latest":"$version","releases":[{"version":"$version","date":"2026-12-21","notes":"drill",
"cloud_dmg_url":"http://127.0.0.1:$PORT/$name.dmg","cloud_dmg_sha256":"$sha"}]}
JSON
}

installed() { echo "$OUT/cases/$1/Apps/Updater Drill.app"; }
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
one_running() { [ "$(pgrep -f "^$OUT/cases/$1/Apps/Updater Drill.app/Contents/MacOS/drill" | wc -l | tr -d ' ')" = 1 ]; }
no_leftovers() { [ "$(ls -A "$OUT/cases/$1/Apps")" = "Updater Drill.app" ]; }
launches() { [ "$(events "$1" | grep -c " launched, ")" = "$2" ]; }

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
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1"
    wait_for "$1" "\[2.0 .*launched" 60 || true
    for _ in $(seq 40); do no_leftovers "$1" && break; sleep 0.3; done
    check "$1" "2.0 installed and running" eval "is_version $1 2.0 && intact $1 && one_running $1"
    check "$1" "previous version removed after the launch was confirmed" no_leftovers "$1"
    check "$1" "download carried no quarantine flag" eval "! xattr -r '$(installed "$1")' | grep quarantine"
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
case_mountfailure() { echo "not a disk image" > "$OUT/new/$1.bin"; publish "$1" 2.0 "$OUT/new/$1.bin"; start "$1" DrillLanguage=en; blocked "$1" mountFailed; }
case_damaged() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app"
    printf 'x' | dd of="$OUT/www/$1.dmg" bs=1 seek=2000 conv=notrunc 2>/dev/null
    start "$1"; blocked "$1" checksumMismatch
}
case_nochecksum() { make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY"; publish "$1" 2.0 "$OUT/new/$1.app" ""; start "$1"; blocked "$1" checksumMissing; }
case_newfails() {
    make_app "$OUT/new/$1.app" "$1" 2.0 "$IDENTITY" DrillFailsToLaunch=1; publish "$1" 2.0 "$OUT/new/$1.app"; start "$1"
    wait_for "$1" "FAILED" 90 || true
    sleep 1
    check "$1" "2.0 was tried" has "$1" "\[2.0 .*exiting right away"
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

CASES="update adhoc unnotarized wrongversion downgrade olderoffered mountfailure damaged nochecksum newfails remembered"
[ -z "$FOREIGN_APP" ] || CASES="$CASES otherteam"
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
stop_apps
sleep 1

for name in $CASES; do
    log="$SUPPORT/$PREFIX.$name/Updates/update.log"
    [ ! -f "$log" ] || cp "$log" "$OUT/cases/$name/update.log"
    defaults delete "$PREFIX.$name" >/dev/null 2>&1 || true
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -u "$(installed "$name")" >/dev/null 2>&1 || true
done
rm -rf "$SUPPORT"

for name in $CASES; do
    echo "== $name"
    cat "$OUT/results/$name.txt"
    sed 's/^/    | /' "$OUT/cases/$name/events.log"
done | tee "$OUT/summary.txt"
! grep -q FAIL\  "$OUT/summary.txt" || { echo "Some checks failed."; exit 1; }
echo "All checks passed. Evidence: $OUT"
