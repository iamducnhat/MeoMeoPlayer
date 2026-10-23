#!/bin/bash
# Stage and verify a development app, then swap bundles without stopping VMs.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
RUNTIME_VALIDATOR="$ROOT/Scripts/validate-runtime-bridge.py"

SOURCE_APP="${1:-$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app}"
DESTINATION="$HOME/Applications/MeoMeoPlayer.app"
STAGE="$HOME/Applications/.MeoMeoPlayer-stage-$(/usr/bin/uuidgen).app"
BACKUP="$HOME/Applications/.MeoMeoPlayer-previous-$(/usr/bin/uuidgen)"

validate_runtime() {
    local app_path="$1"
    local receipt
    receipt="$(mktemp -t meomeo-runtime-install)"
    if python3 "$RUNTIME_VALIDATOR" --app "$app_path" --require-installable --json-out "$receipt" >/dev/null; then
        /bin/rm -f "$receipt"
        return 0
    fi
    echo "RuntimeBridge validation failed for: $app_path" >&2
    cat "$receipt" >&2
    /bin/rm -f "$receipt"
    return 1
}

[[ $# -le 1 ]] || { echo "Usage: Scripts/install-development-app.sh [SOURCE_APP]" >&2; exit 2; }
[[ -d "$SOURCE_APP" && ! -L "$SOURCE_APP" ]] || { echo "Missing regular app bundle: $SOURCE_APP" >&2; exit 1; }
[[ ! -L "$DESTINATION" ]] || { echo "Refusing to replace a symlink: $DESTINATION" >&2; exit 1; }
IDENTIFIER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist")
[[ "$IDENTIFIER" == "dev.meomeoplayer.emulator" ]] || { echo "Unexpected bundle identifier: $IDENTIFIER" >&2; exit 1; }
[[ -f "$RUNTIME_VALIDATOR" ]] || { echo "Missing RuntimeBridge validator: $RUNTIME_VALIDATOR" >&2; exit 1; }
echo "Validating packaged RuntimeBridge before staging: $SOURCE_APP"
validate_runtime "$SOURCE_APP"
/usr/bin/codesign --verify --deep --strict "$SOURCE_APP"
mkdir -p "$HOME/Applications"
trap 'if [[ -d "$STAGE" ]]; then /bin/rm -rf "$STAGE"; fi' EXIT
/usr/bin/ditto --noextattr --norsrc "$SOURCE_APP" "$STAGE"
/usr/bin/xattr -cr "$STAGE"
echo "Validating staged RuntimeBridge before swap: $STAGE"
validate_runtime "$STAGE"
/usr/bin/codesign --verify --deep --strict "$STAGE"

if [[ -e "$DESTINATION" ]]; then /bin/mv "$DESTINATION" "$BACKUP"; fi
if ! /bin/mv "$STAGE" "$DESTINATION"; then
    if [[ -d "$BACKUP" ]]; then /bin/mv "$BACKUP" "$DESTINATION"; fi
    echo "Install swap failed; previous bundle restored." >&2
    exit 1
fi
echo "Installed: $DESTINATION"
if [[ -d "$BACKUP" ]]; then echo "Previous bundle retained: $BACKUP"; fi
echo "Running app and Android sessions were left active. New code loads on the next app launch."
