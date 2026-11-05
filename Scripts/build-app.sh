#!/bin/bash
set -euo pipefail

# Build and package the native MeoMeoPlayer executable. This script owns only the
# local development .app; it does not download Android SDK/system images or
# copy proprietary MuMu assets.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

python3 "$ROOT/Scripts/check-macos-ui-policy.py"
python3 "$ROOT/Scripts/check-host-icon-references.py"

CONFIGURATION="release"
CLEAN=0
DIAGNOSTIC_INCOMPLETE_RUNTIME=0
MANAGED_SYSTEM_PACKAGE="${MEOMEOPLAYER_MANAGED_SYSTEM_PACKAGE:-}"

usage() {
    cat <<'EOF'
Usage: Scripts/build-app.sh [--debug] [--clean] [--diagnostic-incomplete-runtime]
                           [--managed-system-package /absolute/MeoMeoAndroid.meomeosystem]

Build MeoMeoPlayer and package it in ~/Library/Developer/MeoMeoPlayer/AppBuild.
Set ORBIT_BUILD_DIR to choose another local output directory.

  --debug  Build the debug SwiftPM configuration.
  --clean  Run SwiftPM package clean before building.
  --diagnostic-incomplete-runtime  Keep an incomplete RuntimeBridge only as a
                                   marked diagnostic artifact; never install it.
  --managed-system-package PATH    Embed one verified AOSP-only managed Android
                                   package in the app's OrbitAppResources. The
                                   package is validated before and after the
                                   byte-preserving copy. The equivalent
                                   MEOMEOPLAYER_MANAGED_SYSTEM_PACKAGE
                                   environment variable is also supported.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug)
            CONFIGURATION="debug"
            shift
            ;;
        --clean)
            CLEAN=1
            shift
            ;;
        --diagnostic-incomplete-runtime)
            DIAGNOSTIC_INCOMPLETE_RUNTIME=1
            shift
            ;;
        --managed-system-package)
            if [[ $# -lt 2 ]]; then
                echo "build-app.sh: --managed-system-package requires an absolute package path" >&2
                exit 2
            fi
            MANAGED_SYSTEM_PACKAGE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "build-app.sh: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "build-app.sh: macOS is required for the SwiftUI app and codesign" >&2
    exit 2
fi

if [[ ! -f "$ROOT/Package.swift" ]]; then
    echo "build-app.sh: Package.swift is missing" >&2
    exit 2
fi

if [[ ! -f "$ROOT/Packaging/Info.plist" || ! -f "$ROOT/Packaging/Orbit.entitlements" ]]; then
    echo "build-app.sh: packaging metadata is incomplete" >&2
    exit 2
fi

XCRUN="/usr/bin/xcrun"
DITTO="/usr/bin/ditto"
INSTALL="/usr/bin/install"
CODESIGN="/usr/bin/codesign"
PLUTIL="/usr/bin/plutil"
FILE_TOOL="/usr/bin/file"
SHA256_TOOL="/usr/bin/shasum"
STAT_TOOL="/usr/bin/stat"

for tool in "$XCRUN" "$DITTO" "$INSTALL" "$CODESIGN" "$PLUTIL" "$FILE_TOOL" "$SHA256_TOOL" "$STAT_TOOL"; do
    if [[ ! -x "$tool" ]]; then
        echo "build-app.sh: required tool is missing: $tool" >&2
        exit 2
    fi
done

SWIFT_BIN="$("$XCRUN" --find swift)"
if [[ ! -x "$SWIFT_BIN" ]]; then
    echo "build-app.sh: xcrun did not return an executable Swift toolchain" >&2
    exit 2
fi

SDK_VERSION="$("$XCRUN" --sdk macosx --show-sdk-version)"
if [[ "${SDK_VERSION%%.*}" -lt 27 ]]; then
    echo "build-app.sh: MeoMeoPlayer requires the macOS 27 SDK or newer (selected: $SDK_VERSION)" >&2
    exit 2
fi

# Xcode 27's native SwiftPM build system avoids the resource-finder path
# issue seen with the default engine and keeps memory pressure bounded on the
# target 18 GB Apple Silicon development machine.
SWIFT_SCRATCH_DIR="${MEOMEOPLAYER_SWIFT_BUILD_DIR:-$HOME/Library/Developer/MeoMeoPlayer/SwiftProductBuild}"
SWIFT_BUILD_FLAGS=(--build-system native --jobs 2 --scratch-path "$SWIFT_SCRATCH_DIR")

# Documents can be managed by File Provider, which restores FinderInfo on app
# and resource-bundle directories after xattr cleanup. Assemble and sign on a
# local developer path so this metadata cannot invalidate the final signature.
BUILD_DIR="${ORBIT_BUILD_DIR:-$HOME/Library/Developer/MeoMeoPlayer/AppBuild}"
PRODUCT_NAME="MeoMeoPlayer"
RUNTIME_PRODUCT_NAME="MeoMeoRuntime"
APP="$BUILD_DIR/$PRODUCT_NAME.app"
RUNTIME_SOURCE="$ROOT/RuntimeBridge"
RUNTIME_VENV_SOURCE="$RUNTIME_SOURCE/.runtime-venv"
RUNTIME_PYTHON_SOURCE="$RUNTIME_SOURCE/python"
RUNTIME_BUNDLE="$APP/Contents/Resources/RuntimeBridge"
RUNTIME_VENV_BUNDLE="$RUNTIME_BUNDLE/.runtime-venv"
RUNTIME_PYTHON_BUNDLE="$RUNTIME_BUNDLE/python"
RUNTIME_CLI_BUNDLE="$APP/Contents/Helpers/$RUNTIME_PRODUCT_NAME"
RUNTIME_VALIDATOR="$ROOT/Scripts/validate-runtime-bridge.py"
RUNTIME_VALIDATOR_AVAILABLE=false
RUNTIME_VALIDATION_STATUS="not_present"
RUNTIME_VALIDATION_RECEIPT=""
RUNTIME_INSTALLABLE_JSON=false
APP_RESOURCE_VALIDATOR="$ROOT/Scripts/validate-meomeo-app-resources.py"
MANAGED_SYSTEM_VALIDATOR="$ROOT/Scripts/validate-managed-system-package.py"
APP_RESOURCE_HOME_MANIFEST="$ROOT/GuestTools/MeoMeoHome/AndroidManifest.xml"
APP_RESOURCE_ROOT_MANIFEST="$ROOT/GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager/AndroidManifest.xml"
APP_RESOURCE_VALIDATION_STATUS="not_run"
APP_RESOURCE_VALIDATION_RECEIPT=""
APP_RESOURCE_PREFLIGHT_TMP=""
DISPLAY_WATCHER_BUILD_TMP=""
DISPLAY_WATCHER_JAR_BUILD=""
DISPLAY_WATCHER_RECEIPT_BUILD=""
MANAGED_SYSTEM_SOURCE_REPORT_TMP=""
MANAGED_SYSTEM_COMPARE_REPORT_TMP=""
MANAGED_SYSTEM_FINAL_COMPARE_TMP=""
MANAGED_SYSTEM_INCLUDED=false
MANAGED_SYSTEM_RELEASE_ID=""
MANAGED_SYSTEM_MANIFEST_SHA256=""
MANAGED_SYSTEM_LOGICAL_BYTES=0
MANAGED_SYSTEM_FILE_COUNT=0
MANAGED_SYSTEM_RESOURCE_PATH="Contents/Resources/OrbitAppResources/MeoMeoAndroid.meomeosystem"

cleanup_app_resource_preflight() {
    if [[ -n "$APP_RESOURCE_PREFLIGHT_TMP" ]]; then
        /bin/rm -f "$APP_RESOURCE_PREFLIGHT_TMP"
    fi
    if [[ -n "$DISPLAY_WATCHER_BUILD_TMP" ]]; then
        /bin/rm -rf "$DISPLAY_WATCHER_BUILD_TMP"
    fi
    if [[ -n "$MANAGED_SYSTEM_SOURCE_REPORT_TMP" ]]; then
        /bin/rm -f "$MANAGED_SYSTEM_SOURCE_REPORT_TMP"
    fi
    if [[ -n "$MANAGED_SYSTEM_COMPARE_REPORT_TMP" ]]; then
        /bin/rm -f "$MANAGED_SYSTEM_COMPARE_REPORT_TMP"
    fi
    if [[ -n "$MANAGED_SYSTEM_FINAL_COMPARE_TMP" ]]; then
        /bin/rm -f "$MANAGED_SYSTEM_FINAL_COMPARE_TMP"
    fi
}
trap cleanup_app_resource_preflight EXIT

if [[ -n "$MANAGED_SYSTEM_PACKAGE" ]]; then
    if [[ ! -f "$MANAGED_SYSTEM_VALIDATOR" ]]; then
        echo "build-app.sh: managed system package validator is missing: $MANAGED_SYSTEM_VALIDATOR" >&2
        exit 1
    fi
    if [[ "$MANAGED_SYSTEM_PACKAGE" != /* ]]; then
        echo "build-app.sh: managed system package must be an absolute path: $MANAGED_SYSTEM_PACKAGE" >&2
        exit 2
    fi
    MANAGED_SYSTEM_SOURCE_REPORT_TMP="$(mktemp -t meomeo-managed-system-source)"
    if ! python3 "$MANAGED_SYSTEM_VALIDATOR" \
        --package "$MANAGED_SYSTEM_PACKAGE" \
        --json-out "$MANAGED_SYSTEM_SOURCE_REPORT_TMP" \
        >/dev/null; then
        echo "build-app.sh: refusing an invalid managed Android package: $MANAGED_SYSTEM_PACKAGE" >&2
        exit 1
    fi
    read -r MANAGED_SYSTEM_RELEASE_ID MANAGED_SYSTEM_MANIFEST_SHA256 MANAGED_SYSTEM_LOGICAL_BYTES MANAGED_SYSTEM_FILE_COUNT < <(
        python3 - "$MANAGED_SYSTEM_SOURCE_REPORT_TMP" <<'PY'
import json
import sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
print(value["release_id"], value["manifest_sha256"], value["logical_bytes"], value["file_count"])
PY
    )
    MANAGED_SYSTEM_INCLUDED=true
    echo "[MeoMeoPlayer] validated AOSP-only managed system package"
    echo "[MeoMeoPlayer] managed_system_release_id=$MANAGED_SYSTEM_RELEASE_ID"
    echo "[MeoMeoPlayer] managed_system_manifest_sha256=$MANAGED_SYSTEM_MANIFEST_SHA256"
    echo "[MeoMeoPlayer] managed_system_logical_bytes=$MANAGED_SYSTEM_LOGICAL_BYTES"
    echo "[MeoMeoPlayer] managed_system_file_count=$MANAGED_SYSTEM_FILE_COUNT"
fi

if [[ -f "$RUNTIME_SOURCE/runtime_bridge.py" ]]; then
    if [[ ! -f "$RUNTIME_VALIDATOR" ]]; then
        if (( DIAGNOSTIC_INCOMPLETE_RUNTIME )); then
            echo "[MeoMeoPlayer] RuntimeBridge validator is missing; keeping a diagnostic-incomplete artifact" >&2
            RUNTIME_VALIDATION_STATUS="diagnostic_incomplete"
        else
            echo "build-app.sh: RuntimeBridge source exists but its validator is missing: $RUNTIME_VALIDATOR" >&2
            exit 1
        fi
    else
        RUNTIME_VALIDATOR_AVAILABLE=true
        preflight_report="$(mktemp -t meomeo-runtime-bridge-preflight)"
        if python3 "$RUNTIME_VALIDATOR" --source "$RUNTIME_SOURCE" --json-out "$preflight_report" >/dev/null; then
            RUNTIME_VALIDATION_STATUS="passed"
            echo "[MeoMeoPlayer] RuntimeBridge source validation passed"
        elif (( DIAGNOSTIC_INCOMPLETE_RUNTIME )); then
            RUNTIME_VALIDATION_STATUS="diagnostic_incomplete"
            echo "[MeoMeoPlayer] RuntimeBridge source validation is incomplete; diagnostic mode was explicitly requested" >&2
            cat "$preflight_report" >&2
        else
            echo "build-app.sh: RuntimeBridge source exists but has no usable self-contained Python/dependencies" >&2
            cat "$preflight_report" >&2
            /bin/rm -f "$preflight_report"
            exit 1
        fi
        /bin/rm -f "$preflight_report"
    fi
fi

# A dangling runtime alias survives ditto but breaks recursive metadata cleanup
# and signing later. Report its source path before starting app assembly.
if [[ -x "$RUNTIME_PYTHON_SOURCE/bin/python3.13" ]]; then
    while IFS= read -r -d '' runtime_link; do
        if [[ ! -e "$runtime_link" ]]; then
            echo "build-app.sh: standalone Python contains a dangling symlink: $runtime_link" >&2
            echo "Repair or preserve that link outside RuntimeBridge/python before building the app." >&2
            exit 1
        fi
    done < <(find "$RUNTIME_PYTHON_SOURCE" -type l -print0)
fi

# The Android APKs are required inputs to every normal installable host app.
# Validate them before SwiftPM or app-bundle assembly so an ignored, stale
# MeoMeoRoot.apk cannot silently survive a guest version bump.  Reuse the same
# compiled-resource/signing validator used by the guest image build.
APP_RESOURCE_HOME_APK="$ROOT/Sources/OrbitApp/Resources/MeoMeoHome.apk"
APP_RESOURCE_ROOT_APK="$ROOT/Sources/OrbitApp/Resources/MeoMeoRoot.apk"
if [[ ! -f "$APP_RESOURCE_VALIDATOR" ]]; then
    echo "build-app.sh: Android app-resource validator is missing: $APP_RESOURCE_VALIDATOR" >&2
    exit 1
fi
for app_resource in "$APP_RESOURCE_HOME_APK" "$APP_RESOURCE_ROOT_APK"; do
    if [[ ! -f "$app_resource" ]]; then
        echo "build-app.sh: required Android APK resource is missing: $app_resource" >&2
        exit 1
    fi
done
for app_manifest in "$APP_RESOURCE_HOME_MANIFEST" "$APP_RESOURCE_ROOT_MANIFEST"; do
    if [[ ! -f "$app_manifest" ]]; then
        echo "build-app.sh: Android app source manifest is missing: $app_manifest" >&2
        exit 1
    fi
done

ANDROID_SDK_DIR="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
ANDROID_BUILD_TOOLS_DIR=""
ANDROID_AAPT2="${MEOMEOPLAYER_AAPT2:-}"
ANDROID_APKSIGNER="${MEOMEOPLAYER_APKSIGNER:-}"
if [[ -z "$ANDROID_AAPT2" || -z "$ANDROID_APKSIGNER" ]]; then
    if [[ -d "$ANDROID_SDK_DIR/build-tools" ]]; then
        ANDROID_BUILD_TOOLS_DIR="$(find "$ANDROID_SDK_DIR/build-tools" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort | tail -n 1)"
    fi
    [[ -n "$ANDROID_AAPT2" ]] || ANDROID_AAPT2="$ANDROID_BUILD_TOOLS_DIR/aapt2"
    [[ -n "$ANDROID_APKSIGNER" ]] || ANDROID_APKSIGNER="$ANDROID_BUILD_TOOLS_DIR/apksigner"
fi
for android_tool in "$ANDROID_AAPT2" "$ANDROID_APKSIGNER"; do
    if [[ ! -x "$android_tool" ]]; then
        echo "build-app.sh: Android APK validation tool is missing or not executable: $android_tool" >&2
        echo "Set ANDROID_SDK_ROOT or MEOMEOPLAYER_AAPT2/MEOMEOPLAYER_APKSIGNER." >&2
        exit 1
    fi
done

APP_RESOURCE_PREFLIGHT_TMP="$(mktemp -t meomeo-app-resources-preflight)"
if python3 "$APP_RESOURCE_VALIDATOR" \
    --home-apk "$APP_RESOURCE_HOME_APK" \
    --root-apk "$APP_RESOURCE_ROOT_APK" \
    --home-manifest "$APP_RESOURCE_HOME_MANIFEST" \
    --root-manifest "$APP_RESOURCE_ROOT_MANIFEST" \
    --aapt2 "$ANDROID_AAPT2" \
    --apksigner "$ANDROID_APKSIGNER" \
    --output "$APP_RESOURCE_PREFLIGHT_TMP" \
    >/dev/null; then
    APP_RESOURCE_VALIDATION_STATUS="passed"
    echo "[MeoMeoPlayer] Android app-resource validation passed"
else
    echo "build-app.sh: Android APK resources are missing, stale, unsigned, or incomplete" >&2
    cat "$APP_RESOURCE_PREFLIGHT_TMP" >&2 2>/dev/null || true
    exit 1
fi

# Build the guest display watcher from the current Java sources on every app
# build.  The temporary output is outside the checkout so an ignored/stale
# JAR can never silently become an app resource.  The helper is a required
# input to the normal app package; a missing SDK or JDK is a hard failure.
DISPLAY_WATCHER_BUILD_SCRIPT="$ROOT/GuestTools/DisplayWatcher/build.sh"
DISPLAY_WATCHER_SOURCE_DIR="$ROOT/GuestTools/DisplayWatcher/src"
if [[ ! -x "$DISPLAY_WATCHER_BUILD_SCRIPT" || ! -d "$DISPLAY_WATCHER_SOURCE_DIR" ]]; then
    echo "build-app.sh: DisplayWatcher source/build script is missing" >&2
    exit 1
fi
if [[ ! -d "$ANDROID_SDK_DIR" ]]; then
    echo "build-app.sh: DisplayWatcher requires a local Android SDK 36 at $ANDROID_SDK_DIR" >&2
    exit 1
fi
DISPLAY_WATCHER_JAVAC="$(command -v javac || true)"
if [[ ! -x "$DISPLAY_WATCHER_JAVAC" ]]; then
    echo "build-app.sh: DisplayWatcher requires a JDK with executable javac on PATH" >&2
    exit 1
fi
DISPLAY_WATCHER_BUILD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-display-watcher-app-build.XXXXXX")"
DISPLAY_WATCHER_JAR_BUILD="$DISPLAY_WATCHER_BUILD_TMP/MeoMeoDisplayWatcher.jar"
DISPLAY_WATCHER_RECEIPT_BUILD="$DISPLAY_WATCHER_BUILD_TMP/MeoMeoDisplayWatcherBuild.json"
if ! "$DISPLAY_WATCHER_BUILD_SCRIPT" \
    --sdk "$ANDROID_SDK_DIR" \
    --output "$DISPLAY_WATCHER_JAR_BUILD" \
    --receipt "$DISPLAY_WATCHER_RECEIPT_BUILD" \
    >/dev/null; then
    echo "build-app.sh: DisplayWatcher helper build failed; refusing an app without a fresh helper" >&2
    exit 1
fi
for display_watcher_artifact in "$DISPLAY_WATCHER_JAR_BUILD" "$DISPLAY_WATCHER_RECEIPT_BUILD"; do
    if [[ ! -f "$display_watcher_artifact" || -L "$display_watcher_artifact" ]]; then
        echo "build-app.sh: DisplayWatcher build did not produce a regular artifact: $display_watcher_artifact" >&2
        exit 1
    fi
done

if (( CLEAN )); then
    echo "[MeoMeoPlayer] cleaning SwiftPM package"
    "$SWIFT_BIN" package clean
fi

echo "[MeoMeoPlayer] building product $PRODUCT_NAME ($CONFIGURATION)"
"$SWIFT_BIN" build "${SWIFT_BUILD_FLAGS[@]}" --configuration "$CONFIGURATION" --product "$PRODUCT_NAME"
echo "[MeoMeoPlayer] building helper product $RUNTIME_PRODUCT_NAME ($CONFIGURATION)"
"$SWIFT_BIN" build "${SWIFT_BUILD_FLAGS[@]}" --configuration "$CONFIGURATION" --product "$RUNTIME_PRODUCT_NAME"
BIN_DIR="$("$SWIFT_BIN" build "${SWIFT_BUILD_FLAGS[@]}" --configuration "$CONFIGURATION" --show-bin-path)"
EXECUTABLE="$BIN_DIR/$PRODUCT_NAME"
RUNTIME_CLI_EXECUTABLE="$BIN_DIR/$RUNTIME_PRODUCT_NAME"
if [[ ! -x "$EXECUTABLE" ]]; then
    echo "build-app.sh: SwiftPM did not produce an executable at $EXECUTABLE" >&2
    exit 1
fi
if [[ ! -x "$RUNTIME_CLI_EXECUTABLE" ]]; then
    echo "build-app.sh: SwiftPM did not produce the runtime helper at $RUNTIME_CLI_EXECUTABLE" >&2
    exit 1
fi
EXECUTABLE_MIN_OS="$("$XCRUN" vtool -show-build "$EXECUTABLE" | awk '$1 == "minos" { print $2; exit }')"
if [[ -z "$EXECUTABLE_MIN_OS" || "${EXECUTABLE_MIN_OS%%.*}" -lt 27 ]]; then
    echo "build-app.sh: executable deployment target must be macOS 27 or newer (got: $EXECUTABLE_MIN_OS)" >&2
    exit 1
fi
RUNTIME_CLI_MIN_OS="$("$XCRUN" vtool -show-build "$RUNTIME_CLI_EXECUTABLE" | awk '$1 == "minos" { print $2; exit }')"
if [[ -z "$RUNTIME_CLI_MIN_OS" || "${RUNTIME_CLI_MIN_OS%%.*}" -lt 27 ]]; then
    echo "build-app.sh: runtime helper deployment target must be macOS 27 or newer (got: $RUNTIME_CLI_MIN_OS)" >&2
    exit 1
fi

mkdir -p "$BUILD_DIR"
/bin/rm -rf "$APP"

echo "[MeoMeoPlayer] assembling app bundle"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
"$INSTALL" -m 0755 "$EXECUTABLE" "$APP/Contents/MacOS/$PRODUCT_NAME"
"$INSTALL" -m 0755 "$RUNTIME_CLI_EXECUTABLE" "$RUNTIME_CLI_BUNDLE"
"$INSTALL" -m 0644 "$ROOT/Packaging/Info.plist" "$APP/Contents/Info.plist"
"$INSTALL" -m 0644 "$ROOT/LICENSE" "$APP/Contents/Resources/MeoMeoPlayer-LICENSE.txt"
"$INSTALL" -m 0644 "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
if [[ "$("$PLUTIL" -extract LSMinimumSystemVersion raw -o - "$APP/Contents/Info.plist")" != "27.0" ]]; then
    echo "build-app.sh: packaged minimum macOS version must be 27.0" >&2
    exit 1
fi

# SwiftPM resource bundles are part of the product output. Copy every bundle
# beside the executable so resources remain available inside the .app.
shopt -s nullglob
for resource_bundle in "$BIN_DIR"/MeoMeoPlayer_*.bundle; do
    "$DITTO" "$resource_bundle" "$APP/Contents/Resources/$(basename "$resource_bundle")"
done
shopt -u nullglob

# Keep project resources explicit and inspectable. These directories are
# optional while the product is being built; no placeholder runtime is made.
has_files() {
    [[ -d "$1" ]] && [[ -n "$(find "$1" -type f -print -quit)" ]]
}

if has_files "$ROOT/Sources/OrbitApp/Resources"; then
    "$DITTO" "$ROOT/Sources/OrbitApp/Resources" "$APP/Contents/Resources/OrbitAppResources"
fi

# A released app may carry one complete, Google-free managed Android system
# package.  Keep the package under Resources, where the manager can adopt it
# through the same transactional installer used by manual import.  Never run
# a recursive code-sign pass over this directory: the embedded emulator
# contains its own signed Mach-O files, and their bytes are verified before and
# after the host app signature is applied.
MANAGED_SYSTEM_RESOURCE_DIR="$APP/Contents/Resources/OrbitAppResources"
MANAGED_SYSTEM_RESOURCE_DEST="$MANAGED_SYSTEM_RESOURCE_DIR/MeoMeoAndroid.meomeosystem"
if [[ -e "$MANAGED_SYSTEM_RESOURCE_DEST" || -L "$MANAGED_SYSTEM_RESOURCE_DEST" ]]; then
    /bin/rm -rf "$MANAGED_SYSTEM_RESOURCE_DEST"
fi
if [[ "$MANAGED_SYSTEM_INCLUDED" == true ]]; then
    mkdir -p "$MANAGED_SYSTEM_RESOURCE_DIR"
    echo "[MeoMeoPlayer] embedding AOSP-only managed system package"
    # ditto preserves regular-file bytes and relative symlinks.  The package
    # validator below compares every inventoried byte, rather than trusting
    # the copy tool or its metadata.
    "$DITTO" "$MANAGED_SYSTEM_PACKAGE" "$MANAGED_SYSTEM_RESOURCE_DEST"
    MANAGED_SYSTEM_COMPARE_REPORT_TMP="$(mktemp -t meomeo-managed-system-copy)"
    if ! python3 "$MANAGED_SYSTEM_VALIDATOR" \
        --compare "$MANAGED_SYSTEM_PACKAGE" "$MANAGED_SYSTEM_RESOURCE_DEST" \
        --json-out "$MANAGED_SYSTEM_COMPARE_REPORT_TMP" \
        >/dev/null; then
        echo "build-app.sh: embedded managed Android package failed byte-identity verification" >&2
        exit 1
    fi
    python3 - "$MANAGED_SYSTEM_COMPARE_REPORT_TMP" "$APP/Contents/Resources/MeoMeoAndroidEmbeddingValidation.json" <<'PY'
import json
import sys
source = json.load(open(sys.argv[1], encoding="utf-8"))
result = {
    "schema": "meomeoplayer.android-system-embedding.v1",
    "status": source["status"],
    "release_id": source["left"]["release_id"],
    "manifest_sha256": source["manifest_sha256"],
    "logical_bytes": source["logical_bytes"],
    "file_count": source["file_count"],
    "resource_path": "Contents/Resources/OrbitAppResources/MeoMeoAndroid.meomeosystem",
    "package_code_signature_bytes_rechecked": True,
}
with open(sys.argv[2], "w", encoding="utf-8") as output:
    json.dump(result, output, indent=2, sort_keys=True)
    output.write("\n")
PY
    echo "[MeoMeoPlayer] managed system package copy verified byte-identical"
fi

# Keep the watcher beside the other shared OrbitApp resources so both the
# manager and generated instance apps use the same signed resource lookup.
# Always install the freshly built pair after copying source resources.
DISPLAY_WATCHER_RESOURCE_DIR="$APP/Contents/Resources/OrbitAppResources"
mkdir -p "$DISPLAY_WATCHER_RESOURCE_DIR"
DISPLAY_WATCHER_RESOURCE_JAR="$DISPLAY_WATCHER_RESOURCE_DIR/MeoMeoDisplayWatcher.jar"
DISPLAY_WATCHER_RESOURCE_RECEIPT="$DISPLAY_WATCHER_RESOURCE_DIR/MeoMeoDisplayWatcherBuild.json"
"$INSTALL" -m 0644 "$DISPLAY_WATCHER_JAR_BUILD" "$DISPLAY_WATCHER_RESOURCE_JAR"
"$INSTALL" -m 0644 "$DISPLAY_WATCHER_RECEIPT_BUILD" "$DISPLAY_WATCHER_RESOURCE_RECEIPT"
DISPLAY_WATCHER_JAR_SHA256="$(python3 - "$DISPLAY_WATCHER_RESOURCE_JAR" "$DISPLAY_WATCHER_RESOURCE_RECEIPT" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

jar = Path(sys.argv[1])
receipt = Path(sys.argv[2])
if jar.is_symlink() or not jar.is_file() or receipt.is_symlink() or not receipt.is_file():
    raise SystemExit("DisplayWatcher app resources must be regular files")
hasher = hashlib.sha256()
with jar.open("rb") as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        hasher.update(chunk)
actual = hasher.hexdigest()
metadata = json.loads(receipt.read_text(encoding="utf-8"))
if metadata.get("schema") != "meomeoplayer.display-watcher-build.v1":
    raise SystemExit("DisplayWatcher build receipt schema is invalid")
if metadata.get("jar_sha256") != actual:
    raise SystemExit("DisplayWatcher build receipt does not match the packaged JAR")
if metadata.get("jar_bytes") != jar.stat().st_size:
    raise SystemExit("DisplayWatcher build receipt size does not match the packaged JAR")
inventory = metadata.get("source_file_inventory_sha256")
if not isinstance(inventory, str) or len(inventory) != 64:
    raise SystemExit("DisplayWatcher build receipt has no source inventory digest")
print(actual)
PY
)"
DISPLAY_WATCHER_BUNDLED=true
DISPLAY_WATCHER_RESOURCE_PATH="Contents/Resources/OrbitAppResources/MeoMeoDisplayWatcher.jar"
DISPLAY_WATCHER_BUILD_RECEIPT_PATH="Contents/Resources/OrbitAppResources/MeoMeoDisplayWatcherBuild.json"

APP_RESOURCE_VALIDATION_RECEIPT="Contents/Resources/MeoMeoAppResourceValidation.json"
"$INSTALL" -m 0644 "$APP_RESOURCE_PREFLIGHT_TMP" \
    "$APP/$APP_RESOURCE_VALIDATION_RECEIPT"

python3 "$ROOT/Scripts/compile-app-icons.py" --resources "$APP/Contents/Resources"

RUNTIME_BRIDGE_BUNDLED=false
RUNTIME_VENV_BUNDLED=false
RUNTIME_PYTHON_BUNDLED=false
RUNTIME_PYTHON_FRAMEWORK_BUNDLED=false
RUNTIME_PYTHON_SELF_CONTAINED=false
RUNTIME_PYTHON_MODE="unavailable"
RUNTIME_PYTHON_HOST_EXECUTABLE=""
RUNTIME_PYTHON_FRAMEWORK_HOST_PATH=""
RUNTIME_BRIDGE_LAUNCHER=""
DISPLAY_WATCHER_BUNDLED="${DISPLAY_WATCHER_BUNDLED:-false}"
DISPLAY_WATCHER_RESOURCE_PATH="${DISPLAY_WATCHER_RESOURCE_PATH:-}"
DISPLAY_WATCHER_BUILD_RECEIPT_PATH="${DISPLAY_WATCHER_BUILD_RECEIPT_PATH:-}"
DISPLAY_WATCHER_JAR_SHA256="${DISPLAY_WATCHER_JAR_SHA256:-}"

# The bridge source, its bootstrap venv, and the standalone runtime have
# different lifecycle and portability properties. Keep the source small and
# inspectable. The standalone runtime is copied separately so it cannot be
# accidentally omitted by the source filter or mixed with the development
# environment.
if [[ -f "$RUNTIME_SOURCE/runtime_bridge.py" ]]; then
    mkdir -p "$RUNTIME_BUNDLE"
    while IFS= read -r -d '' runtime_file; do
        runtime_relative="${runtime_file#"$RUNTIME_SOURCE"/}"
        runtime_destination="$RUNTIME_BUNDLE/$runtime_relative"
        mkdir -p "$(dirname -- "$runtime_destination")"
        if [[ -L "$runtime_file" ]]; then
            ln -s "$(readlink "$runtime_file")" "$runtime_destination"
        else
            "$DITTO" "$runtime_file" "$runtime_destination"
        fi
    done < <(
        find "$RUNTIME_SOURCE" \
            \( \
                -path "$RUNTIME_SOURCE/.runtime-venv" -o \
                -path "$RUNTIME_SOURCE/.runtime-venv/*" -o \
                -path "$RUNTIME_SOURCE/python" -o \
                -path "$RUNTIME_SOURCE/python/*" -o \
                -path "$RUNTIME_SOURCE/tests" -o \
                -path "$RUNTIME_SOURCE/tests/*" -o \
                -path '*/__pycache__' -o \
                -path '*/__pycache__/*' \
            \) -prune -o \
            \( -type f -o -type l \) ! -name '*.pyc' -print0
    )
    RUNTIME_BRIDGE_BUNDLED=true
fi

# A project-local venv is useful for development and protobuf generation, but
# it may point at Homebrew's Python framework. Once the standalone runtime is
# available it is deliberately left out of the app so the bundle has no
# latent host-Python dependency. It remains available in the checkout.
if [[ -x "$RUNTIME_PYTHON_SOURCE/bin/python3.13" ]]; then
    mkdir -p "$RUNTIME_PYTHON_BUNDLE"
    "$DITTO" "$RUNTIME_PYTHON_SOURCE" "$RUNTIME_PYTHON_BUNDLE"
    RUNTIME_PYTHON_BUNDLED=true
    RUNTIME_PYTHON_SELF_CONTAINED=true
    RUNTIME_PYTHON_MODE="standalone_python_build_standalone"
fi

if [[ "$RUNTIME_PYTHON_BUNDLED" != true ]] && has_files "$RUNTIME_VENV_SOURCE"; then
    mkdir -p "$RUNTIME_BUNDLE"
    while IFS= read -r -d '' venv_file; do
        venv_relative="${venv_file#"$RUNTIME_VENV_SOURCE"/}"
        venv_destination="$RUNTIME_VENV_BUNDLE/$venv_relative"
        mkdir -p "$(dirname -- "$venv_destination")"
        if [[ -L "$venv_file" ]]; then
            ln -s "$(readlink "$venv_file")" "$venv_destination"
        else
            "$DITTO" "$venv_file" "$venv_destination"
        fi
    done < <(
        find "$RUNTIME_VENV_SOURCE" \
            \( -path '*/__pycache__' -o -path '*/__pycache__/*' \) -prune -o \
            \( -type f -o -type l \) ! -name '*.pyc' -print0
    )
    RUNTIME_VENV_BUNDLED=true
fi

if [[ -f "$RUNTIME_VENV_SOURCE/pyvenv.cfg" ]]; then
    RUNTIME_PYTHON_HOST_EXECUTABLE="$(awk -F ' = ' '$1 == "executable" { print $2; exit }' "$RUNTIME_VENV_SOURCE/pyvenv.cfg")"
    if [[ -n "$RUNTIME_PYTHON_HOST_EXECUTABLE" ]]; then
        RUNTIME_PYTHON_MODE="project_venv_host_python"
    else
        RUNTIME_PYTHON_MODE="project_venv"
    fi
    if [[ "$RUNTIME_PYTHON_HOST_EXECUTABLE" == */Python.framework/Versions/* ]]; then
        RUNTIME_PYTHON_FRAMEWORK_HOST_PATH="${RUNTIME_PYTHON_HOST_EXECUTABLE%%/Versions/*}"
        RUNTIME_PYTHON_MODE="project_venv_host_framework"
    fi
fi

if [[ "$RUNTIME_PYTHON_BUNDLED" == true ]]; then
    RUNTIME_PYTHON_MODE="standalone_python_build_standalone"
    RUNTIME_PYTHON_SELF_CONTAINED=true
    RUNTIME_PYTHON_HOST_EXECUTABLE=""
    RUNTIME_PYTHON_FRAMEWORK_HOST_PATH=""
fi

if [[ "$RUNTIME_PYTHON_BUNDLED" == true ]]; then
    # The standalone distribution contains CPython and native extension
    # modules. Sign each nested Mach-O before signing the enclosing app so the
    # app's deep verification does not rely on an unsigned copied runtime.
    echo "[MeoMeoPlayer] signing standalone Python Mach-O files"
    RUNTIME_MACHO_COUNT=0
    while IFS= read -r -d '' runtime_macho; do
        runtime_description="$($FILE_TOOL "$runtime_macho")"
        if [[ "$runtime_description" == *Mach-O* ]]; then
            "$CODESIGN" --force --sign - --timestamp=none "$runtime_macho"
            "$CODESIGN" --verify --strict "$runtime_macho"
            RUNTIME_MACHO_COUNT=$((RUNTIME_MACHO_COUNT + 1))
        fi
    done < <(find "$RUNTIME_PYTHON_BUNDLE" -type f -print0)
    if (( RUNTIME_MACHO_COUNT == 0 )); then
        echo "build-app.sh: standalone Python bundle contains no Mach-O files" >&2
        exit 1
    fi
fi

if [[ "$RUNTIME_BRIDGE_BUNDLED" == true ]]; then
    cat > "$RUNTIME_BUNDLE/run-runtime-bridge.sh" <<'EOF'
#!/bin/sh
set -eu

# This launcher is generated into the app bundle. Instance apps must use the
# relocatable standalone interpreter; a host Python fallback would make an
# incomplete signed app look usable until the first gRPC import.
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PYTHON=""
USE_STANDALONE=0

if [ -x "$HERE/python/bin/python3.13" ]; then
    PYTHON="$HERE/python/bin/python3.13"
    USE_STANDALONE=1
elif [ -n "${ORBIT_RUNTIME_PYTHON:-}" ] && [ -x "${ORBIT_RUNTIME_PYTHON}" ]; then
    PYTHON="$ORBIT_RUNTIME_PYTHON"
elif [ -x "$HERE/.runtime-venv/bin/python" ] && [ "${ORBIT_RUNTIME_DIAGNOSTIC_INCOMPLETE:-0}" = "1" ]; then
    PYTHON="$HERE/.runtime-venv/bin/python"
fi

if [ -z "$PYTHON" ]; then
    echo "MeoMeoPlayer RuntimeBridge: no bundled Python interpreter is available" >&2
    exit 127
fi

if [ "$USE_STANDALONE" -eq 0 ]; then
    SITE_PACKAGES=""
    for candidate in "$HERE"/.runtime-venv/lib/python*/site-packages; do
        if [ -d "$candidate" ]; then
            SITE_PACKAGES="$candidate"
            break
        fi
    done
    if [ -n "$SITE_PACKAGES" ]; then
        if [ -n "${PYTHONPATH:-}" ]; then
            PYTHONPATH="$SITE_PACKAGES:$PYTHONPATH"
        else
            PYTHONPATH="$SITE_PACKAGES"
        fi
        export PYTHONPATH
    fi
fi

export PYTHONUNBUFFERED="${PYTHONUNBUFFERED:-1}"
exec "$PYTHON" -B "$HERE/runtime_bridge.py" "$@"
EOF
    chmod 0755 "$RUNTIME_BUNDLE/run-runtime-bridge.sh"
    RUNTIME_BRIDGE_LAUNCHER="Contents/Resources/RuntimeBridge/run-runtime-bridge.sh"
fi

if [[ "$RUNTIME_BRIDGE_BUNDLED" == true ]]; then
    RUNTIME_VALIDATION_RECEIPT="$APP/Contents/Resources/RuntimeBridgeValidation.json"
    if [[ "$RUNTIME_VALIDATOR_AVAILABLE" == true ]] && python3 "$RUNTIME_VALIDATOR" --app "$APP" --json-out "$RUNTIME_VALIDATION_RECEIPT" >/dev/null; then
        RUNTIME_VALIDATION_STATUS="passed"
        echo "[MeoMeoPlayer] packaged RuntimeBridge validation passed"
    elif [[ "$RUNTIME_VALIDATOR_AVAILABLE" != true && "$DIAGNOSTIC_INCOMPLETE_RUNTIME" == 1 ]]; then
        RUNTIME_VALIDATION_STATUS="diagnostic_incomplete"
        cat > "$RUNTIME_VALIDATION_RECEIPT" <<EOF
{
  "schema": "meomeoplayer.runtime-bridge-validation.v1",
  "status": "failed",
  "installable": false,
  "mode": "app",
  "errors": ["RuntimeBridge validator is missing: $RUNTIME_VALIDATOR"]
}
EOF
        echo "[MeoMeoPlayer] packaged RuntimeBridge validator is missing; diagnostic mode was explicitly requested" >&2
        cat "$RUNTIME_VALIDATION_RECEIPT" >&2
    elif (( DIAGNOSTIC_INCOMPLETE_RUNTIME )); then
        RUNTIME_VALIDATION_STATUS="diagnostic_incomplete"
        echo "[MeoMeoPlayer] packaged RuntimeBridge validation is incomplete; diagnostic mode was explicitly requested" >&2
        cat "$RUNTIME_VALIDATION_RECEIPT" >&2
    else
        echo "build-app.sh: packaged RuntimeBridge failed its self-contained runtime/dependency validation" >&2
        cat "$RUNTIME_VALIDATION_RECEIPT" >&2
        /bin/rm -rf "$APP"
        exit 1
    fi
fi

if [[ "$RUNTIME_VALIDATION_STATUS" == "passed" ]]; then
    RUNTIME_INSTALLABLE_JSON=true
fi

# Keep the install and verification CLI available to the released host app.
# It is a nested Mach-O helper, so it is signed before the enclosing app.
# The helper stays at a stable path for callers that need the durable
# system-install PACKAGE --input-topology-receipt FILE --data-directory
# ABSOLUTE contract. Ordinary invocations that do not provide a receipt keep
# the CLI's existing nil-receipt behavior.
RUNTIME_CLI_DESCRIPTION="$("$FILE_TOOL" "$RUNTIME_CLI_BUNDLE")"
if [[ "$RUNTIME_CLI_DESCRIPTION" != *Mach-O* ]]; then
    echo "build-app.sh: bundled runtime helper is not a Mach-O executable: $RUNTIME_CLI_DESCRIPTION" >&2
    exit 1
fi

echo "[MeoMeoPlayer] removing copied Finder metadata"
APP_METADATA_CLEANER="$ROOT/Scripts/clean-app-metadata.py"
if [[ ! -f "$APP_METADATA_CLEANER" ]]; then
    echo "build-app.sh: app metadata cleaner is missing: $APP_METADATA_CLEANER" >&2
    exit 1
fi
if [[ "$MANAGED_SYSTEM_INCLUDED" == true ]]; then
    python3 "$APP_METADATA_CLEANER" \
        --root "$APP" \
        --exclude "$MANAGED_SYSTEM_RESOURCE_DEST"
else
    python3 "$APP_METADATA_CLEANER" --root "$APP"
fi

# Sign the nested helper before calculating its release digest and before the
# enclosing app signature is created. The top-level signature below therefore
# does not need to re-sign this helper.
echo "[MeoMeoPlayer] signing bundled runtime helper"
"$CODESIGN" --force --sign - --timestamp=none --entitlements "$ROOT/Packaging/Orbit.entitlements" "$RUNTIME_CLI_BUNDLE"
"$CODESIGN" --verify --strict "$RUNTIME_CLI_BUNDLE"
RUNTIME_CLI_SHA256="$("$SHA256_TOOL" -a 256 "$RUNTIME_CLI_BUNDLE" | awk '{print $1}')"
if [[ ! "$RUNTIME_CLI_SHA256" =~ ^[[:xdigit:]]{64}$ ]]; then
    echo "build-app.sh: unable to calculate the runtime helper SHA-256" >&2
    exit 1
fi

GIT_REVISION="unknown"
if GIT_REVISION="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)"; then
    if [[ -n "$(git -C "$ROOT" status --porcelain --untracked-files=normal)" ]]; then
        GIT_REVISION="${GIT_REVISION}-dirty"
    fi
else
    GIT_REVISION="unknown"
fi
BUILD_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "$APP/Contents/Resources/MeoMeoPlayerBuildInfo.json" <<EOF
{
  "product": "MeoMeoPlayer",
  "configuration": "$CONFIGURATION",
  "bundle_identifier": "dev.meomeoplayer.emulator",
  "original_code_license": "MIT",
  "project_license_resource_path": "Contents/Resources/MeoMeoPlayer-LICENSE.txt",
  "git_revision": "$GIT_REVISION",
  "built_at_utc": "$BUILD_TIMESTAMP",
  "swiftpm_bin_path": "$BIN_DIR",
  "runtime_bridge_bundled": $RUNTIME_BRIDGE_BUNDLED,
  "runtime_venv_bundled": $RUNTIME_VENV_BUNDLED,
  "runtime_bridge_resource_path": "Contents/Resources/RuntimeBridge",
  "runtime_venv_source_path": "RuntimeBridge/.runtime-venv",
  "runtime_venv_bundle_path": "Contents/Resources/RuntimeBridge/.runtime-venv",
  "runtime_bridge_launcher": "$RUNTIME_BRIDGE_LAUNCHER",
  "android_app_resource_validation_status": "$APP_RESOURCE_VALIDATION_STATUS",
  "android_app_resource_validation_receipt": "$APP_RESOURCE_VALIDATION_RECEIPT",
  "display_watcher_bundled": $DISPLAY_WATCHER_BUNDLED,
  "display_watcher_resource_path": "$DISPLAY_WATCHER_RESOURCE_PATH",
  "display_watcher_build_receipt": "$DISPLAY_WATCHER_BUILD_RECEIPT_PATH",
  "display_watcher_jar_sha256": "$DISPLAY_WATCHER_JAR_SHA256",
  "runtime_python_bundled": $RUNTIME_PYTHON_BUNDLED,
  "runtime_python_bundle_path": "Contents/Resources/RuntimeBridge/python",
  "runtime_python_executable": "Contents/Resources/RuntimeBridge/python/bin/python3.13",
  "runtime_python_version": "3.13",
  "runtime_python_mode": "$RUNTIME_PYTHON_MODE",
  "runtime_python_self_contained": $RUNTIME_PYTHON_SELF_CONTAINED,
  "runtime_python_framework_bundled": $RUNTIME_PYTHON_FRAMEWORK_BUNDLED,
  "runtime_python_host_executable": "$RUNTIME_PYTHON_HOST_EXECUTABLE",
  "runtime_python_framework_host_path": "$RUNTIME_PYTHON_FRAMEWORK_HOST_PATH",
  "runtime_validation_schema": "meomeoplayer.runtime-bridge-validation.v1",
  "runtime_validation_status": "$RUNTIME_VALIDATION_STATUS",
  "runtime_installable": $RUNTIME_INSTALLABLE_JSON,
  "runtime_validation_receipt": "${RUNTIME_VALIDATION_RECEIPT:+Contents/Resources/RuntimeBridgeValidation.json}",
  "runtime_cli_bundled": true,
  "runtime_cli_resource_path": "Contents/Helpers/$RUNTIME_PRODUCT_NAME",
  "runtime_cli_sha256": "$RUNTIME_CLI_SHA256",
  "runtime_cli_size": $([ -f "$RUNTIME_CLI_BUNDLE" ] && "$STAT_TOOL" -f '%z' "$RUNTIME_CLI_BUNDLE"),
  "runtime_cli_minimum_os": "$RUNTIME_CLI_MIN_OS",
  "runtime_cli_signing_mode": "nested_ad_hoc",
  "android_images_included": $MANAGED_SYSTEM_INCLUDED,
  "android_system_package_path": "$MANAGED_SYSTEM_RESOURCE_PATH",
  "android_system_package_release_id": "$MANAGED_SYSTEM_RELEASE_ID",
  "android_system_package_manifest_sha256": "$MANAGED_SYSTEM_MANIFEST_SHA256",
  "android_system_package_logical_bytes": $MANAGED_SYSTEM_LOGICAL_BYTES,
  "android_system_package_file_count": $MANAGED_SYSTEM_FILE_COUNT,
  "android_system_package_embedding_validation": "Contents/Resources/MeoMeoAndroidEmbeddingValidation.json",
  "android_system_package_aosp_only": $MANAGED_SYSTEM_INCLUDED,
  "proprietary_mumu_assets_included": false,
  "signing_mode": "development_ad_hoc",
  "notarization_claim": false
}
EOF

echo "[MeoMeoPlayer] applying development ad-hoc signature"
"$CODESIGN" --force --sign - --entitlements "$ROOT/Packaging/Orbit.entitlements" "$APP"
"$CODESIGN" --verify --deep --strict "$APP"
if [[ "$MANAGED_SYSTEM_INCLUDED" == true ]]; then
    # Recheck after the enclosing app signature. A future signing-toolchain
    # change must never silently rewrite Mach-O bytes inside the managed guest.
    MANAGED_SYSTEM_FINAL_COMPARE_TMP="$(mktemp -t meomeo-managed-system-final-copy)"
    if ! python3 "$MANAGED_SYSTEM_VALIDATOR" \
        --compare "$MANAGED_SYSTEM_PACKAGE" "$APP/$MANAGED_SYSTEM_RESOURCE_PATH" \
        --json-out "$MANAGED_SYSTEM_FINAL_COMPARE_TMP" \
        >/dev/null; then
        echo "build-app.sh: top-level app signing changed the embedded managed Android package" >&2
        exit 1
    fi
    /bin/rm -f "$MANAGED_SYSTEM_FINAL_COMPARE_TMP"
    MANAGED_SYSTEM_FINAL_COMPARE_TMP=""
    echo "[MeoMeoPlayer] managed system package remained byte-identical after app signing"
fi
RUNTIME_CLI_FINAL_SHA256="$("$SHA256_TOOL" -a 256 "$RUNTIME_CLI_BUNDLE" | awk '{print $1}')"
if [[ "$RUNTIME_CLI_FINAL_SHA256" != "$RUNTIME_CLI_SHA256" ]]; then
    echo "build-app.sh: top-level signing changed the bundled runtime helper digest" >&2
    exit 1
fi

BUNDLE_ID="$("$PLUTIL" -extract CFBundleIdentifier raw -o - "$APP/Contents/Info.plist")"
if [[ "$BUNDLE_ID" != "dev.meomeoplayer.emulator" ]]; then
    echo "build-app.sh: unexpected bundle identifier: $BUNDLE_ID" >&2
    exit 1
fi

SIGNING_DETAILS="$("$CODESIGN" -dv --verbose=2 "$APP" 2>&1 || true)"
echo "$SIGNING_DETAILS" | sed -n 's/^Authority=//p;s/^TeamIdentifier=//p;s/^Identifier=//p' | sed 's/^/[MeoMeoPlayer] signing: /'

# Ad-hoc development signing is intentionally not treated as a distribution
# signature. spctl commonly rejects it; report the result without claiming
# notarization or App Store readiness.
if SPCTL_RESULT="$(/usr/sbin/spctl --assess --type execute --verbose=2 "$APP" 2>&1)"; then
    echo "[MeoMeoPlayer] spctl: accepted by this host (development result)"
else
    echo "[MeoMeoPlayer] spctl: not accepted (expected for ad-hoc development signing; no notarization claim)"
    echo "$SPCTL_RESULT" | sed 's/^/[MeoMeoPlayer] spctl detail: /' || true
fi

echo "[MeoMeoPlayer] build complete"
echo "[MeoMeoPlayer] configuration=$CONFIGURATION"
echo "[MeoMeoPlayer] app=$APP"
echo "[MeoMeoPlayer] bundle_id=$BUNDLE_ID"
echo "[MeoMeoPlayer] signing=development ad-hoc"
echo "[MeoMeoPlayer] runtime_cli_bundled=true"
echo "[MeoMeoPlayer] runtime_cli_resource_path=Contents/Helpers/$RUNTIME_PRODUCT_NAME"
echo "[MeoMeoPlayer] runtime_cli_sha256=$RUNTIME_CLI_SHA256"
echo "[MeoMeoPlayer] runtime_bridge_bundled=$RUNTIME_BRIDGE_BUNDLED"
echo "[MeoMeoPlayer] runtime_venv_bundled=$RUNTIME_VENV_BUNDLED"
echo "[MeoMeoPlayer] runtime_python_bundled=$RUNTIME_PYTHON_BUNDLED"
echo "[MeoMeoPlayer] runtime_python_executable=Contents/Resources/RuntimeBridge/python/bin/python3.13"
echo "[MeoMeoPlayer] runtime_python_mode=$RUNTIME_PYTHON_MODE"
echo "[MeoMeoPlayer] runtime_python_self_contained=$RUNTIME_PYTHON_SELF_CONTAINED"
echo "[MeoMeoPlayer] runtime_python_framework_bundled=$RUNTIME_PYTHON_FRAMEWORK_BUNDLED"
echo "[MeoMeoPlayer] display_watcher_bundled=$DISPLAY_WATCHER_BUNDLED"
echo "[MeoMeoPlayer] display_watcher_resource=$DISPLAY_WATCHER_RESOURCE_PATH"
echo "[MeoMeoPlayer] display_watcher_jar_sha256=$DISPLAY_WATCHER_JAR_SHA256"
echo "[MeoMeoPlayer] android_images_included=$MANAGED_SYSTEM_INCLUDED"
echo "[MeoMeoPlayer] android_system_package_path=$MANAGED_SYSTEM_RESOURCE_PATH"
echo "[MeoMeoPlayer] android_system_package_release_id=$MANAGED_SYSTEM_RELEASE_ID"
echo "[MeoMeoPlayer] android_system_package_manifest_sha256=$MANAGED_SYSTEM_MANIFEST_SHA256"
echo "[MeoMeoPlayer] android_system_package_logical_bytes=$MANAGED_SYSTEM_LOGICAL_BYTES"
echo "[MeoMeoPlayer] android_system_package_file_count=$MANAGED_SYSTEM_FILE_COUNT"
echo "[MeoMeoPlayer] proprietary_mumu_assets_included=false"
echo "[MeoMeoPlayer] notarization=not claimed"
