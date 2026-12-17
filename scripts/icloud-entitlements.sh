#!/bin/bash
# Gives an app bundle its own iCloud folder and iCloud Keychain access.
#
#   icloud-entitlements.sh <app> <signing identity> <base entitlements> <output entitlements>
#
# macOS refuses to launch an app that claims these entitlements without a
# matching provisioning profile, so they are only added when the profile in this
# repo covers both the bundle ID and the certificate. Any other build keeps the
# base entitlements and syncs through an ordinary iCloud Drive folder.
set -euo pipefail

APP="$1" IDENTITY="$2" BASE="$3" OUTPUT="$4"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROFILE="${PROVISIONING_PROFILE:-$SCRIPT_DIR/Type4Me.provisionprofile}"
INFO_PLIST="$APP/Contents/Info.plist"
EMBEDDED="$APP/Contents/embedded.provisionprofile"

cp "$BASE" "$OUTPUT"
rm -f "$EMBEDDED"

BUNDLE_ID=$(plutil -extract CFBundleIdentifier raw "$INFO_PLIST")
[ "$BUNDLE_ID" = "com.type4me.app" ] && [ "$IDENTITY" != "-" ] || exit 0
IDENTITY_LINE=$(security find-identity -v -p codesigning | grep -F "$IDENTITY" | head -1 || true)
case "$IDENTITY_LINE" in
    *"Developer ID Application:"*"(T98LK79X2K)"*) ;;
    *) exit 0 ;;
esac

# From here on this is a release build. Without the profile it would silently
# move the user's sync data to a different folder, so that is an error.
fail() { echo "ERROR: $1" >&2; exit 1; }
[ -f "$PROFILE" ] || fail "Missing provisioning profile: $PROFILE"

PROFILE_PLIST=$(mktemp)
trap 'rm -f "$PROFILE_PLIST"' EXIT
security cms -D -i "$PROFILE" > "$PROFILE_PLIST" 2>/dev/null || fail "Unreadable profile: $PROFILE"

/usr/bin/python3 -I - "$PROFILE_PLIST" "$OUTPUT" "$INFO_PLIST" "$(awk '{print $2}' <<< "$IDENTITY_LINE")" <<'PY'
import datetime, hashlib, plistlib, sys

profile_path, output, info_path, fingerprint = sys.argv[1:]
team, bundle = "T98LK79X2K", "com.type4me.app"
app_id, container = f"{team}.{bundle}", f"iCloud.{bundle}"

with open(profile_path, "rb") as f:
    profile = plistlib.load(f)
allowed = profile["Entitlements"]

def require(condition, message):
    if not condition:
        sys.exit(f"ERROR: provisioning profile {message}")

require(allowed.get("com.apple.application-identifier") == app_id, f"is not for {app_id}")
require(profile.get("ProvisionsAllDevices"), "is not a Developer ID profile")
certificates = {hashlib.sha1(c).hexdigest().upper() for c in profile["DeveloperCertificates"]}
require(fingerprint in certificates, f"does not include certificate {fingerprint}")
require(container in allowed.get("com.apple.developer.ubiquity-container-identifiers", []), f"lacks {container}")
# An app whose profile has expired does not launch.
years = (profile["ExpirationDate"] - datetime.datetime.now()).days / 365
require(years > 5, f"expires too soon ({profile['ExpirationDate']:%Y-%m-%d})")

with open(output, "rb") as f:
    entitlements = plistlib.load(f)
entitlements.update({
    "com.apple.application-identifier": app_id,
    "com.apple.developer.team-identifier": team,
    "com.apple.developer.icloud-container-environment": "Production",
    "com.apple.developer.icloud-container-identifiers": [container],
    "com.apple.developer.icloud-services": ["CloudDocuments"],
    "com.apple.developer.ubiquity-container-identifiers": [container],
    "keychain-access-groups": [app_id],
})
with open(output, "wb") as f:
    plistlib.dump(entitlements, f)

# Shows the folder, with the app's icon, in iCloud Drive.
with open(info_path, "rb") as f:
    info = plistlib.load(f)
info["NSUbiquitousContainers"] = {container: {
    "NSUbiquitousContainerIsDocumentScopePublic": True,
    "NSUbiquitousContainerName": "Type4Me",
    "NSUbiquitousContainerSupportedFolderLevels": "Any",
}}
with open(info_path, "wb") as f:
    plistlib.dump(info, f)
PY

cp "$PROFILE" "$EMBEDDED"
xattr -c "$EMBEDDED" 2>/dev/null || true
echo "Added the iCloud folder and iCloud Keychain entitlements."
