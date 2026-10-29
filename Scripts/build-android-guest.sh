#!/usr/bin/env bash

# Build the reproducible MeoMeoPlayer AOSP guest definition.
#
# This script runs on a Linux builder. macOS runs the native host and the
# packaged ARM64 guest; the complete Android source checkout/build stays on
# the explicitly selected x86_64 Linux build host.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

AOSP_MANIFEST_URL="https://android.googlesource.com/platform/manifest"
AOSP_TAG="android-16.0.0_r4"
# Immutable objects published by the official manifest/goldfish tag. Keeping
# the human-readable tag and the object IDs together makes a later build fail
# instead of silently following a different tag checkout.
AOSP_MANIFEST_COMMIT_SHA="15128c9e27cfa599c48d294babd39286ee8f1426"
AOSP_GOLDFISH_COMMIT_SHA="f3487b53aafe47000f08501243f5924526f1809a"
DEFAULT_AOSP_ROOT="${REPO_ROOT}/.aosp-android-16"

AOSP_ROOT="${ANDROID_GUEST_AOSP_ROOT:-${DEFAULT_AOSP_ROOT}}"
JOBS="${ANDROID_GUEST_JOBS:-4}"
SYNC_JOBS="${ANDROID_GUEST_SYNC_JOBS:-4}"
# These are the official AOSP build-host headroom defaults. Operators may set
# them explicitly for a measured build farm, but a normal invocation must not
# start on the development Mac's 18 GiB/180 GiB envelope.
MIN_FREE_GIB="${ANDROID_GUEST_MIN_FREE_GIB:-400}"
MIN_RAM_GIB="${ANDROID_GUEST_MIN_RAM_GIB:-48}"
# A VM's MemTotal is lower than its nominal allocation because the kernel and
# firmware reserve a small amount. Keep the bounded 48 GiB builder floor,
# while allowing the measured value to be at least 95% of that nominal floor.
# This is intentionally fixed and recorded in provenance; it is not a way to
# make the 18 GiB development Mac pass the preflight.
RAM_RESERVE_PERCENT=5
NO_SYNC=0
GMS_BUNDLE="${MEOMEOPLAYER_GMS_BUNDLE:-}"
GMS_MODE="required"
GMS_MODE_FLAG_SEEN=0
REQUIRE_GMS=1
# The native AOSP DeskClock/DocumentsUI overlay is gated by the public,
# repository-pinned preimage manifest.  Operators may still provide an
# explicit absolute manifest through the environment or CLI for an audited
# alternate checkout; the default remains an immutable file in this tree.
SYSTEM_APPS_PREIMAGE_MANIFEST="${MEOMEOPLAYER_SYSTEM_APPS_PREIMAGE_MANIFEST:-${REPO_ROOT}/GuestOS/apps/pinned-resource-preimages.json}"

die() {
    printf 'build-android-guest: error: %s\n' "$*" >&2
    exit 1
}

log() {
    printf 'build-android-guest: %s\n' "$*"
}

# BEGIN AOSP_NOUNSET_COMPAT
# AOSP's envsetup/build functions read a number of optional variables directly.
# Keep nounset enabled for this script, but scope the compatibility window to
# the exact AOSP call. Direct calls are intentional: source/lunch must mutate
# this shell so their exported build variables remain available afterwards.
aosp_with_nounset_disabled() {
    local had_errexit=0
    local had_nounset=0
    case "$-" in *e*) had_errexit=1 ;; esac
    case "$-" in *u*) had_nounset=1 ;; esac

    set +e
    set +u
    "$@"
    local result=$?

    if ((had_nounset)); then
        set -u
    else
        set +u
    fi
    if ((had_errexit)); then
        set -e
    else
        set +e
    fi
    return "$result"
}
# END AOSP_NOUNSET_COMPAT

# BEGIN SELINUX_NEVERALLOW_GATE
# Check the user-policy neverallow variant and the selected userdebug policy
# closure before the aggregate image build. These are the pinned Android 16
# modules from system/sepolicy; both must pass before droid/emu_img_zip.
run_sepolicy_neverallows() {
    log "checking SELinux neverallow policy: //system/sepolicy:sepolicy_neverallows for ${TARGET_PRODUCT}/${TARGET_DEVICE}"
    local result=0
    if aosp_with_nounset_disabled m -j"$JOBS" sepolicy_neverallows; then
        log "SELinux neverallow policy passed: //system/sepolicy:sepolicy_neverallows"
    else
        result=$?
        die "AOSP SELinux neverallow policy failed for ${TARGET_PRODUCT}/${TARGET_DEVICE}: //system/sepolicy:sepolicy_neverallows (exit ${result})"
    fi
    log "checking complete SELinux policy: //system/sepolicy:selinux_policy for ${TARGET_PRODUCT}/${TARGET_DEVICE}"
    if aosp_with_nounset_disabled m -j"$JOBS" selinux_policy; then
        log "complete SELinux policy passed: //system/sepolicy:selinux_policy"
    else
        result=$?
        die "AOSP complete SELinux policy failed for ${TARGET_PRODUCT}/${TARGET_DEVICE}: //system/sepolicy:selinux_policy (exit ${result})"
    fi
}
# END SELINUX_NEVERALLOW_GATE

# BEGIN OWNED_SOURCE_TIMESTAMPS
# The transport deliberately normalizes source mtimes to epoch for a stable
# archive. cp -a preserves those times. Ninja uses mtimes for dependencies,
# so refresh only this product-owned copied tree before using the shared AOSP
# output cache; changed bytes must not reuse an older generated policy/object.
refresh_staged_source_timestamps() {
    find "$1" -type f -exec touch {} +
}
# END OWNED_SOURCE_TIMESTAMPS

# BEGIN OWNED_SOURCE_STAGING
# Frozen source archives intentionally have read-only modes.  Keep that
# immutability at the source boundary, but make the product-owned destination
# writable before AOSP/Ninja add generated files below it.  This helper only
# accepts the generated device directory; it never chmods an input tree or the
# surrounding AOSP checkout.
make_staged_tree_writable() {
    local path="$1"
    [[ -d "$path" ]] || die "staged product directory is not a directory: ${path}"
    [[ ! -L "$path" ]] || die "refusing a symlink as the staged product directory: ${path}"
    chmod -R u+rwX "$path" || die "could not make staged product tree writable: ${path}"
}

stage_owned_sources() {
    local staged_device_dir="$1"
    local overlay_src="$2"
    local guest_home_src="$3"
    local guest_root_src="$4"
    local guest_ui_src=""
    local guest_browser_src=""
    local aosp_tag
    if [[ "$#" -eq 5 ]]; then
        # Keep the small source-staging helper compatible with its existing
        # shell fixture. The actual Android guest build always passes the
        # shared UI and browser sources as later inputs and therefore remains
        # fail-closed at the preflight and product-proof gates above.
        aosp_tag="$5"
    elif [[ "$#" -eq 6 ]]; then
        # Preserve the intermediate browser-aware fixture contract while the
        # shared foundation is introduced as the seventh argument.
        guest_browser_src="$5"
        aosp_tag="$6"
    elif [[ "$#" -eq 7 ]]; then
        guest_ui_src="$5"
        guest_browser_src="$6"
        aosp_tag="$7"
    else
        die "stage_owned_sources expects 5, 6, or 7 arguments; got $#"
    fi
    local stage_marker="${staged_device_dir}/.meomeoplayer-managed"

    # A symlink must never turn the managed-tree cleanup into a write or
    # deletion through an unrelated path.  Check it before -e so dangling
    # symlinks are rejected as well.
    [[ ! -L "$staged_device_dir" ]] || die "refusing a symlink as the staged product directory: ${staged_device_dir}"
    if [[ -e "$staged_device_dir" ]]; then
        [[ ! -L "$stage_marker" ]] || die "refusing a symlink as the stage marker: ${stage_marker}"
        [[ -f "$stage_marker" ]] || die "refusing to overwrite an unmarked existing path: ${staged_device_dir}"
        # The previous run may have been frozen read-only by the source
        # transport.  Restore owner write/search permission before rm -rf.
        make_staged_tree_writable "$staged_device_dir"
        rm -rf "$staged_device_dir"
    fi

    mkdir -p "$staged_device_dir"
    cp -a "${overlay_src}/." "$staged_device_dir/"
    # cp -a preserves the immutable source modes.  Normalize only the
    # generated destination before adding the separately owned Home/Root trees.
    make_staged_tree_writable "$staged_device_dir"
    cp -a "$guest_home_src" "$staged_device_dir/MeoMeoHome"
    if [[ -n "$guest_ui_src" ]]; then
        cp -a "$guest_ui_src" "$staged_device_dir/MeoMeoUI"
    fi
    if [[ -n "$guest_browser_src" ]]; then
        cp -a "$guest_browser_src" "$staged_device_dir/MeoMeoBrowser"
    fi
    mkdir -p "$staged_device_dir/MeoMeoRoot"
    cp -a "${guest_root_src}/." "$staged_device_dir/MeoMeoRoot"

    # Keep every generated product path writable for later AOSP staging and
    # generated policy/resource files.  The marker is written after this pass
    # and included in one final normalization before timestamp invalidation.
    make_staged_tree_writable "$staged_device_dir"
    printf 'managed-by=MeoMeoPlayer\nsource-tag=%s\n' "$aosp_tag" > "$stage_marker"
    make_staged_tree_writable "$staged_device_dir"
    refresh_staged_source_timestamps "$staged_device_dir"
}
# END OWNED_SOURCE_STAGING

# BEGIN PRODUCT_OUT_NORMALIZATION
# AOSP's PRODUCT_OUT is relative to the checkout on Android 16. Normalize both
# relative and absolute forms, resolve existing symlinks, and accept only the
# exact selected product output directory. The build must never write through a
# traversal or an output path that resolves outside this checkout.
normalize_product_out() {
    local raw="$1"
    local aosp_root="$2"
    local target_device="$3"
    local root_real candidate candidate_real candidate_is_relative=0

    if [[ -z "$raw" ]]; then
        printf 'build-android-guest: PRODUCT_OUT is empty\n' >&2
        return 1
    fi
    case "$raw" in
        *$'\n'*|*$'\r'*)
            printf 'build-android-guest: PRODUCT_OUT contains a line break\n' >&2
            return 1
            ;;
        ..|../*|*/../*|*/..)
            printf 'build-android-guest: PRODUCT_OUT contains traversal: %s\n' "$raw" >&2
            return 1
            ;;
        .|./*|*/./*|*/.)
            printf 'build-android-guest: PRODUCT_OUT contains a dot component: %s\n' "$raw" >&2
            return 1
            ;;
    esac

    root_real="$(realpath -e -- "$aosp_root")" || {
        printf 'build-android-guest: AOSP root cannot be canonicalized: %s\n' "$aosp_root" >&2
        return 1
    }
    if [[ "$raw" == /* ]]; then
        candidate="$raw"
    else
        candidate="${root_real}/${raw}"
        candidate_is_relative=1
    fi
    local expected_lexical="${root_real}/out/target/product/${target_device}"
    # Compare before resolving symlinks. If an ancestor such as out/ points
    # outside the checkout, resolving both strings would make the escape look
    # identical to the expected path.
    # Relative AOSP output is required to be the exact lexical path. Absolute
    # output may use a host alias (macOS commonly exposes /var through
    # /private/var), so its canonical path is compared below instead.
    if ((candidate_is_relative)) && [[ "$candidate" != "$expected_lexical" ]]; then
        printf 'build-android-guest: PRODUCT_OUT is not the exact selected output: %s (expected %s)\n' "$raw" "$expected_lexical" >&2
        return 1
    fi
    candidate_real="$(realpath -m -- "$candidate")" || {
        printf 'build-android-guest: PRODUCT_OUT cannot be canonicalized: %s\n' "$raw" >&2
        return 1
    }
    if [[ "$candidate_real" != "$expected_lexical" ]]; then
        printf 'build-android-guest: PRODUCT_OUT resolves through a symlink/traversal: %s -> %s (expected %s)\n' "$raw" "$candidate_real" "$expected_lexical" >&2
        return 1
    fi
    if [[ -L "$candidate" ]]; then
        printf 'build-android-guest: refusing a symlink as PRODUCT_OUT: %s\n' "$raw" >&2
        return 1
    fi
    printf '%s\n' "$expected_lexical"
}
# END PRODUCT_OUT_NORMALIZATION

usage() {
    cat <<'EOF'
Usage: Scripts/build-android-guest.sh [options]

Prepare/build the MeoMeoPlayer ARM64 userdebug AOSP guest on Linux.
The pinned AOSP prebuilts require an x86_64/amd64 Linux builder.

Options:
  --aosp-root PATH      AOSP checkout/output root (default: .aosp-android-16)
  --jobs N              bounded build parallelism (default: 4)
  --sync-jobs N         bounded repo source-sync parallelism (default: 4, capped at --jobs)
  --min-free-gib N      required free space on AOSP filesystem (default: 400)
  --min-ram-gib N       nominal physical RAM floor; 5% kernel reserve allowed (default: 48)
  --gms-bundle PATH     operator-provided signed Play Store/GMS/GSF bundle
  --system-app-preimage-manifest PATH
                        exact pinned DeskClock/DocumentsUI resource preimage manifest
  --require-gms         compatibility spelling; external bundle is required by default
  --aosp-only           build without Google inputs for a separately audited distribution
  --development-without-google
                        explicitly build a root-only engineering image
  --no-sync             require an existing checkout at the exact pinned tag
  -h, --help            show this help

The normal build requires an operator-provided Play Store/GMS/GSF bundle. Use
--development-without-google only for an explicit root-only engineering image;
that mode is recorded in provenance and is not a Store-capable user image. The
script intentionally exits before repo init or any source download on Darwin.
No Google APK or key material is redistributed by this repository.
EOF
}

is_uint() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

while (($# > 0)); do
    case "$1" in
        --aosp-root)
            (($# >= 2)) || die "--aosp-root needs a path"
            AOSP_ROOT="$2"
            shift 2
            ;;
        --jobs)
            (($# >= 2)) || die "--jobs needs a positive integer"
            JOBS="$2"
            shift 2
            ;;
        --sync-jobs)
            (($# >= 2)) || die "--sync-jobs needs a positive integer"
            SYNC_JOBS="$2"
            shift 2
            ;;
        --min-free-gib)
            (($# >= 2)) || die "--min-free-gib needs a non-negative integer"
            MIN_FREE_GIB="$2"
            shift 2
            ;;
        --min-ram-gib)
            (($# >= 2)) || die "--min-ram-gib needs a non-negative integer"
            MIN_RAM_GIB="$2"
            shift 2
            ;;
        --gms-bundle)
            (($# >= 2)) || die "--gms-bundle needs a path"
            GMS_BUNDLE="$2"
            shift 2
            ;;
        --system-app-preimage-manifest)
            (($# >= 2)) || die "--system-app-preimage-manifest needs a path"
            SYSTEM_APPS_PREIMAGE_MANIFEST="$2"
            shift 2
            ;;
        --require-gms)
            ((GMS_MODE_FLAG_SEEN == 0)) || die "Google build modes are mutually exclusive"
            GMS_MODE="required"
            GMS_MODE_FLAG_SEEN=1
            shift
            ;;
        --development-without-google)
            ((GMS_MODE_FLAG_SEEN == 0)) || die "Google build modes are mutually exclusive"
            GMS_MODE="development"
            GMS_MODE_FLAG_SEEN=1
            shift
            ;;
        --aosp-only)
            ((GMS_MODE_FLAG_SEEN == 0)) || die "Google build modes are mutually exclusive"
            GMS_MODE="aosp-only"
            GMS_MODE_FLAG_SEEN=1
            shift
            ;;
        --no-sync)
            NO_SYNC=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1 (use --help)"
            ;;
    esac
done

is_uint "$JOBS" || die "--jobs must be a non-negative integer"
is_uint "$SYNC_JOBS" || die "--sync-jobs must be a positive integer"
is_uint "$MIN_FREE_GIB" || die "--min-free-gib must be a non-negative integer"
is_uint "$MIN_RAM_GIB" || die "--min-ram-gib must be a non-negative integer"
((JOBS > 0)) || die "--jobs must be greater than zero"
((SYNC_JOBS > 0)) || die "--sync-jobs must be greater than zero"
if [[ "$GMS_MODE" == "development" || "$GMS_MODE" == "aosp-only" ]]; then
    REQUIRE_GMS=0
fi

if [[ -n "$GMS_BUNDLE" ]]; then
    [[ "$GMS_MODE" == "required" ]] || die "a Google-free build mode cannot be combined with --gms-bundle"
    [[ "$GMS_BUNDLE" = /* ]] || die "--gms-bundle must be an absolute path"
    [[ -d "$GMS_BUNDLE" ]] || die "operator-provided GMS bundle directory does not exist: $GMS_BUNDLE"
    [[ ! -L "$GMS_BUNDLE" ]] || die "refusing a symlink as the GMS bundle root: $GMS_BUNDLE"
elif [[ "$REQUIRE_GMS" == 1 ]]; then
    die "this build requires an operator-provided GMS bundle; set MEOMEOPLAYER_GMS_BUNDLE or pass --gms-bundle"
fi

# This guard intentionally happens before creating an AOSP checkout, invoking
# repo, or performing any network operation. It keeps the 18 GB macOS host from
# silently starting a multi-hundred-gigabyte source checkout.
HOST_OS="$(uname -s)"
if [[ "$HOST_OS" != "Linux" ]]; then
    die "Linux is required for the AOSP guest build; detected ${HOST_OS}. No source download was started. Run this script on a Linux builder with the documented RAM/disk headroom."
fi
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    x86_64|amd64) ;;
    *)
        die "the pinned AOSP Linux prebuilts require x86_64/amd64; detected ${HOST_ARCH}. No source download was started. Use an x86_64 Linux builder."
        ;;
esac

command -v repo >/dev/null 2>&1 || die "repo is required on Linux; install the official Android repo launcher before running this script"
command -v git >/dev/null 2>&1 || die "git is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required by AOSP"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required for artifact provenance"
command -v df >/dev/null 2>&1 || die "df is required for disk preflight"
command -v awk >/dev/null 2>&1 || die "awk is required for resource preflight"
command -v find >/dev/null 2>&1 || die "find is required for provenance hashing"
command -v realpath >/dev/null 2>&1 || die "realpath is required to validate AOSP output paths"
command -v patch >/dev/null 2>&1 || die "patch is required to apply the pinned gfxstream ColorBuffer compatibility patch"

if [[ ! -d "$AOSP_ROOT" ]]; then
    AOSP_PARENT="$(dirname -- "$AOSP_ROOT")"
    [[ -d "$AOSP_PARENT" ]] || die "AOSP parent directory does not exist: $AOSP_PARENT"
    DISK_PATH="$AOSP_PARENT"
else
    DISK_PATH="$AOSP_ROOT"
fi

FREE_KIB="$(df -Pk "$DISK_PATH" | awk 'NR == 2 { print $4 }')"
is_uint "$FREE_KIB" || die "could not read free space from df for $DISK_PATH"
FREE_GIB=$((FREE_KIB / 1024 / 1024))
((FREE_GIB >= MIN_FREE_GIB)) || die "only ${FREE_GIB} GiB is free at ${DISK_PATH}; need at least ${MIN_FREE_GIB} GiB before AOSP sync/build"

MEM_KIB="$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo)"
is_uint "$MEM_KIB" || die "could not read MemTotal from /proc/meminfo"
RAM_GIB=$((MEM_KIB / 1024 / 1024))
RAM_MIN_MEASURED_KIB=$((MIN_RAM_GIB * 1024 * 1024 * (100 - RAM_RESERVE_PERCENT) / 100))
((MEM_KIB >= RAM_MIN_MEASURED_KIB)) || die "only ${MEM_KIB} KiB RAM is measured (${RAM_GIB} GiB whole); need at least ${RAM_MIN_MEASURED_KIB} KiB for the nominal ${MIN_RAM_GIB} GiB floor with a ${RAM_RESERVE_PERCENT}% kernel reserve before AOSP sync/build"
log "RAM preflight: measured=${MEM_KIB} KiB (${RAM_GIB} GiB whole), nominal_floor=${MIN_RAM_GIB} GiB, accepted_measured_floor=${RAM_MIN_MEASURED_KIB} KiB (${RAM_RESERVE_PERCENT}% kernel reserve)"

CPU_COUNT="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
is_uint "$CPU_COUNT" || die "could not determine online CPU count"
((CPU_COUNT > 0)) || die "online CPU count is zero"
if ((JOBS > CPU_COUNT)); then
    log "capping jobs from ${JOBS} to ${CPU_COUNT} online CPUs"
    JOBS="$CPU_COUNT"
fi
if ((SYNC_JOBS > JOBS)); then
    log "capping sync jobs from ${SYNC_JOBS} to build jobs ${JOBS}"
    SYNC_JOBS="$JOBS"
fi

OVERLAY_SRC="${REPO_ROOT}/GuestOS/device/meomeo/meomeo_arm64"
GUEST_HOME_SRC="${REPO_ROOT}/GuestTools/MeoMeoHome"
GUEST_ROOT_SRC="${REPO_ROOT}/GuestTools/MeoMeoRoot"
GUEST_UI_SRC="${REPO_ROOT}/GuestTools/MeoMeoUI"
GUEST_BROWSER_SRC="${REPO_ROOT}/GuestTools/MeoMeoBrowser"
SYSTEM_APPS_MODERNIZATION_SCRIPT="${REPO_ROOT}/GuestOS/apps/apply-system-apps-modernization.py"
SYSTEM_APPS_MODERNIZATION_PROVENANCE="${REPO_ROOT}/GuestOS/apps/system-apps-modernization.provenance.json"
SYSTEM_APPS_MODERNIZATION_OVERLAY="${OVERLAY_SRC}/overlay/packages/apps"
SYSTEM_APPS_MODERNIZATION_REPORT_NAME="meomeoplayer-system-apps-modernization.json"
SYSTEM_APPS_MODERNIZATION_SCRIPT_EXPECTED_SHA256="ee9540055df126e133271e49d709f245f24aba662c30fbcad54a57b46785c3b5"
SYSTEM_APPS_MODERNIZATION_PROVENANCE_EXPECTED_SHA256="fe12cdd521c4163265b71a86d93c66d2f7653861a04f705471c0bc95fe42c925"
SYSTEM_APPS_UI_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/apps/apply-system-apps-ui-patches.py"
SYSTEM_APPS_UI_PATCH_PROVENANCE="${REPO_ROOT}/GuestOS/apps/system-apps-ui-patches.provenance.json"
SYSTEM_APPS_UI_PATCH_DESKCLOCK="${REPO_ROOT}/GuestOS/apps/patches/deskclock-meomeoui.patch"
SYSTEM_APPS_UI_PATCH_DOCUMENTSUI="${REPO_ROOT}/GuestOS/apps/patches/documentsui-meomeoui.patch"
SYSTEM_APPS_UI_PATCH_REPORT_NAME="meomeoplayer-system-apps-ui-patches.json"
SYSTEM_APPS_UI_PATCH_SCRIPT_EXPECTED_SHA256="c192ae56a31aa98cae91af22ce480d609caf89153f58f28dd0e7d8009b0ce9a9"
SYSTEM_APPS_UI_PATCH_PROVENANCE_EXPECTED_SHA256="199eafc711438ec555f3d81a05f00ca5497e45e77fa65b5c255369b73a71a4e2"
SYSTEM_APPS_UI_PATCH_DESKCLOCK_EXPECTED_SHA256="1f606ea814c7f9580134ffd7dab559d790584117abfe82039d7cd58b2dfa93ff"
SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_EXPECTED_SHA256="33cda744f79b1ac939c6ec5747bdb768ef0ab730b37340ffb68240177a2777c7"
GUEST_HOME_EXPECTED_VERSION_CODE="2026102508"
GUEST_HOME_EXPECTED_VERSION_NAME="0.9.27"
GUEST_HOME_EXPECTED_INSTALL_RELATIVE="product/priv-app/MeoMeoHome/MeoMeoHome.apk"
GUEST_BROWSER_EXPECTED_VERSION_CODE="2026102501"
GUEST_BROWSER_EXPECTED_VERSION_NAME="1.0.0"
GUEST_BROWSER_EXPECTED_INSTALL_RELATIVE="product/app/MeoMeoBrowser/MeoMeoBrowser.apk"
SAFETY_CENTER_PATCH_SCRIPT="${REPO_ROOT}/Scripts/patch-guest-safety-center.py"
VOLUME_PANEL_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/patch-volume-panel.py"
PERMISSION_DIALOG_PATCH_SCRIPT="${REPO_ROOT}/Scripts/patch-guest-permission-dialog.py"
PERMISSION_DIALOG_PATCH_SCRIPT_EXPECTED_SHA256="02a9077f85bdeb3cd08d84d3dbed8f2cd9a5f9653b2541112b5a798488bcabdd"
PERMISSION_DIALOG_STYLES_RELATIVE="packages/modules/Permission/PermissionController/res/values-v36/styles.xml"
PERMISSION_DIALOG_STYLES_EXPECTED_SHA256="89ca0d8a7d20d795a8b7cab515f46542a89e87f6c2c8b409aa0b0eb05a01050c"
PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME="meomeoplayer-permission-dialog-patch.json"
ROOT_MANAGER_SRC="${OVERLAY_SRC}/MeoMeoRoot/RootManager"
QUICKSTEP_NAVIGATION_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/navigation/apply-quickstep-hidden-navigation.py"
QUICKSTEP_NAVIGATION_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-hidden-navigation.patch"
QUICKSTEP_NAVIGATION_PATCH_EXPECTED_SHA256="bc1d3e7cef950566150cc84de250329450afb67816ff052a5c4231513c6129e5"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/navigation/apply-quickstep-modern-recents.py"
QUICKSTEP_MODERN_RECENTS_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-modern-recents.patch"
QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_NAME="meomeoplayer-quickstep-modern-recents-patch.json"
QUICKSTEP_MODERN_RECENTS_PATCH_EXPECTED_SHA256="973d3421ab110de00fc8247a4ac08714a2424c9dd9c1c73956d9b872cd8ec89a"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_EXPECTED_SHA256="1262f5cb26e59e2ac9810d33d46aad0355a94cebc8dc0dc13993bb621cfe8e29"
SYSTEMUI_COMPACT_QS_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-compact-qs-patch.py"
SYSTEMUI_COMPACT_QS_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
SYSTEMUI_COMPACT_QS_PATCH_EXPECTED_SHA256="a5938a64057fec6eeb6ae0a83e17b368968888471c7201799dadfa11db34cfd5"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-statusbar-battery-patch.py"
SYSTEMUI_STATUSBAR_BATTERY_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp.patch"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPECTED_SHA256="e87fb891d03680b33260ec62780da986beeb5ce7ba65910d47842765ff3676f5"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_EXPECTED_SHA256="304c9164f3a1831b0593c4dab6d3982c8c1444396a2d2984fed36e2354a28d0b"
SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp-legacy.patch"
SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_EXPECTED_SHA256="81326cb66418b71d0c20815577c2562c86a1bcca2b72b9e4b279c91a94c8f6e5"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-compact-notification-width-patch.py"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-width.patch"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPECTED_SHA256="a5614f323fc4d8a413a615c2e8a9ca0d693e2d809ce10992a559f9be2246723a"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_EXPECTED_SHA256="3bf7acd6732469b1f5c7faad986acdfab3316a0710c8b1d738a21bbbeb577350"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-compact-notification-scroll-patch.py"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-scroll.patch"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPECTED_SHA256="f3a095eb94bbc4e38443b12fe928af8bf0bd7e04ff9f08c67c8f42fabfbdaab8"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_EXPECTED_SHA256="9c9f9ddde1679373582fc1d6f828836f13b4bb5041a41e05648cff003b1ecfc8"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-continuous-corners-patch.py"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch"
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE="${REPO_ROOT}/GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_NAME="meomeoplayer-systemui-continuous-corners-patch.json"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPECTED_SHA256="58fc63582823638270916f88d717b7afb725ab6cc6e93f3d931e40ee81d8ecdb"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_EXPECTED_SHA256="2754a4c6f54466e102f9ed7ca555efc622076136883fa1a6efd3f7df37512517"
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_EXPECTED_SHA256="bb77fe7d56b7758975ea6ec00434d03c2e9c71a8be7eedaa492b45842dfecb63"
GFXSTREAM_BIND_SYNC_PATCH="${REPO_ROOT}/GuestOS/patches/new0009-colorbuffer-bind-sync-compatibility.patch"
GFXSTREAM_BIND_SYNC_PATCH_EXPECTED_SHA256="95ae15265f53e0e2ec3cde7f5bc1fba42b01fbde0ec9082a05d620d0262c8150"
GFXSTREAM_BIND_SYNC_EXPECTED_SOURCE_REVISION="7e9d595b097b23f5fa5c114088245c819e29a9af"
GFXSTREAM_BIND_SYNC_BEFORE_HASH_EGL="dad924eb836df784bd01603f1ccb141c18443761f83a1c21598072477240527a"
GFXSTREAM_BIND_SYNC_AFTER_HASH_EGL="d5a355bfc7b9b1badfe8252bd56b91e023c93693664a77edc23a3746db0d85b6"
GFXSTREAM_BIND_SYNC_BEFORE_HASH_GLES1="3ddde4846c075d05252a543dfd447adea40e7dedc31e6627881408e5eec268b6"
GFXSTREAM_BIND_SYNC_AFTER_HASH_GLES1="100ec9f9174f0ec7a81862dbf1e4f38925cfa1a1e2c320643e1b085a35763afa"
GFXSTREAM_BIND_SYNC_BEFORE_HASH_GLES2="861e9b962019c1b4e935e5ada0307803c4b89fbc1948c0e248e12f47542af9ab"
GFXSTREAM_BIND_SYNC_AFTER_HASH_GLES2="15152d032e682feddbbac103cc824fe8e619af3fc6eedd3b33a016edc6033d21"
GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/patches/apply-gfxstream-process-metadata-patch.py"
GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_EXPECTED_SHA256="dbbfca4cee8015715cbce946051fc4e7c02444a725592d86bc0af827dc2586a6"
GFXSTREAM_PROCESS_METADATA_PATCH="${REPO_ROOT}/GuestOS/patches/new0010-gfxstream-process-metadata.patch"
GFXSTREAM_PROCESS_METADATA_PATCH_EXPECTED_SHA256="6221778acbcc3301e1a0b27e4f51ab7504af2dcb8243d2a6d9ce72674bd2b87d"
GFXSTREAM_PROCESS_METADATA_EXPECTED_SOURCE_REVISION="7e9d595b097b23f5fa5c114088245c819e29a9af"
GFXSTREAM_PROCESS_METADATA_BEFORE_HASH="63f95b3cc56085a35dc1736639dc7aacd7dda2c76d29d727e84a90e941eb08b3"
GFXSTREAM_PROCESS_METADATA_AFTER_HASH="6c849f26d9f20fc1e96af44a0b289a0b6d3450b77012c3d3681685e01acbdb07"
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT="$REPO_ROOT/GuestOS/patches/apply-renderengine-context-priority-cache-patch.py"
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_EXPECTED_SHA256="d42f3713d6a6b415e1674191a09f797250d686414a5e08c83115e9d4658fa833"
RENDERENGINE_CONTEXT_PRIORITY_PATCH="$REPO_ROOT/GuestOS/patches/new0011-renderengine-context-priority-cache.patch"
RENDERENGINE_CONTEXT_PRIORITY_PATCH_EXPECTED_SHA256="a4838ea0deae0dc4ec2a6292aa8c6e45491d35b32606edf811447038f0bca333"
RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE="$REPO_ROOT/GuestOS/patches/new0011-renderengine-context-priority-cache.provenance.json"
RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_EXPECTED_SHA256="fbba8da5c69f750051560aeb0b2159fe2f54ed07af913e49f713ab63d074f627"
RENDERENGINE_CONTEXT_PRIORITY_EXPECTED_SOURCE_REVISION="fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103"
RENDERENGINE_CONTEXT_PRIORITY_BEFORE_HASH_HEADER="b4c335b8f17092a4f0b0265908bb9fe5677556b7853e062e5ff912b867c63d65"
RENDERENGINE_CONTEXT_PRIORITY_AFTER_HASH_HEADER="4ffe7593bbd411ebaaad5583fdab85a519c94e5f3e72f93ad7b59a713a4673e2"
RENDERENGINE_CONTEXT_PRIORITY_BEFORE_HASH_CPP="f606f08d3236284161e9985a19e7b2dbc3f7b0b01e2ea48beb9658dad90666c3"
RENDERENGINE_CONTEXT_PRIORITY_AFTER_HASH_CPP="bb43c08e415662cfbef899c5f0e71fbf4826dca021527d604b91b8e9296e2f56"
RENDERENGINE_CONTEXT_PRIORITY_BEFORE_HASH_TEST="ee158e40ba813e7564b1182bcac7efed5675424f2f135ff265f5fbadf2ec9302"
RENDERENGINE_CONTEXT_PRIORITY_AFTER_HASH_TEST="7ce28d720e5dd165db01eca082dd6fef738469143dc53fe33300442b4bb027ae"
[[ -f "${OVERLAY_SRC}/AndroidProducts.mk" ]] || die "missing guest overlay: ${OVERLAY_SRC}/AndroidProducts.mk"
[[ -f "${OVERLAY_SRC}/meomeo_arm64.mk" ]] || die "missing guest product: ${OVERLAY_SRC}/meomeo_arm64.mk"
[[ -f "${OVERLAY_SRC}/Android.bp" ]] || die "missing guest Soong definition: ${OVERLAY_SRC}/Android.bp"
[[ -f "${GUEST_HOME_SRC}/AndroidManifest.xml" ]] || die "missing separately owned guest app: ${GUEST_HOME_SRC}/AndroidManifest.xml"
[[ -d "${GUEST_HOME_SRC}/src" ]] || die "missing separately owned guest app source: ${GUEST_HOME_SRC}/src"
[[ -d "${GUEST_UI_SRC}/src/dev/meomeoplayer/ui" ]] || die "missing shared MeoMeoUI foundation: ${GUEST_UI_SRC}/src/dev/meomeoplayer/ui"
[[ -f "${GUEST_BROWSER_SRC}/AndroidManifest.xml" ]] || die "missing separately owned guest browser: ${GUEST_BROWSER_SRC}/AndroidManifest.xml"
[[ -d "${GUEST_BROWSER_SRC}/src" ]] || die "missing separately owned guest browser source: ${GUEST_BROWSER_SRC}/src"
[[ -d "${GUEST_BROWSER_SRC}/res" ]] || die "missing separately owned guest browser resources: ${GUEST_BROWSER_SRC}/res"
[[ -f "${GUEST_ROOT_SRC}/protocol/meomeo_root_protocol.h" ]] || die "missing root protocol: ${GUEST_ROOT_SRC}/protocol/meomeo_root_protocol.h"
[[ -f "${ROOT_MANAGER_SRC}/AndroidManifest.xml" ]] || die "missing root manager manifest: ${ROOT_MANAGER_SRC}/AndroidManifest.xml"
[[ -f "$SYSTEM_APPS_MODERNIZATION_SCRIPT" && ! -L "$SYSTEM_APPS_MODERNIZATION_SCRIPT" ]] || die "missing stock app modernization helper: ${SYSTEM_APPS_MODERNIZATION_SCRIPT}"
[[ -f "$SYSTEM_APPS_MODERNIZATION_PROVENANCE" && ! -L "$SYSTEM_APPS_MODERNIZATION_PROVENANCE" ]] || die "missing stock app modernization provenance: ${SYSTEM_APPS_MODERNIZATION_PROVENANCE}"
[[ -d "$SYSTEM_APPS_MODERNIZATION_OVERLAY" && ! -L "$SYSTEM_APPS_MODERNIZATION_OVERLAY" ]] || die "missing stock app modernization overlay: ${SYSTEM_APPS_MODERNIZATION_OVERLAY}"
[[ -f "$SYSTEM_APPS_UI_PATCH_SCRIPT" && ! -L "$SYSTEM_APPS_UI_PATCH_SCRIPT" ]] || die "missing stock app UI patch helper: ${SYSTEM_APPS_UI_PATCH_SCRIPT}"
[[ -f "$SYSTEM_APPS_UI_PATCH_PROVENANCE" && ! -L "$SYSTEM_APPS_UI_PATCH_PROVENANCE" ]] || die "missing stock app UI patch provenance: ${SYSTEM_APPS_UI_PATCH_PROVENANCE}"
[[ -f "$SYSTEM_APPS_UI_PATCH_DESKCLOCK" && ! -L "$SYSTEM_APPS_UI_PATCH_DESKCLOCK" ]] || die "missing DeskClock UI source patch: ${SYSTEM_APPS_UI_PATCH_DESKCLOCK}"
[[ -f "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI" && ! -L "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI" ]] || die "missing DocumentsUI UI source patch: ${SYSTEM_APPS_UI_PATCH_DOCUMENTSUI}"
[[ -n "$SYSTEM_APPS_PREIMAGE_MANIFEST" ]] || die "stock app modernization requires the repository-pinned preimage manifest or --system-app-preimage-manifest (or MEOMEOPLAYER_SYSTEM_APPS_PREIMAGE_MANIFEST)"
[[ "$SYSTEM_APPS_PREIMAGE_MANIFEST" = /* ]] || die "--system-app-preimage-manifest must be an absolute path"
[[ -f "$SYSTEM_APPS_PREIMAGE_MANIFEST" && ! -L "$SYSTEM_APPS_PREIMAGE_MANIFEST" ]] || die "stock app preimage manifest is missing or symlinked: ${SYSTEM_APPS_PREIMAGE_MANIFEST}"
SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256="$(sha256sum "$SYSTEM_APPS_MODERNIZATION_SCRIPT" | awk '{print $1}')"
SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256="$(sha256sum "$SYSTEM_APPS_MODERNIZATION_PROVENANCE" | awk '{print $1}')"
SYSTEM_APPS_PREIMAGE_MANIFEST_SHA256="$(sha256sum "$SYSTEM_APPS_PREIMAGE_MANIFEST" | awk '{print $1}')"
SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEM_APPS_UI_PATCH_SCRIPT" | awk '{print $1}')"
SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256="$(sha256sum "$SYSTEM_APPS_UI_PATCH_PROVENANCE" | awk '{print $1}')"
SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256="$(sha256sum "$SYSTEM_APPS_UI_PATCH_DESKCLOCK" | awk '{print $1}')"
SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256="$(sha256sum "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI" | awk '{print $1}')"
[[ "$SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash stock app modernization helper"
[[ "$SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash stock app modernization provenance"
[[ "$SYSTEM_APPS_PREIMAGE_MANIFEST_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash stock app preimage manifest"
[[ "$SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256" == "$SYSTEM_APPS_MODERNIZATION_SCRIPT_EXPECTED_SHA256" ]] || die "stock app modernization helper hash changed: ${SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256}"
[[ "$SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256" == "$SYSTEM_APPS_MODERNIZATION_PROVENANCE_EXPECTED_SHA256" ]] || die "stock app modernization provenance hash changed: ${SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256}"
[[ "$SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash stock app UI patch helper"
[[ "$SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash stock app UI patch provenance"
[[ "$SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash DeskClock UI source patch"
[[ "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash DocumentsUI UI source patch"
[[ "$SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256" == "$SYSTEM_APPS_UI_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "stock app UI patch helper hash changed: ${SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256}"
[[ "$SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256" == "$SYSTEM_APPS_UI_PATCH_PROVENANCE_EXPECTED_SHA256" ]] || die "stock app UI patch provenance hash changed: ${SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256}"
[[ "$SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256" == "$SYSTEM_APPS_UI_PATCH_DESKCLOCK_EXPECTED_SHA256" ]] || die "DeskClock UI source patch hash changed: ${SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256}"
[[ "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256" == "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_EXPECTED_SHA256" ]] || die "DocumentsUI UI source patch hash changed: ${SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256}"
[[ -f "$SAFETY_CENTER_PATCH_SCRIPT" && ! -L "$SAFETY_CENTER_PATCH_SCRIPT" ]] || die "missing guest Safety Center patch helper: ${SAFETY_CENTER_PATCH_SCRIPT}"
[[ -f "$VOLUME_PANEL_PATCH_SCRIPT" && ! -L "$VOLUME_PANEL_PATCH_SCRIPT" ]] || die "missing guest Volume Panel patch helper: ${VOLUME_PANEL_PATCH_SCRIPT}"
[[ -f "$PERMISSION_DIALOG_PATCH_SCRIPT" && ! -L "$PERMISSION_DIALOG_PATCH_SCRIPT" ]] || die "missing guest Permission dialog patch helper: ${PERMISSION_DIALOG_PATCH_SCRIPT}"
PERMISSION_DIALOG_PATCH_SCRIPT_SHA256="$(sha256sum "$PERMISSION_DIALOG_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$PERMISSION_DIALOG_PATCH_SCRIPT_SHA256" == "$PERMISSION_DIALOG_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "guest Permission dialog patch helper hash changed: ${PERMISSION_DIALOG_PATCH_SCRIPT_SHA256}"
[[ -f "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT" && ! -L "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT" ]] || die "missing Quickstep navigation patch helper: ${QUICKSTEP_NAVIGATION_PATCH_SCRIPT}"
[[ -f "$QUICKSTEP_NAVIGATION_PATCH" && ! -L "$QUICKSTEP_NAVIGATION_PATCH" ]] || die "missing Quickstep navigation source patch: ${QUICKSTEP_NAVIGATION_PATCH}"
QUICKSTEP_NAVIGATION_PATCH_SHA256="$(sha256sum "$QUICKSTEP_NAVIGATION_PATCH" | awk '{print $1}')"
[[ "$QUICKSTEP_NAVIGATION_PATCH_SHA256" == "$QUICKSTEP_NAVIGATION_PATCH_EXPECTED_SHA256" ]] || die "Quickstep navigation patch hash changed: ${QUICKSTEP_NAVIGATION_PATCH_SHA256}"
QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256="$(sha256sum "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep navigation patch helper"
[[ -f "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT" && ! -L "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT" ]] || die "missing Quickstep modern Recents patch helper: ${QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT}"
[[ -f "$QUICKSTEP_MODERN_RECENTS_PATCH" && ! -L "$QUICKSTEP_MODERN_RECENTS_PATCH" ]] || die "missing Quickstep modern Recents source patch: ${QUICKSTEP_MODERN_RECENTS_PATCH}"
QUICKSTEP_MODERN_RECENTS_PATCH_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_PATCH" | awk '{print $1}')"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_SHA256" == "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPECTED_SHA256" ]] || die "Quickstep modern Recents patch hash changed: ${QUICKSTEP_MODERN_RECENTS_PATCH_SHA256}"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256" == "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "Quickstep modern Recents patch helper hash changed: ${QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256}"
[[ -f "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT" && ! -L "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT" ]] || die "missing SystemUI compact QS patch helper: ${SYSTEMUI_COMPACT_QS_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_COMPACT_QS_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_PATCH" ]] || die "missing SystemUI compact QS source patch: ${SYSTEMUI_COMPACT_QS_PATCH}"
SYSTEMUI_COMPACT_QS_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact QS patch hash changed: ${SYSTEMUI_COMPACT_QS_PATCH_SHA256}"
SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI compact QS patch helper"
[[ -f "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT" && ! -L "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT" ]] || die "missing SystemUI status-bar battery patch helper: ${SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_STATUSBAR_BATTERY_PATCH" && ! -L "$SYSTEMUI_STATUSBAR_BATTERY_PATCH" ]] || die "missing SystemUI status-bar battery source patch: ${SYSTEMUI_STATUSBAR_BATTERY_PATCH}"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256="$(sha256sum "$SYSTEMUI_STATUSBAR_BATTERY_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256" == "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPECTED_SHA256" ]] || die "SystemUI status-bar battery patch hash changed: ${SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256}"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI status-bar battery patch helper hash changed: ${SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256}"
[[ -f "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH" && ! -L "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH" ]] || die "missing known legacy SystemUI status-bar battery source patch: ${SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH}"
SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_SHA256="$(sha256sum "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_SHA256" == "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_EXPECTED_SHA256" ]] || die "known legacy SystemUI status-bar battery patch hash changed: ${SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_SHA256}"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT" ]] || die "missing SystemUI compact notification-width patch helper: ${SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH" ]] || die "missing SystemUI compact notification-width source patch: ${SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH}"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256" == "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact notification-width patch hash changed: ${SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256}"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI compact notification-width patch helper hash changed: ${SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256}"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT" ]] || die "missing SystemUI compact notification-scroll patch helper: ${SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH" ]] || die "missing SystemUI compact notification-scroll source patch: ${SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH}"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256" == "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact notification-scroll patch hash changed: ${SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256}"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI compact notification-scroll patch helper hash changed: ${SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256}"
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT" ]] || die "missing SystemUI continuous-corners patch helper: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH" ]] || die "missing SystemUI continuous-corners source patch: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH}"
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE" ]] || die "missing SystemUI continuous-corners provenance: ${SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE}"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH" | awk '{print $1}')"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT" | awk '{print $1}')"
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE" | awk '{print $1}')"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPECTED_SHA256" ]] || die "SystemUI continuous-corners patch hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256}"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI continuous-corners patch helper hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256}"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_EXPECTED_SHA256" ]] || die "SystemUI continuous-corners provenance hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256}"
[[ -f "$GFXSTREAM_BIND_SYNC_PATCH" && ! -L "$GFXSTREAM_BIND_SYNC_PATCH" ]] || die "missing gfxstream ColorBuffer bind-sync patch: ${GFXSTREAM_BIND_SYNC_PATCH}"
GFXSTREAM_BIND_SYNC_PATCH_SHA256="$(sha256sum "$GFXSTREAM_BIND_SYNC_PATCH" | awk '{print $1}')"
[[ "$GFXSTREAM_BIND_SYNC_PATCH_SHA256" == "$GFXSTREAM_BIND_SYNC_PATCH_EXPECTED_SHA256" ]] || die "gfxstream ColorBuffer bind-sync patch hash changed: ${GFXSTREAM_BIND_SYNC_PATCH_SHA256}"
[[ -f "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT" && ! -L "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT" ]] || die "missing gfxstream process metadata patch helper: ${GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT}"
GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256="$(sha256sum "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256" == "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "gfxstream process metadata patch helper hash changed: ${GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256}"
[[ -f "$GFXSTREAM_PROCESS_METADATA_PATCH" && ! -L "$GFXSTREAM_PROCESS_METADATA_PATCH" ]] || die "missing gfxstream process metadata patch: ${GFXSTREAM_PROCESS_METADATA_PATCH}"
GFXSTREAM_PROCESS_METADATA_PATCH_SHA256="$(sha256sum "$GFXSTREAM_PROCESS_METADATA_PATCH" | awk '{print $1}')"
[[ -f "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT" && ! -L "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT" ]] || die "missing RenderEngine context-priority patch helper: $RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT"
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256="$(sha256sum "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256" == "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "RenderEngine context-priority patch helper hash changed: $RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256"
[[ -f "$RENDERENGINE_CONTEXT_PRIORITY_PATCH" && ! -L "$RENDERENGINE_CONTEXT_PRIORITY_PATCH" ]] || die "missing RenderEngine context-priority patch: $RENDERENGINE_CONTEXT_PRIORITY_PATCH"
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256="$(sha256sum "$RENDERENGINE_CONTEXT_PRIORITY_PATCH" | awk '{print $1}')"
[[ "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256" == "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_EXPECTED_SHA256" ]] || die "RenderEngine context-priority patch hash changed: $RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256"
[[ -f "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE" && ! -L "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE" ]] || die "missing RenderEngine context-priority patch provenance: $RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE"
RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256="$(sha256sum "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE" | awk '{print $1}')"
[[ "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256" == "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_EXPECTED_SHA256" ]] || die "RenderEngine context-priority patch provenance hash changed: $RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256"
[[ "$GFXSTREAM_PROCESS_METADATA_PATCH_SHA256" == "$GFXSTREAM_PROCESS_METADATA_PATCH_EXPECTED_SHA256" ]] || die "gfxstream process metadata patch hash changed: ${GFXSTREAM_PROCESS_METADATA_PATCH_SHA256}"

mkdir -p "$AOSP_ROOT"
cd "$AOSP_ROOT"

if ((NO_SYNC == 1)); then
    [[ -d .repo ]] || die "--no-sync requires an existing repo checkout at $AOSP_ROOT"
else
    if [[ ! -d .repo ]]; then
        log "initializing AOSP ${AOSP_TAG} with a partial clone"
        repo init \
            -u "$AOSP_MANIFEST_URL" \
            -b "refs/tags/${AOSP_TAG}" \
            --partial-clone \
            --clone-filter=blob:limit=10M \
            --no-use-superproject
    else
        log "using existing repo metadata; exact tag is checked before sync"
    fi
fi

[[ -d .repo/manifests ]] || die "repo metadata is missing .repo/manifests"
MANIFEST_COMMIT_SHA="$(git -C .repo/manifests rev-parse HEAD 2>/dev/null || true)"
[[ "$MANIFEST_COMMIT_SHA" == "$AOSP_MANIFEST_COMMIT_SHA" ]] || die "manifest checkout is ${MANIFEST_COMMIT_SHA:-unlabelled}; expected ${AOSP_TAG} commit ${AOSP_MANIFEST_COMMIT_SHA}. Remove/recreate only this AOSP checkout or use the correct pinned checkout."

if ((NO_SYNC == 0)); then
    log "syncing only the pinned manifest at bounded source-sync parallelism ${SYNC_JOBS} (build parallelism ${JOBS})"
    repo sync -c --no-clone-bundle --no-tags -j"$SYNC_JOBS"
fi

# Keep Quickstep's bottom-edge InputMonitor out of the physical-navigation
# product. The helper validates the exact Launcher3 r4 revision and source
# hashes, applies the patch with --fuzz=0, and is idempotent on a resumed
# build. It runs after repo sync and before any Ninja target.
QUICKSTEP_NAVIGATION_PATCH_REPORT="${PWD}/.meomeoplayer-quickstep-hidden-navigation-patch.json"
log "applying the pinned Quickstep hidden-navigation source guard"
python3 "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT" \
    --aosp-root "$PWD" \
    --report "$QUICKSTEP_NAVIGATION_PATCH_REPORT" \
    >/dev/null
[[ -s "$QUICKSTEP_NAVIGATION_PATCH_REPORT" ]] || die "Quickstep navigation patch helper returned without a receipt: ${QUICKSTEP_NAVIGATION_PATCH_REPORT}"
QUICKSTEP_NAVIGATION_PATCH_REPORT_SHA256="$(sha256sum "$QUICKSTEP_NAVIGATION_PATCH_REPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_NAVIGATION_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep navigation patch receipt"

# Apply the source-only modern Recents patch after the hidden-navigation guard.
# The helper validates the pinned Launcher3 revision, shared MeoMeoUI bytes,
# and the complete post-image contract before any Ninja target runs.
QUICKSTEP_MODERN_RECENTS_PATCH_REPORT="$PWD/.meomeoplayer-quickstep-modern-recents-patch.json"
log "applying the pinned Quickstep modern Recents source patch"
python3 "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT" \
    --aosp-root "$PWD" \
    --patch "$QUICKSTEP_MODERN_RECENTS_PATCH" \
    --report "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" \
    >/dev/null || die "could not apply the pinned Quickstep modern Recents patch"
[[ -f "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" && ! -L "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" ]] || die "Quickstep modern Recents patch receipt is missing or symlinked: $QUICKSTEP_MODERN_RECENTS_PATCH_REPORT"
QUICKSTEP_MODERN_RECENTS_PATCH_INFO="$(python3 - "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed Quickstep modern Recents patch receipt: {error}")
if value.get("schema") != "meomeoplayer.quickstep-modern-recents-patch.v1":
    raise SystemExit("Quickstep modern Recents patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("Quickstep modern Recents patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("Quickstep modern Recents patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "packages/apps/Launcher3":
    raise SystemExit("Quickstep modern Recents patch receipt has an unexpected source project")
if value.get("source_project_revision") != "bbd0e27be08cf2f957b62f5af95669b3203b92a0":
    raise SystemExit("Quickstep modern Recents patch receipt has an unexpected source revision")
if value.get("source_project_tag_object") != "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e":
    raise SystemExit("Quickstep modern Recents patch receipt has an unexpected tag object")
if value.get("patch") != {
    "path": "GuestOS/navigation/quickstep-modern-recents.patch",
    "sha256": "973d3421ab110de00fc8247a4ac08714a2424c9dd9c1c73956d9b872cd8ec89a",
}:
    raise SystemExit("Quickstep modern Recents patch record does not match the reviewed patch")
if value.get("shared_ui_sources") != [
    {"path": "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java", "sha256": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5"},
    {"path": "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java", "sha256": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31"},
]:
    raise SystemExit("Quickstep modern Recents shared UI source contract changed")
if not isinstance(value.get("source_files"), list) or len(value["source_files"]) != 9:
    raise SystemExit("Quickstep modern Recents receipt must contain the reviewed nine source files")
if value.get("scope", {}).get("font_scale_mutated_or_clamped") is not False:
    raise SystemExit("Quickstep modern Recents receipt cannot mutate or clamp font scale")
if value.get("scope", {}).get("platform_touch_target_shrunk") is not False:
    raise SystemExit("Quickstep modern Recents receipt cannot shrink platform touch targets")
if value.get("scope", {}).get("activity_root_clipped") is not False:
    raise SystemExit("Quickstep modern Recents receipt cannot clip an activity root")
if value.get("scope", {}).get("software_rendering_requested") is not False:
    raise SystemExit("Quickstep modern Recents receipt cannot request software rendering")
if value.get("runtime_verified") is not False:
    raise SystemExit("Quickstep modern Recents patch receipt cannot claim runtime verification")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
PY
)" || die "Quickstep modern Recents patch receipt failed strict source validation"
QUICKSTEP_MODERN_RECENTS_PATCH_STATUS=""
QUICKSTEP_MODERN_RECENTS_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) QUICKSTEP_MODERN_RECENTS_PATCH_STATUS="$value" ;;
        source_revision) QUICKSTEP_MODERN_RECENTS_SOURCE_REVISION="$value" ;;
    esac
done <<< "$QUICKSTEP_MODERN_RECENTS_PATCH_INFO"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_STATUS" == "applied" || "$QUICKSTEP_MODERN_RECENTS_PATCH_STATUS" == "already_applied" ]] || die "Quickstep modern Recents patch did not report a verified status"
[[ "$QUICKSTEP_MODERN_RECENTS_SOURCE_REVISION" == "bbd0e27be08cf2f957b62f5af95669b3203b92a0" ]] || die "Quickstep modern Recents patch did not report the pinned source revision"
QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep modern Recents patch receipt"

# Keep the Safety Center registration in the pinned AOSP module source. The
# helper only accepts the exact Android 16 r4 raw-v36 config and strings, and
# writes a receipt in the checkout so final provenance binds the modified
# source bytes. This runs after repo sync and before any Ninja target.
SAFETY_CENTER_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-safety-center-patch.json"
log "registering the operator-provided GMS Advanced Protection Safety Center sources"
python3 "$SAFETY_CENTER_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --report "$SAFETY_CENTER_PATCH_REPORT" \
    >/dev/null
[[ -s "$SAFETY_CENTER_PATCH_REPORT" ]] || die "Safety Center patch helper returned without a receipt: ${SAFETY_CENTER_PATCH_REPORT}"
SAFETY_CENTER_PATCH_REPORT_SHA256="$(sha256sum "$SAFETY_CENTER_PATCH_REPORT" | awk '{print $1}')"
[[ "$SAFETY_CENTER_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Safety Center patch receipt"
SAFETY_CENTER_PATCH_SCRIPT_SHA256="$(sha256sum "$SAFETY_CENTER_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$SAFETY_CENTER_PATCH_SCRIPT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Safety Center patch helper"

# A previous build may have reached the final continuous-corner composition.
# Restore only its exact verified preimages before replaying earlier patches.
# The helper rejects unknown or mixed states before changing source files.
SYSTEMUI_CONTINUOUS_CORNERS_RESTORE_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-continuous-corners-restore.json"
log "restoring the verified SystemUI composition preimages for a repeatable build"
python3 "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --restore-composed-preimage \
    --report "$SYSTEMUI_CONTINUOUS_CORNERS_RESTORE_REPORT" \
    >/dev/null
python3 - "$SYSTEMUI_CONTINUOUS_CORNERS_RESTORE_REPORT" <<'PY'
import json
import sys
from pathlib import Path

report = json.loads(Path(sys.argv[1]).read_text())
if report.get("status") not in {"restored", "already_preimage", "not_applied"}:
    raise SystemExit("continuous-corners restore did not verify a supported source state")
PY

# Apply the bounded high-font-scale Volume Panel accessibility patch before
# any Ninja target.  The helper accepts only pinned Android 16 r4 bytes and
# emits a receipt that is exported with the product image.
VOLUME_PANEL_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-volume-panel-patch.json"
log "applying the reviewed high-font-scale Volume Panel accessibility patch"
python3 "$VOLUME_PANEL_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --report "$VOLUME_PANEL_PATCH_REPORT" \
    >/dev/null
[[ -s "$VOLUME_PANEL_PATCH_REPORT" ]] || die "Volume Panel patch helper returned without a receipt: ${VOLUME_PANEL_PATCH_REPORT}"
VOLUME_PANEL_PATCH_REPORT_SHA256="$(sha256sum "$VOLUME_PANEL_PATCH_REPORT" | awk '{print $1}')"
[[ "$VOLUME_PANEL_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Volume Panel patch receipt"
VOLUME_PANEL_PATCH_SCRIPT_SHA256="$(sha256sum "$VOLUME_PANEL_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$VOLUME_PANEL_PATCH_SCRIPT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Volume Panel patch helper"

# Keep the Android 16 expressive permission grant action reachable at large
# density/font scale.  The helper validates the exact PermissionController
# module revision and resource bytes, then writes a typed receipt before any
# Ninja target runs.
PERMISSION_DIALOG_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-permission-dialog-patch.json"
log "making the pinned expressive permission grant action reachability-aware"
python3 "$PERMISSION_DIALOG_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --report "$PERMISSION_DIALOG_PATCH_REPORT" \
    >/dev/null
[[ -s "$PERMISSION_DIALOG_PATCH_REPORT" ]] || die "Permission dialog patch helper returned without a receipt: ${PERMISSION_DIALOG_PATCH_REPORT}"
PERMISSION_DIALOG_PATCH_REPORT_SHA256="$(sha256sum "$PERMISSION_DIALOG_PATCH_REPORT" | awk '{print $1}')"
[[ "$PERMISSION_DIALOG_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Permission dialog patch receipt"

# Apply the reviewed compatibility fence to the pinned AOSP gfxstream guest
# producers. A source drift fails before Ninja so an unreviewed GPU binary is
# never produced. The existing rcBindTexture/rcGetRendererVersion protocol is
# preserved; no software renderer or new host opcode is introduced.
GFXSTREAM_BIND_SYNC_REPORT="${AOSP_ROOT}/.meomeoplayer-gfxstream-bind-sync-patch.json"
GFXSTREAM_BIND_SYNC_INFO="$(python3 - "$AOSP_ROOT" "$GFXSTREAM_BIND_SYNC_PATCH" "$GFXSTREAM_BIND_SYNC_REPORT" "$GFXSTREAM_BIND_SYNC_PATCH_SHA256" "$GFXSTREAM_BIND_SYNC_EXPECTED_SOURCE_REVISION" \
    "$GFXSTREAM_BIND_SYNC_BEFORE_HASH_EGL" "$GFXSTREAM_BIND_SYNC_AFTER_HASH_EGL" \
    "$GFXSTREAM_BIND_SYNC_BEFORE_HASH_GLES1" "$GFXSTREAM_BIND_SYNC_AFTER_HASH_GLES1" \
    "$GFXSTREAM_BIND_SYNC_BEFORE_HASH_GLES2" "$GFXSTREAM_BIND_SYNC_AFTER_HASH_GLES2" <<'PY'
import hashlib
import json
from pathlib import Path
import os
import subprocess
import sys
import tempfile

root = Path(sys.argv[1]).resolve()
patch_path = Path(sys.argv[2]).resolve()
report_path = Path(sys.argv[3]).resolve()
expected_patch_sha = sys.argv[4]
expected_source_revision = sys.argv[5]
expected = {
    "hardware/google/gfxstream/guest/egl/egl.cpp": (sys.argv[6], sys.argv[7]),
    "hardware/google/gfxstream/guest/GLESv1/gl.cpp": (sys.argv[8], sys.argv[9]),
    "hardware/google/gfxstream/guest/GLESv2/gl2.cpp": (sys.argv[10], sys.argv[11]),
}

def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()

def fail(message: str) -> None:
    raise SystemExit(f"gfxstream-bind-sync: {message}")

if not root.is_dir() or root.is_symlink():
    fail(f"AOSP root is not a directory: {root}")
if sha256(patch_path) != expected_patch_sha:
    fail("patch SHA-256 changed after the shell preflight")

paths = {}
for relative, (before, after) in expected.items():
    path = root / relative
    if path.is_symlink() or not path.is_file():
        fail(f"expected regular source file is missing or a symlink: {relative}")
    paths[relative] = path

current = {relative: sha256(path) for relative, path in paths.items()}
before_hashes = {relative: values[0] for relative, values in expected.items()}
after_hashes = {relative: values[1] for relative, values in expected.items()}
if current == before_hashes:
    command = ["patch", "--batch", "--forward", "--fuzz=0", "--no-backup-if-mismatch", "-p1", "-d", str(root)]
    dry_run = subprocess.run(command + ["--dry-run"], input=patch_path.read_bytes(), stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, check=False)
    if dry_run.returncode != 0:
        fail("patch dry-run failed:\n" + dry_run.stdout.decode("utf-8", "replace")[-4000:])
    applied = subprocess.run(command, input=patch_path.read_bytes(), stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, check=False)
    if applied.returncode != 0:
        fail("patch application failed:\n" + applied.stdout.decode("utf-8", "replace")[-4000:])
    status = "applied"
elif current == after_hashes:
    status = "already_applied"
else:
    details = {relative: {"observed": current[relative], "expected_before": before, "expected_after": after}
               for relative, (before, after) in expected.items()}
    fail("source files do not match the reviewed before/after hashes: " + json.dumps(details, sort_keys=True))

final = {relative: sha256(path) for relative, path in paths.items()}
if final != after_hashes:
    fail("post-application source hashes do not match the reviewed candidate")

gfxstream_root = root / "hardware/google/gfxstream"
try:
    revision = subprocess.check_output(["git", "-C", str(gfxstream_root), "rev-parse", "HEAD"], text=True,
                                       stderr=subprocess.STDOUT).strip()
except (OSError, subprocess.CalledProcessError):
    fail("could not read the gfxstream source revision")
if revision != expected_source_revision:
    fail(f"gfxstream source revision drifted: observed {revision}, expected Android 16 r4 {expected_source_revision}")

record = {
    "schema": "meomeoplayer.gfxstream-colorbuffer-bind-sync-patch.v1",
    "status": status,
    "patch": {"path": str(patch_path), "sha256": expected_patch_sha},
    "source_project": "hardware/google/gfxstream",
    "source_revision": revision,
    "expected_source_revision": expected_source_revision,
    "source_revision_match": True,
    "changed_files": [
        {"path": relative, "before_sha256": before_hashes[relative], "after_sha256": after_hashes[relative]}
        for relative in expected
    ],
    "protocol": "existing rcBindTexture followed by synchronous rcGetRendererVersion readback",
}
report_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=report_path.parent, delete=False) as stream:
    json.dump(record, stream, indent=2, sort_keys=True)
    stream.write("\n")
    temporary = Path(stream.name)
os.chmod(temporary, 0o600)
os.replace(temporary, report_path)
print(f"status={status}")
print(f"source_revision={revision}")
PY
)" || die "could not apply the reviewed gfxstream ColorBuffer bind-sync patch"
GFXSTREAM_BIND_SYNC_STATUS=""
GFXSTREAM_BIND_SYNC_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) GFXSTREAM_BIND_SYNC_STATUS="$value" ;;
        source_revision) GFXSTREAM_BIND_SYNC_SOURCE_REVISION="$value" ;;
    esac
done <<< "$GFXSTREAM_BIND_SYNC_INFO"
[[ "$GFXSTREAM_BIND_SYNC_STATUS" == "applied" || "$GFXSTREAM_BIND_SYNC_STATUS" == "already_applied" ]] || die "gfxstream ColorBuffer patch did not report a verified status"
GFXSTREAM_BIND_SYNC_REPORT_SHA256="$(sha256sum "$GFXSTREAM_BIND_SYNC_REPORT" | awk '{print $1}')"
[[ "$GFXSTREAM_BIND_SYNC_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the gfxstream ColorBuffer patch receipt"

# The legacy HostConnection path does not carry the process metadata emitted
# by modern GfxStreamRenderControl. Apply the separately reviewed, exact-byte
# guest patch after bind-sync and attest its source revision/bytes before any
# Ninja target. The helper is idempotent and leaves PUID=0 as the failure
# sentinel; it does not spoof a package identity or Vulkan device name.
GFXSTREAM_PROCESS_METADATA_REPORT="${AOSP_ROOT}/.meomeoplayer-gfxstream-process-metadata-patch.json"
GFXSTREAM_PROCESS_METADATA_INFO="$(python3 "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$GFXSTREAM_PROCESS_METADATA_PATCH" \
    --report "$GFXSTREAM_PROCESS_METADATA_REPORT")" \
    || die "could not apply the reviewed gfxstream process metadata patch"
GFXSTREAM_PROCESS_METADATA_STATUS=""
GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION=""
GFXSTREAM_PROCESS_METADATA_SOURCE_SHA256=""
while IFS='=' read -r key value; do
    case "$key" in
        status) GFXSTREAM_PROCESS_METADATA_STATUS="$value" ;;
        source_revision) GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION="$value" ;;
        source_sha256) GFXSTREAM_PROCESS_METADATA_SOURCE_SHA256="$value" ;;
    esac
done <<< "$GFXSTREAM_PROCESS_METADATA_INFO"
[[ "$GFXSTREAM_PROCESS_METADATA_STATUS" == "applied" || "$GFXSTREAM_PROCESS_METADATA_STATUS" == "already_applied" ]] || die "gfxstream process metadata patch did not report a verified status"
[[ "$GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION" == "$GFXSTREAM_PROCESS_METADATA_EXPECTED_SOURCE_REVISION" ]] || die "gfxstream process metadata patch source revision is not pinned"
[[ "$GFXSTREAM_PROCESS_METADATA_SOURCE_SHA256" == "$GFXSTREAM_PROCESS_METADATA_AFTER_HASH" ]] || die "gfxstream process metadata patch source bytes are not pinned"
GFXSTREAM_PROCESS_METADATA_REPORT_SHA256="$(sha256sum "$GFXSTREAM_PROCESS_METADATA_REPORT" | awk '{print $1}')"
# SurfaceFlinger asks for this value synchronously during SystemUI startup.
# Apply the cache fix in frameworks/native before any target build; the
# helper keeps the EGL query on the RenderEngine thread and attests exact
# before/after source bytes.
RENDERENGINE_CONTEXT_PRIORITY_REPORT="$AOSP_ROOT/.meomeoplayer-renderengine-context-priority-cache-patch.json"
RENDERENGINE_CONTEXT_PRIORITY_INFO="$(python3 "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$RENDERENGINE_CONTEXT_PRIORITY_PATCH" \
    --report "$RENDERENGINE_CONTEXT_PRIORITY_REPORT")" \
    || die "could not apply the reviewed RenderEngine context-priority cache patch"
RENDERENGINE_CONTEXT_PRIORITY_STATUS=""
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) RENDERENGINE_CONTEXT_PRIORITY_STATUS="$value" ;;
        source_revision) RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION="$value" ;;
    esac
done <<< "$RENDERENGINE_CONTEXT_PRIORITY_INFO"
[[ "$RENDERENGINE_CONTEXT_PRIORITY_STATUS" == "applied" || "$RENDERENGINE_CONTEXT_PRIORITY_STATUS" == "already_applied" ]] || die "RenderEngine context-priority cache patch did not report a verified status"
[[ "$RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION" == "$RENDERENGINE_CONTEXT_PRIORITY_EXPECTED_SOURCE_REVISION" ]] || die "RenderEngine context-priority cache patch source revision is not pinned"
RENDERENGINE_CONTEXT_PRIORITY_REPORT_SHA256="$(sha256sum "$RENDERENGINE_CONTEXT_PRIORITY_REPORT" | awk '{print $1}')"
[[ "$RENDERENGINE_CONTEXT_PRIORITY_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the RenderEngine context-priority patch receipt"
[[ "$GFXSTREAM_PROCESS_METADATA_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the gfxstream process metadata patch receipt"

GOLDFISH_COMMIT_SHA="$(git -C device/generic/goldfish rev-parse HEAD 2>/dev/null || true)"
[[ "$GOLDFISH_COMMIT_SHA" == "$AOSP_GOLDFISH_COMMIT_SHA" ]] || die "goldfish checkout is ${GOLDFISH_COMMIT_SHA:-missing}; expected ${AOSP_TAG} commit ${AOSP_GOLDFISH_COMMIT_SHA}"

# The pinned goldfish tree intentionally scopes emu_img_zip to sdk_* and
# gcar_* products. MeoMeoPlayer is a source-built product, so apply one small,
# auditable product guard extension in the pinned checkout before invoking the
# canonical AOSP packaging rule. The patch is content-checked against HEAD and
# is the only dirty path permitted in the goldfish tree. This keeps the zip's
# NOTICE/source.properties/VerifiedBootParams/advancedFeatures/encryption key,
# kernel command line, data directory and QEMU composite images generated by
# the upstream rule instead of hand-copying a partial SDK image.
GOLDFISH_EMU_IMG_ZIP_RELATIVE="build/tasks.workaround/emu_img_zip.mk"
GOLDFISH_EMU_IMG_ZIP_PATH="${AOSP_ROOT}/device/generic/goldfish/${GOLDFISH_EMU_IMG_ZIP_RELATIVE}"
[[ -f "$GOLDFISH_EMU_IMG_ZIP_PATH" ]] || die "pinned goldfish packaging rule is missing: ${GOLDFISH_EMU_IMG_ZIP_RELATIVE}"

GOLDFISH_PATCH_INFO="$(python3 - "$AOSP_ROOT/device/generic/goldfish" "$GOLDFISH_EMU_IMG_ZIP_RELATIVE" <<'PY'
import hashlib
import subprocess
import sys
from pathlib import Path

repo = Path(sys.argv[1])
relative = sys.argv[2]
path = repo / relative
old_guard = b"ifneq ($(filter sdk_% gcar_%, $(TARGET_PRODUCT)),)"
new_guard = b"ifneq ($(filter sdk_% gcar_% meomeo_%, $(TARGET_PRODUCT)),)"

def fail(message: str) -> None:
    raise SystemExit(f"build-android-guest: error: {message}")

try:
    subprocess.run(
        ["git", "-C", str(repo), "ls-files", "--error-unmatch", relative],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    base = subprocess.check_output(["git", "-C", str(repo), "show", f"HEAD:{relative}"])
except subprocess.CalledProcessError:
    fail(f"{relative} is not the tracked file from the pinned goldfish commit")

current = path.read_bytes()
if base.count(old_guard) != 1 or base.count(new_guard) != 0:
    fail("pinned emu_img_zip.mk guard did not match the expected single upstream form; refusing to guess a patch")
expected = base.replace(old_guard, new_guard, 1)
if current == base:
    path.write_bytes(expected)
    applied = "true"
elif current == expected:
    applied = "false"
else:
    fail("goldfish emu_img_zip.mk has edits other than the owned product-guard patch")

status = subprocess.check_output(
    ["git", "-C", str(repo), "status", "--porcelain", "--untracked-files=all"],
    text=True,
)
for line in status.splitlines():
    if not line:
        continue
    if len(line) < 4 or line[3:] != relative:
        fail(f"goldfish tree has an unexpected dirty path: {line}")

def digest(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()

print(f"base_sha256={digest(base)}")
print(f"patched_sha256={digest(expected)}")
print(f"patch_applied={applied}")
PY
)"
while IFS='=' read -r key value; do
    case "$key" in
        base_sha256) GOLDFISH_EMU_IMG_ZIP_BASE_SHA256="$value" ;;
        patched_sha256) GOLDFISH_EMU_IMG_ZIP_PATCHED_SHA256="$value" ;;
        patch_applied) GOLDFISH_EMU_IMG_ZIP_PATCH_APPLIED="$value" ;;
    esac
done <<< "$GOLDFISH_PATCH_INFO"
[[ "${GOLDFISH_EMU_IMG_ZIP_BASE_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || die "goldfish patch did not produce a base hash"
[[ "${GOLDFISH_EMU_IMG_ZIP_PATCHED_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || die "goldfish patch did not produce a patched hash"
GOLDFISH_EMU_IMG_ZIP_PATCH_SHA256="$(git -C device/generic/goldfish diff HEAD --binary -- "$GOLDFISH_EMU_IMG_ZIP_RELATIVE" | sha256sum | awk '{print $1}')"
[[ "$GOLDFISH_EMU_IMG_ZIP_PATCH_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the owned goldfish patch"
[[ "$(sha256sum "$GOLDFISH_EMU_IMG_ZIP_PATH" | awk '{print $1}')" == "$GOLDFISH_EMU_IMG_ZIP_PATCHED_SHA256" ]] || die "goldfish emu_img_zip.mk hash changed after patching"

# Stage only the files owned by this project. A pre-existing destination must
# carry the marker created below; otherwise the script refuses to overwrite an
# unrelated AOSP device tree.
STAGED_DEVICE_DIR="${AOSP_ROOT}/device/meomeo/meomeo_arm64"
stage_owned_sources "$STAGED_DEVICE_DIR" "$OVERLAY_SRC" "$GUEST_HOME_SRC" "$GUEST_ROOT_SRC" "$GUEST_UI_SRC" "$GUEST_BROWSER_SRC" "$AOSP_TAG"

# Apply the exact native DeskClock/DocumentsUI source patch after source
# staging and before any Soong/Ninja target.  The helper is read-only by
# default, validates both pinned app revisions and the embedded shared
# MeoMeoUI bytes, then records the applied source state in a typed receipt.
# This is separate from the resource-only modernization helper below: both
# gates are required, and neither is a runtime/visual acceptance claim.
SYSTEM_APPS_UI_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-system-apps-ui-patches.json"
log "applying the pinned native DeskClock/DocumentsUI UI source patches"
python3 "$SYSTEM_APPS_UI_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --shared-ui-root "$GUEST_UI_SRC/src/dev/meomeoplayer/ui" \
    --apply \
    --report "$SYSTEM_APPS_UI_PATCH_REPORT" \
    >/dev/null || die "native stock app UI source patch gate failed"
[[ -f "$SYSTEM_APPS_UI_PATCH_REPORT" && ! -L "$SYSTEM_APPS_UI_PATCH_REPORT" ]] || die "stock app UI patch receipt is missing or symlinked: ${SYSTEM_APPS_UI_PATCH_REPORT}"
python3 - "$SYSTEM_APPS_UI_PATCH_REPORT" <<'PY' || die "stock app UI patch receipt is not a passing source apply report"
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed stock app UI patch receipt: {error}")
if value.get("schema") != "meomeo.system-apps-ui-patches.v1":
    raise SystemExit("stock app UI patch receipt has an unsupported schema")
if value.get("mode") != "apply" or value.get("source_only") is not True:
    raise SystemExit("stock app UI patch receipt did not record a source-only apply")
if value.get("runtime_verified") is not False:
    raise SystemExit("stock app UI patch receipt cannot claim runtime verification")
projects = value.get("projects")
if not isinstance(projects, dict) or set(projects) != {"DeskClock", "DocumentsUI"}:
    raise SystemExit("stock app UI patch receipt does not cover both native apps")
for app, project in projects.items():
    if project.get("source_state") != "applied":
        raise SystemExit(f"{app} source patch was not applied")
    if app == "DeskClock" and project.get("android_bp_state") != "patched":
        raise SystemExit("DeskClock Android.bp source patch was not applied")
PY
SYSTEM_APPS_UI_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEM_APPS_UI_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEM_APPS_UI_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash stock app UI patch receipt"

# Validate the pinned AOSP app preimages and stage only the reviewed native
# DeskClock/DocumentsUI resource overlay.  This runs after product-owned source
# staging so the helper's destination is the exact tree that Soong will read;
# it emits a receipt even though no AOSP app source file is rewritten.
SYSTEM_APPS_MODERNIZATION_REPORT="${AOSP_ROOT}/.meomeoplayer-system-apps-modernization.json"
log "validating and staging native DeskClock/DocumentsUI modernization"
python3 "$SYSTEM_APPS_MODERNIZATION_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --preimage-manifest "$SYSTEM_APPS_PREIMAGE_MANIFEST" \
    --overlay-root "$SYSTEM_APPS_MODERNIZATION_OVERLAY" \
    --apply \
    --report "$SYSTEM_APPS_MODERNIZATION_REPORT" \
    >/dev/null || die "stock app modernization preimage/overlay gate failed"
[[ -f "$SYSTEM_APPS_MODERNIZATION_REPORT" && ! -L "$SYSTEM_APPS_MODERNIZATION_REPORT" ]] || die "stock app modernization receipt is missing or symlinked: ${SYSTEM_APPS_MODERNIZATION_REPORT}"
python3 - "$SYSTEM_APPS_MODERNIZATION_REPORT" <<'PY' || die "stock app modernization receipt is not a passing apply report"
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed stock app modernization receipt: {error}")
if value.get("schema") != "meomeo.system-apps-modernization-check.v1":
    raise SystemExit("stock app modernization receipt has an unsupported schema")
if value.get("mode") != "apply":
    raise SystemExit("stock app modernization receipt did not record apply mode")
failures = value.get("failures")
if failures != []:
    raise SystemExit(f"stock app modernization receipt contains failures: {failures!r}")
if not value.get("staged_destination"):
    raise SystemExit("stock app modernization receipt has no staged destination")
PY
SYSTEM_APPS_MODERNIZATION_REPORT_SHA256="$(sha256sum "$SYSTEM_APPS_MODERNIZATION_REPORT" | awk '{print $1}')"
[[ "$SYSTEM_APPS_MODERNIZATION_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash stock app modernization receipt"

# The compact notification-scroll patch adds the resource consumed by the
# overlay below. Apply it before resource-name validation so the validator
# checks the actual post-patch AOSP source instead of rejecting a known source
# addition as an unknown overlay resource.
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-compact-notification-scroll-patch.json"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_INFO="$(python3 "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH" \
    --report "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT")" || die "could not apply the pinned SystemUI compact notification-scroll patch"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_STATUS=""
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_INFO"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_STATUS" == "applied" || "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_STATUS" == "already_applied" ]] || die "SystemUI compact notification-scroll patch did not report a verified status"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_REVISION" =~ ^[0-9a-f]{40}$ ]] || die "SystemUI compact notification-scroll patch did not report the pinned source revision"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT" ]] || die "SystemUI compact notification-scroll patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT}"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI compact notification-scroll patch receipt"

# These release values select implementations already present in the pinned
# Android 16 tree. Validate resource/flag names before materializing them; a
# source mismatch must fail before lunch rather than silently ignore an overlay.
log "validating product SystemUI resources and staging Expressive release values"
python3 "${REPO_ROOT}/GuestOS/systemui/validate-overlay.py" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/phosphor/validate-phosphor.py" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/rectangular-profile/validate-rectangular-profile.py" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/statusbar/validate-statusbar-accessibility.py" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/stage-releaseflags.py" --aosp-root "$AOSP_ROOT"
SYSTEMUI_COMPACT_QS_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-compact-qs-patch.json"
SYSTEMUI_COMPACT_QS_PATCH_INFO="$(python3 "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$SYSTEMUI_COMPACT_QS_PATCH" \
    --report "$SYSTEMUI_COMPACT_QS_PATCH_REPORT")" || die "could not apply the pinned SystemUI compact QS patch"
SYSTEMUI_COMPACT_QS_PATCH_STATUS=""
SYSTEMUI_COMPACT_QS_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_COMPACT_QS_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_COMPACT_QS_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_COMPACT_QS_PATCH_INFO"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_STATUS" == "applied" || "$SYSTEMUI_COMPACT_QS_PATCH_STATUS" == "already_applied" ]] || die "SystemUI compact QS patch did not report a verified status"
[[ "$SYSTEMUI_COMPACT_QS_SOURCE_REVISION" =~ ^[0-9a-f]{40}$ ]] || die "SystemUI compact QS patch did not report the pinned source revision"
[[ -f "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" ]] || die "SystemUI compact QS patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_QS_PATCH_REPORT}"
SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI compact QS patch receipt"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-statusbar-battery-patch.json"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_INFO="$(python3 "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$SYSTEMUI_STATUSBAR_BATTERY_PATCH" \
    --legacy-patch "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH" \
    --report "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT")" || die "could not apply the pinned SystemUI status-bar battery patch"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_STATUS=""
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_STATUSBAR_BATTERY_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_STATUSBAR_BATTERY_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_INFO"
[[ "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_STATUS" == "applied" || "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_STATUS" == "already_applied" || "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_STATUS" == "migrated_from_legacy" ]] || die "SystemUI status-bar battery patch did not report a verified status"
[[ "$SYSTEMUI_STATUSBAR_BATTERY_SOURCE_REVISION" =~ ^[0-9a-f]{40}$ ]] || die "SystemUI status-bar battery patch did not report the pinned source revision"
[[ -f "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT" && ! -L "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT" ]] || die "SystemUI status-bar battery patch receipt is missing or symlinked: ${SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT}"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI status-bar battery patch receipt"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-compact-notification-width-patch.json"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_INFO="$(python3 "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH" \
    --report "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT")" || die "could not apply the pinned SystemUI compact notification-width patch"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_STATUS=""
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_INFO"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_STATUS" == "applied" || "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_STATUS" == "already_applied" ]] || die "SystemUI compact notification-width patch did not report a verified status"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_REVISION" =~ ^[0-9a-f]{40}$ ]] || die "SystemUI compact notification-width patch did not report the pinned source revision"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT" ]] || die "SystemUI compact notification-width patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT}"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI compact notification-width patch receipt"

# Apply the bounded continuous-corner SystemUI patch against the pinned
# frameworks/base checkout.  The helper discovers the reviewed patch beside
# itself, verifies the exact 11-file post-image contract, and emits a typed
# source-only receipt.  It deliberately does not claim booted/runtime UI
# validation.
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-continuous-corners-patch.json"
python3 "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --report "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" \
    >/dev/null || die "could not apply the pinned SystemUI continuous-corners patch"
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" ]] || die "SystemUI continuous-corners patch receipt is missing or symlinked: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT}"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_INFO="$(python3 - "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed SystemUI continuous-corners patch receipt: {error}")

expected_files = [
    ("frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt", "eb1143e135a7e28572192249dc06ee7b0c7f03a49bfe6c544e2767a212ac68b7"),
    ("frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/button/ui/composable/BottomComponentButtonSurface.kt", "65c2244a095f50aa8ab619a56a4a0e626458d2d5390f99d12b2cc089f7639df1"),
    ("frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/button/ui/composable/ButtonComponent.kt", "e64e0627c02b41515ee8b3a7a1df38d1debd979de35cd4e2e0a7afe195f67517"),
    ("frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt", "298316b6f722a02468619f38849bc50498f1af2d7ba9ad4ebb7cda84a0a6e9ea"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/ui/MeoMeoContinuousCornerShape.kt", "dacd9040b751e05fb4c71cda900a605189766e531165d703e56d7e72c6b04797"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt", "d98ba2d0bf7e0810dfbba60275757f7fb2e0449f421236c90e7d8780861fa1b8"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/ExpandableOutlineView.java", "9b3ae0da937113e904137aeabc79372ead3377d8f89c2cc6b4de39b90362b003"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationBackgroundView.java", "bdb312a2003d908081356f7bd25e821a93af9f2d668ec62832b4b3e312a0ec82"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/NotificationStackScrollLayout.java", "27165a841ec4138f7a9bb0fe2f6e1fda79329f4303f744375c81716d299eeb9b"),
    ("frameworks/base/packages/SystemUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java", "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5"),
    ("frameworks/base/packages/SystemUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java", "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31"),
]
if value.get("schema") != "meomeoplayer.android16-systemui-continuous-corners-patch.v1":
    raise SystemExit("SystemUI continuous-corners patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("SystemUI continuous-corners patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("SystemUI continuous-corners patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "frameworks/base":
    raise SystemExit("SystemUI continuous-corners patch receipt has an unexpected source project")
if value.get("source_project_revision") != "45034f0663f960d9ee5fb0a101a4732b71f6e2f4":
    raise SystemExit("SystemUI continuous-corners patch receipt has an unexpected source revision")
if value.get("patch") != {"path": "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch", "sha256": "58fc63582823638270916f88d717b7afb725ab6cc6e93f3d931e40ee81d8ecdb"}:
    raise SystemExit("SystemUI continuous-corners patch record does not match the reviewed patch")
if value.get("provenance_path") != "GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json":
    raise SystemExit("SystemUI continuous-corners patch receipt has an unexpected provenance path")
expected_scope = {
    "notification_rows_and_stack_clip": True,
    "quick_settings_tiles_and_footer": True,
    "volume_panel_and_media_output": True,
    "full_activity_root_clip": False,
    "input_or_accessibility_bounds_changed": False,
    "font_scale_clamped": False,
}
if value.get("scope") != expected_scope:
    raise SystemExit("SystemUI continuous-corners patch scope does not match the reviewed contract")
expected_source_files = [{"path": path, "sha256": digest} for path, digest in expected_files]
if value.get("source_files") != expected_source_files:
    raise SystemExit("SystemUI continuous-corners patch source_files do not match the reviewed 11-file contract")
if value.get("runtime_verified") is not False:
    raise SystemExit("SystemUI continuous-corners patch receipt cannot claim runtime verification")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
PY
)" || die "SystemUI continuous-corners patch receipt failed strict source validation"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_STATUS=""
SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_CONTINUOUS_CORNERS_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_INFO"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_STATUS" == "applied" || "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_STATUS" == "already_applied" ]] || die "SystemUI continuous-corners patch did not report a verified status"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_REVISION" == "45034f0663f960d9ee5fb0a101a4732b71f6e2f4" ]] || die "SystemUI continuous-corners patch did not report the pinned source revision"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI continuous-corners patch receipt"
log "validating framework default wallpaper overlay qualifiers"
python3 "${REPO_ROOT}/Scripts/validate-default-wallpaper.py" \
    --overlay-root "$OVERLAY_SRC" \
    >/dev/null

STAGED_GMS_DIR="${STAGED_DEVICE_DIR}/gms"
GMS_REPORT=""
GMS_BUNDLE_SHA256=""
AAPT2_PATH=""
APKSIGNER_PATH=""
APKSIGNER_JAR=""
if [[ -n "$GMS_BUNDLE" ]]; then
    log "validating operator-provided Play Store/GMS/GSF bundle"
    python3 "${REPO_ROOT}/Scripts/validate-meomeo-gms-bundle.py" \
        "$GMS_BUNDLE" \
        "$STAGED_GMS_DIR" \
        --prepare-only \
        --report "${STAGED_GMS_DIR}/meomeoplayer-gms-provenance.json"
    GMS_REPORT="${STAGED_GMS_DIR}/meomeoplayer-gms-provenance.json"
fi

log "loading AOSP environment and selecting meomeo_arm64 userdebug"
# AOSP creates this file only inside the pinned checkout; shellcheck cannot
# resolve it from the project workspace.
# shellcheck source=/dev/null
if ! aosp_with_nounset_disabled source build/envsetup.sh; then
    die "AOSP envsetup.sh failed"
fi
if ! aosp_with_nounset_disabled lunch meomeo_arm64 aosp_current userdebug; then
    die "AOSP lunch failed for meomeo_arm64 aosp_current userdebug"
fi

if [[ -n "$GMS_BUNDLE" ]]; then
    # A clean AOSP checkout has no out/host validation tools yet. Build the
    # exact pinned-tree host modules before invoking the full bundle validator;
    # do not fall back to an SDK image's apksigner or a host-global binary.
    # Android 16's java_binary_host installs the wrapper in bin/ and its jar
    # in framework/, so pass both paths explicitly to the validator.
    log "building pinned AOSP host validation tools (aapt2, apksigner)"
    if ! aosp_with_nounset_disabled m -j"$JOBS" aapt2 apksigner; then
        die "AOSP host validation tools build failed"
    fi
    AOSP_HOST_OUT_EXECUTABLES="$(aosp_with_nounset_disabled get_build_var HOST_OUT_EXECUTABLES)" || die "AOSP get_build_var HOST_OUT_EXECUTABLES failed"
    AOSP_HOST_OUT="$(aosp_with_nounset_disabled get_build_var HOST_OUT)" || die "AOSP get_build_var HOST_OUT failed"
    AAPT2_PATH="${AOSP_HOST_OUT_EXECUTABLES}/aapt2"
    APKSIGNER_PATH="${AOSP_HOST_OUT_EXECUTABLES}/apksigner"
    APKSIGNER_JAR="${AOSP_HOST_OUT}/framework/apksigner.jar"
    [[ -x "$AAPT2_PATH" ]] || die "AOSP aapt2 is required to validate the external GMS bundle: ${AAPT2_PATH}"
    [[ -x "$APKSIGNER_PATH" ]] || die "AOSP apksigner wrapper is required to validate the external GMS bundle: ${APKSIGNER_PATH}"
    [[ -f "$APKSIGNER_JAR" ]] || die "AOSP apksigner.jar is required for signing-lineage validation: ${APKSIGNER_JAR}"
    command -v java >/dev/null 2>&1 || die "java is required for APK signing-lineage validation"
    command -v javac >/dev/null 2>&1 || die "javac is required for APK signing-lineage validation"
    python3 "${REPO_ROOT}/Scripts/validate-meomeo-gms-bundle.py" \
        "$GMS_BUNDLE" \
        "$STAGED_GMS_DIR" \
        --aapt2 "$AAPT2_PATH" \
        --apksigner "$APKSIGNER_PATH" \
        --apksigner-jar "$APKSIGNER_JAR" \
        --java "$(command -v java)" \
        --javac "$(command -v javac)" \
        --lineage-source "${REPO_ROOT}/Scripts/inspect-apk-lineage.java" \
        --report "$GMS_REPORT"
fi

if [[ -n "$GMS_BUNDLE" ]]; then
    # The validator emits the same canonical file/tree digest used later by
    # package-meomeo-system.py. Read it from the final, lineage-validated
    # report so the guest provenance and the managed package bind to exactly
    # the operator input that produced the prebaked Google files.
    GMS_BUNDLE_SHA256="$(python3 - "$GMS_REPORT" <<'PY'
import json
import re
import sys
from pathlib import Path

report_path = Path(sys.argv[1])
try:
    report = json.loads(report_path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"cannot read Google bundle provenance report: {error}")
digest = report.get("source_sha256")
if not isinstance(digest, str) or re.fullmatch(r"[0-9a-fA-F]{64}", digest) is None:
    raise SystemExit("Google bundle provenance report has no canonical source_sha256")
if report.get("source_kind") != "directory":
    raise SystemExit("Google bundle provenance report has an unsupported source_kind")
if report.get("lineage", {}).get("verified") is not True:
    raise SystemExit("Google bundle provenance report is not lineage-verified")
print(digest.lower())
PY
)"
    [[ "$GMS_BUNDLE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "Google bundle validator returned an invalid canonical hash"
fi

# The final APK resource gate below is required for both normal and explicit
# root-only engineering images.  A clean AOSP tree may not have built these
# host tools yet when no external Google bundle is supplied, so build the
# pinned-tree validators before the guest image is produced instead of
# silently accepting a source-only resource check.
if [[ -z "$AAPT2_PATH" || -z "$APKSIGNER_PATH" ]]; then
    log "building pinned AOSP APK resource validation tools (aapt2, apksigner)"
    if ! aosp_with_nounset_disabled m -j"$JOBS" aapt2 apksigner; then
        die "AOSP APK resource validation tools build failed"
    fi
    AOSP_HOST_OUT_EXECUTABLES="$(aosp_with_nounset_disabled get_build_var HOST_OUT_EXECUTABLES)" || die "AOSP get_build_var HOST_OUT_EXECUTABLES failed"
    AOSP_HOST_OUT="$(aosp_with_nounset_disabled get_build_var HOST_OUT)" || die "AOSP get_build_var HOST_OUT failed"
    AAPT2_PATH="${AOSP_HOST_OUT_EXECUTABLES}/aapt2"
    APKSIGNER_PATH="${AOSP_HOST_OUT_EXECUTABLES}/apksigner"
    APKSIGNER_JAR="${AOSP_HOST_OUT}/framework/apksigner.jar"
fi
[[ -x "$AAPT2_PATH" ]] || die "AOSP aapt2 is required for MeoMeo APK resource validation: ${AAPT2_PATH}"
[[ -x "$APKSIGNER_PATH" ]] || die "AOSP apksigner is required for MeoMeo APK resource validation: ${APKSIGNER_PATH}"
IDMAP2_PATH="${AOSP_HOST_OUT_EXECUTABLES}/idmap2"
[[ -x "$IDMAP2_PATH" ]] || die "AOSP idmap2 is required for MeoMeo wallpaper RRO proof: ${IDMAP2_PATH}"

PLATFORM_CERT_PATH="${AOSP_ROOT}/build/make/target/product/security/platform.x509.pem"
[[ -f "$PLATFORM_CERT_PATH" && ! -L "$PLATFORM_CERT_PATH" ]] || die "AOSP platform certificate is required for MeoMeo APK signer validation: ${PLATFORM_CERT_PATH}"
command -v openssl >/dev/null 2>&1 || die "openssl is required to bind MeoMeo APKs to the AOSP platform certificate"
PLATFORM_CERT_SHA256="$(openssl x509 -in "$PLATFORM_CERT_PATH" -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
[[ "$PLATFORM_CERT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not derive the AOSP platform certificate SHA-256 digest"

PRODUCT_OUT_RAW="$(aosp_with_nounset_disabled get_build_var PRODUCT_OUT)" || die "AOSP get_build_var PRODUCT_OUT failed"
TARGET_PRODUCT="$(aosp_with_nounset_disabled get_build_var TARGET_PRODUCT)" || die "AOSP get_build_var TARGET_PRODUCT failed"
TARGET_DEVICE="$(aosp_with_nounset_disabled get_build_var TARGET_DEVICE)" || die "AOSP get_build_var TARGET_DEVICE failed"
[[ "$TARGET_PRODUCT" == "meomeo_arm64" ]] || die "AOSP selected unexpected product: ${TARGET_PRODUCT}"
[[ "$TARGET_DEVICE" == "emu64a" ]] || die "AOSP selected unexpected device for meomeo_arm64: ${TARGET_DEVICE}"
PRODUCT_OUT="$(normalize_product_out "$PRODUCT_OUT_RAW" "$AOSP_ROOT" "$TARGET_DEVICE")" || die "AOSP exposed an invalid product output path: ${PRODUCT_OUT_RAW}"

run_sepolicy_neverallows

# `droid` is the official aggregate target: it requests the product's system,
# vendor, product, userdata, ramdisk, boot and verified-boot outputs together.
# `emu_img_zip` is the pinned goldfish packaging rule. It emits the canonical
# emulator package and its complete boot-input directory, including files that
# are not represented by the five raw images. Parallelism stays bounded by
# --jobs.
BUILD_GOALS=(
    droid
    emu_img_zip
    # Keep the native RenderEngine blur tests in the same bounded Soong graph
    # as the guest image. The binary is retained outside the product export
    # for the host GPU QA harness and is never installed into the guest.
    librenderengine_test
)

log "building ${TARGET_PRODUCT}/${TARGET_DEVICE} with ${JOBS} jobs"
if ! aosp_with_nounset_disabled m -j"$JOBS" "${BUILD_GOALS[@]}"; then
    die "AOSP guest build failed"
fi

[[ -d "$PRODUCT_OUT" ]] || die "build returned without creating product output directory: ${PRODUCT_OUT}"

# Preserve the exact source-patch decision beside the image artifacts.  The
# package boundary verifies this export against the checkout receipt and the
# source inventory before it can be relocated into a managed package.
SYSTEM_APPS_UI_PATCH_EXPORT="${PRODUCT_OUT}/${SYSTEM_APPS_UI_PATCH_REPORT_NAME}"
[[ ! -L "$SYSTEM_APPS_UI_PATCH_EXPORT" ]] || die "refusing a symlink at the stock app UI patch export path: ${SYSTEM_APPS_UI_PATCH_EXPORT}"
cp -- "$SYSTEM_APPS_UI_PATCH_REPORT" "$SYSTEM_APPS_UI_PATCH_EXPORT"
SYSTEM_APPS_UI_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEM_APPS_UI_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEM_APPS_UI_PATCH_EXPORT_SHA256" == "$SYSTEM_APPS_UI_PATCH_REPORT_SHA256" ]] || die "stock app UI patch export receipt does not match the checkout receipt"

# Preserve the preimage/overlay decision in the product export so the package
# boundary can bind the compiled image to the exact native app modernization
# check that produced it.
SYSTEM_APPS_MODERNIZATION_EXPORT="${PRODUCT_OUT}/${SYSTEM_APPS_MODERNIZATION_REPORT_NAME}"
[[ ! -L "$SYSTEM_APPS_MODERNIZATION_EXPORT" ]] || die "refusing a symlink at the stock app modernization export path: ${SYSTEM_APPS_MODERNIZATION_EXPORT}"
cp -- "$SYSTEM_APPS_MODERNIZATION_REPORT" "$SYSTEM_APPS_MODERNIZATION_EXPORT"
SYSTEM_APPS_MODERNIZATION_EXPORT_SHA256="$(sha256sum "$SYSTEM_APPS_MODERNIZATION_EXPORT" | awk '{print $1}')"
[[ "$SYSTEM_APPS_MODERNIZATION_EXPORT_SHA256" == "$SYSTEM_APPS_MODERNIZATION_REPORT_SHA256" ]] || die "stock app modernization export receipt does not match the checkout receipt"

# Keep the exact source-patch receipt beside the exported product evidence.
# The raw receipt remains in the checkout and is still hashed below; this
# product copy makes the patch decision survive the bounded guest export.
SAFETY_CENTER_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-safety-center-patch.json"
[[ -f "$SAFETY_CENTER_PATCH_REPORT" && ! -L "$SAFETY_CENTER_PATCH_REPORT" ]] || die "Safety Center patch receipt is missing or a symlink: ${SAFETY_CENTER_PATCH_REPORT}"
[[ ! -L "$SAFETY_CENTER_PATCH_EXPORT" ]] || die "refusing a symlink at the Safety Center patch export path: ${SAFETY_CENTER_PATCH_EXPORT}"
cp -- "$SAFETY_CENTER_PATCH_REPORT" "$SAFETY_CENTER_PATCH_EXPORT"
SAFETY_CENTER_PATCH_EXPORT_SHA256="$(sha256sum "$SAFETY_CENTER_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SAFETY_CENTER_PATCH_EXPORT_SHA256" == "$SAFETY_CENTER_PATCH_REPORT_SHA256" ]] || die "Safety Center patch export receipt does not match the checkout receipt"

VOLUME_PANEL_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-volume-panel-patch.json"
[[ -f "$VOLUME_PANEL_PATCH_REPORT" && ! -L "$VOLUME_PANEL_PATCH_REPORT" ]] || die "Volume Panel patch receipt is missing or a symlink: ${VOLUME_PANEL_PATCH_REPORT}"
[[ ! -L "$VOLUME_PANEL_PATCH_EXPORT" ]] || die "refusing a symlink at the Volume Panel patch export path: ${VOLUME_PANEL_PATCH_EXPORT}"
cp -- "$VOLUME_PANEL_PATCH_REPORT" "$VOLUME_PANEL_PATCH_EXPORT"
VOLUME_PANEL_PATCH_EXPORT_SHA256="$(sha256sum "$VOLUME_PANEL_PATCH_EXPORT" | awk '{print $1}')"
[[ "$VOLUME_PANEL_PATCH_EXPORT_SHA256" == "$VOLUME_PANEL_PATCH_REPORT_SHA256" ]] || die "Volume Panel patch export receipt does not match the checkout receipt"

PERMISSION_DIALOG_PATCH_EXPORT="${PRODUCT_OUT}/${PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME}"
[[ -f "$PERMISSION_DIALOG_PATCH_REPORT" && ! -L "$PERMISSION_DIALOG_PATCH_REPORT" ]] || die "Permission dialog patch receipt is missing or a symlink: ${PERMISSION_DIALOG_PATCH_REPORT}"
[[ ! -L "$PERMISSION_DIALOG_PATCH_EXPORT" ]] || die "refusing a symlink at the Permission dialog patch export path: ${PERMISSION_DIALOG_PATCH_EXPORT}"
cp -- "$PERMISSION_DIALOG_PATCH_REPORT" "$PERMISSION_DIALOG_PATCH_EXPORT"
PERMISSION_DIALOG_PATCH_EXPORT_SHA256="$(sha256sum "$PERMISSION_DIALOG_PATCH_EXPORT" | awk '{print $1}')"
[[ "$PERMISSION_DIALOG_PATCH_EXPORT_SHA256" == "$PERMISSION_DIALOG_PATCH_REPORT_SHA256" ]] || die "Permission dialog patch export receipt does not match the checkout receipt"

QUICKSTEP_NAVIGATION_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-quickstep-hidden-navigation-patch.json"
[[ -f "$QUICKSTEP_NAVIGATION_PATCH_REPORT" && ! -L "$QUICKSTEP_NAVIGATION_PATCH_REPORT" ]] || die "Quickstep navigation patch receipt is missing or a symlink: ${QUICKSTEP_NAVIGATION_PATCH_REPORT}"
[[ ! -L "$QUICKSTEP_NAVIGATION_PATCH_EXPORT" ]] || die "refusing a symlink at the Quickstep navigation patch export path: ${QUICKSTEP_NAVIGATION_PATCH_EXPORT}"
cp -- "$QUICKSTEP_NAVIGATION_PATCH_REPORT" "$QUICKSTEP_NAVIGATION_PATCH_EXPORT"
QUICKSTEP_NAVIGATION_PATCH_EXPORT_SHA256="$(sha256sum "$QUICKSTEP_NAVIGATION_PATCH_EXPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_NAVIGATION_PATCH_EXPORT_SHA256" == "$QUICKSTEP_NAVIGATION_PATCH_REPORT_SHA256" ]] || die "Quickstep navigation patch export receipt does not match the checkout receipt"

QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT="$PRODUCT_OUT/$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_NAME"
[[ -f "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" && ! -L "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" ]] || die "Quickstep modern Recents patch receipt is missing or a symlink: $QUICKSTEP_MODERN_RECENTS_PATCH_REPORT"
[[ ! -L "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT" ]] || die "refusing a symlink at the Quickstep modern Recents patch export path: $QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT"
cp -- "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT"
QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT_SHA256" == "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256" ]] || die "Quickstep modern Recents patch export receipt does not match the checkout receipt"
SYSTEMUI_COMPACT_QS_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-systemui-compact-qs-patch.json"
[[ -f "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" ]] || die "SystemUI compact QS patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_QS_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI compact QS patch export path: ${SYSTEMUI_COMPACT_QS_PATCH_EXPORT}"
cp -- "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT"
SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256" == "$SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256" ]] || die "SystemUI compact QS patch export receipt does not match the checkout receipt"

SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-systemui-statusbar-battery-patch.json"
[[ -f "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT" && ! -L "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT" ]] || die "SystemUI status-bar battery patch receipt is missing or symlinked: ${SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI status-bar battery patch export path: ${SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT}"
cp -- "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT" "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT_SHA256" == "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_SHA256" ]] || die "SystemUI status-bar battery patch export receipt does not match the checkout receipt"

SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-systemui-compact-notification-width-patch.json"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT" ]] || die "SystemUI compact notification-width patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI compact notification-width patch export path: ${SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT}"
cp -- "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT" "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT_SHA256" == "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_SHA256" ]] || die "SystemUI compact notification-width patch export receipt does not match the checkout receipt"

SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-systemui-compact-notification-scroll-patch.json"
[[ -f "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT" ]] || die "SystemUI compact notification-scroll patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI compact notification-scroll patch export path: ${SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT}"
cp -- "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT" "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT_SHA256" == "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_SHA256" ]] || die "SystemUI compact notification-scroll patch export receipt does not match the checkout receipt"

SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT="${PRODUCT_OUT}/${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_NAME}"
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" ]] || die "SystemUI continuous-corners patch receipt is missing or symlinked: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI continuous-corners patch export path: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT}"
cp -- "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_SHA256" ]] || die "SystemUI continuous-corners patch export receipt does not match the checkout receipt"

if [[ -n "${GFXSTREAM_BIND_SYNC_REPORT:-}" ]]; then
    GFXSTREAM_BIND_SYNC_EXPORT="${PRODUCT_OUT}/meomeoplayer-gfxstream-bind-sync-patch.json"
    [[ -f "$GFXSTREAM_BIND_SYNC_REPORT" && ! -L "$GFXSTREAM_BIND_SYNC_REPORT" ]] || die "gfxstream ColorBuffer patch receipt is missing or a symlink: ${GFXSTREAM_BIND_SYNC_REPORT}"
    [[ ! -L "$GFXSTREAM_BIND_SYNC_EXPORT" ]] || die "refusing a symlink at the gfxstream ColorBuffer patch export path: ${GFXSTREAM_BIND_SYNC_EXPORT}"
    cp -- "$GFXSTREAM_BIND_SYNC_REPORT" "$GFXSTREAM_BIND_SYNC_EXPORT"
    GFXSTREAM_BIND_SYNC_EXPORT_SHA256="$(sha256sum "$GFXSTREAM_BIND_SYNC_EXPORT" | awk '{print $1}')"
    [[ "$GFXSTREAM_BIND_SYNC_EXPORT_SHA256" == "$GFXSTREAM_BIND_SYNC_REPORT_SHA256" ]] || die "gfxstream ColorBuffer patch export receipt does not match the checkout receipt"
fi

GFXSTREAM_PROCESS_METADATA_EXPORT="${PRODUCT_OUT}/meomeoplayer-gfxstream-process-metadata-patch.json"
[[ -f "$GFXSTREAM_PROCESS_METADATA_REPORT" && ! -L "$GFXSTREAM_PROCESS_METADATA_REPORT" ]] || die "gfxstream process metadata patch receipt is missing or a symlink: ${GFXSTREAM_PROCESS_METADATA_REPORT}"
[[ ! -L "$GFXSTREAM_PROCESS_METADATA_EXPORT" ]] || die "refusing a symlink at the gfxstream process metadata patch export path: ${GFXSTREAM_PROCESS_METADATA_EXPORT}"
cp -- "$GFXSTREAM_PROCESS_METADATA_REPORT" "$GFXSTREAM_PROCESS_METADATA_EXPORT"
GFXSTREAM_PROCESS_METADATA_EXPORT_SHA256="$(sha256sum "$GFXSTREAM_PROCESS_METADATA_EXPORT" | awk '{print $1}')"
RENDERENGINE_CONTEXT_PRIORITY_EXPORT="$PRODUCT_OUT/meomeoplayer-renderengine-context-priority-cache-patch.json"
[[ -f "$RENDERENGINE_CONTEXT_PRIORITY_REPORT" && ! -L "$RENDERENGINE_CONTEXT_PRIORITY_REPORT" ]] || die "RenderEngine context-priority patch receipt is missing or symlinked: $RENDERENGINE_CONTEXT_PRIORITY_REPORT"
[[ ! -L "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT" ]] || die "refusing a symlink at the RenderEngine context-priority patch export path: $RENDERENGINE_CONTEXT_PRIORITY_EXPORT"
cp -- "$RENDERENGINE_CONTEXT_PRIORITY_REPORT" "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT"
RENDERENGINE_CONTEXT_PRIORITY_EXPORT_SHA256="$(sha256sum "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT" | awk '{print $1}')"
[[ "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT_SHA256" == "$RENDERENGINE_CONTEXT_PRIORITY_REPORT_SHA256" ]] || die "RenderEngine context-priority patch export receipt does not match the checkout receipt"
[[ "$GFXSTREAM_PROCESS_METADATA_EXPORT_SHA256" == "$GFXSTREAM_PROCESS_METADATA_REPORT_SHA256" ]] || die "gfxstream process metadata patch export receipt does not match the checkout receipt"

FRAMEWORK_RES_APK="${PRODUCT_OUT}/system/framework/framework-res.apk"
# DEVICE_PACKAGE_OVERLAYS is enforced as a Runtime Resource Overlay on this
# product.  The base framework-res.apk intentionally retains AOSP resources;
# the generated vendor RRO is the compiled owner of the MeoMeo wallpaper.
FRAMEWORK_RES_OVERLAY_APK="${PRODUCT_OUT}/vendor/overlay/framework-res__${TARGET_PRODUCT}__auto_generated_rro_vendor.apk"
[[ -f "$FRAMEWORK_RES_OVERLAY_APK" && ! -L "$FRAMEWORK_RES_OVERLAY_APK" ]] || die "generated framework wallpaper RRO is missing: ${FRAMEWORK_RES_OVERLAY_APK}"
WALLPAPER_RESOURCE_PROOF="${PRODUCT_OUT}/meomeoplayer-wallpaper-resources.json"
log "validating compiled framework default wallpaper resources"
python3 "${REPO_ROOT}/Scripts/validate-default-wallpaper.py" \
    --overlay-root "$OVERLAY_SRC" \
    --framework-res "$FRAMEWORK_RES_APK" \
    --compiled-overlay "$FRAMEWORK_RES_OVERLAY_APK" \
    --aapt2 "$AAPT2_PATH" \
    --idmap2 "$IDMAP2_PATH" \
    --output "$WALLPAPER_RESOURCE_PROOF" \
    >/dev/null
[[ -s "$WALLPAPER_RESOURCE_PROOF" ]] || die "wallpaper resource validator returned without a proof: ${WALLPAPER_RESOURCE_PROOF}"
WALLPAPER_RESOURCE_PROOF_SHA256="$(sha256sum "$WALLPAPER_RESOURCE_PROOF" | awk '{print $1}')"
[[ "$WALLPAPER_RESOURCE_PROOF_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the wallpaper resource proof"

# A product-specific android_app is allowed to compile successfully while its
# resources are absent from the installed APK if the Soong module points at a
# different resource root.  Locate only final partition install paths and
# validate those APKs after the aggregate image build.  Intermediate APKs and
# source-tree copies are deliberately excluded from this gate.
find_installed_apk() {
    local module_name="$1"
    local expected_relative="${2:-}"
    local expected_name="${module_name}.apk"
    local candidate relative
    local -a matches=()
    while IFS= read -r -d '' candidate; do
        [[ -L "$candidate" ]] && continue
        relative="${candidate#"$PRODUCT_OUT"/}"
        if [[ -n "$expected_relative" && "$relative" != "$expected_relative" ]]; then
            continue
        fi
        case "$relative" in
            product/app/${module_name}/${expected_name}|\
            product/priv-app/${module_name}/${expected_name}|\
            system/app/${module_name}/${expected_name}|\
            system/priv-app/${module_name}/${expected_name}|\
            system_ext/app/${module_name}/${expected_name}|\
            system_ext/priv-app/${module_name}/${expected_name}|\
            vendor/app/${module_name}/${expected_name}|\
            vendor/priv-app/${module_name}/${expected_name})
                matches+=("$candidate")
                ;;
        esac
    done < <(find "$PRODUCT_OUT" -type f -name "$expected_name" -print0)
    if ((${#matches[@]} != 1)); then
        die "expected exactly one final installed ${module_name} APK under PRODUCT_OUT; found ${#matches[@]} (${matches[*]-none})"
    fi
    printf '%s\n' "${matches[0]}"
}

HOME_APK_PATH="$(find_installed_apk MeoMeoHome "$GUEST_HOME_EXPECTED_INSTALL_RELATIVE")"
ROOT_APK_PATH="$(find_installed_apk MeoMeoRoot)"
BROWSER_APK_PATH="$(find_installed_apk MeoMeoBrowser "$GUEST_BROWSER_EXPECTED_INSTALL_RELATIVE")"
APP_RESOURCE_PROOF="${PRODUCT_OUT}/meomeoplayer-app-resources.json"
log "validating compiled MeoMeoHome/MeoMeoBrowser/MeoMeoRoot APK resources and platform signer"
python3 "${REPO_ROOT}/Scripts/validate-meomeo-app-resources.py" \
    --home-apk "$HOME_APK_PATH" \
    --root-apk "$ROOT_APK_PATH" \
    --browser-apk "$BROWSER_APK_PATH" \
    --home-manifest "${GUEST_HOME_SRC}/AndroidManifest.xml" \
    --root-manifest "${ROOT_MANAGER_SRC}/AndroidManifest.xml" \
    --browser-manifest "${GUEST_BROWSER_SRC}/AndroidManifest.xml" \
    --aapt2 "$AAPT2_PATH" \
    --apksigner "$APKSIGNER_PATH" \
    --expected-platform-cert-sha256 "$PLATFORM_CERT_SHA256" \
    --output "$APP_RESOURCE_PROOF" \
    >/dev/null
[[ -s "$APP_RESOURCE_PROOF" ]] || die "APK resource validator returned without a proof: ${APP_RESOURCE_PROOF}"
python3 - "$APP_RESOURCE_PROOF" "$GUEST_HOME_EXPECTED_VERSION_CODE" "$GUEST_HOME_EXPECTED_VERSION_NAME" "$GUEST_HOME_EXPECTED_INSTALL_RELATIVE" "$PRODUCT_OUT" <<'PY' || die "compiled MeoMeoHome did not satisfy the explicit privileged HOME version/path contract"
import json
from pathlib import Path
import sys

proof_path = Path(sys.argv[1])
expected_version_code = int(sys.argv[2])
expected_version_name = sys.argv[3]
expected_install_relative = sys.argv[4]
product_out = Path(sys.argv[5]).resolve()
try:
    proof = json.loads(proof_path.read_text(encoding="utf-8"))
    home = proof["apps"]["home"]
    actual_path = Path(home["apk_path"]).resolve()
    actual_relative = actual_path.relative_to(product_out).as_posix()
except (OSError, ValueError, KeyError, TypeError) as exc:
    raise SystemExit(f"malformed MeoMeoHome resource proof: {exc}")

if home.get("version_code") != expected_version_code or home.get("version_name") != expected_version_name:
    raise SystemExit(
        "MeoMeoHome version mismatch: "
        f"expected {expected_version_code}/{expected_version_name}, "
        f"got {home.get('version_code')}/{home.get('version_name')}"
    )
if actual_relative != expected_install_relative:
    raise SystemExit(
        "MeoMeoHome install path mismatch: "
        f"expected {expected_install_relative}, got {actual_relative}"
    )
source_home = proof.get("source_contracts", {}).get("home", {})
if source_home.get("version_code") != expected_version_code or source_home.get("version_name") != expected_version_name:
    raise SystemExit(
        "MeoMeoHome source manifest version mismatch: "
        f"expected {expected_version_code}/{expected_version_name}, "
        f"got {source_home.get('version_code')}/{source_home.get('version_name')}"
    )
print(
    f"MeoMeoHome contract={expected_version_code}/{expected_version_name} "
    f"install={actual_relative}"
)
PY

python3 - "$APP_RESOURCE_PROOF" "$GUEST_BROWSER_EXPECTED_VERSION_CODE" "$GUEST_BROWSER_EXPECTED_VERSION_NAME" "$GUEST_BROWSER_EXPECTED_INSTALL_RELATIVE" "$PRODUCT_OUT" <<'PY' || die "compiled MeoMeoBrowser did not satisfy the explicit product browser version/path contract"
import json
from pathlib import Path
import sys

proof_path = Path(sys.argv[1])
expected_version_code = int(sys.argv[2])
expected_version_name = sys.argv[3]
expected_install_relative = sys.argv[4]
product_out = Path(sys.argv[5]).resolve()
try:
    proof = json.loads(proof_path.read_text(encoding="utf-8"))
    browser = proof["apps"]["browser"]
    actual_path = Path(browser["apk_path"]).resolve()
    actual_relative = actual_path.relative_to(product_out).as_posix()
except (OSError, ValueError, KeyError, TypeError) as exc:
    raise SystemExit(f"malformed MeoMeoBrowser resource proof: {exc}")

if browser.get("version_code") != expected_version_code or browser.get("version_name") != expected_version_name:
    raise SystemExit(
        "MeoMeoBrowser version mismatch: "
        f"expected {expected_version_code}/{expected_version_name}, "
        f"got {browser.get('version_code')}/{browser.get('version_name')}"
    )
if actual_relative != expected_install_relative:
    raise SystemExit(
        "MeoMeoBrowser install path mismatch: "
        f"expected {expected_install_relative}, got {actual_relative}"
    )
source_browser = proof.get("source_contracts", {}).get("browser", {})
if source_browser.get("version_code") != expected_version_code or source_browser.get("version_name") != expected_version_name:
    raise SystemExit(
        "MeoMeoBrowser source manifest version mismatch: "
        f"expected {expected_version_code}/{expected_version_name}, "
        f"got {source_browser.get('version_code')}/{source_browser.get('version_name')}"
    )
print(
    f"MeoMeoBrowser contract={expected_version_code}/{expected_version_name} "
    f"install={actual_relative}"
)
PY

EMULATOR_PACKAGE_ZIP="${PRODUCT_OUT}/sdk-repo-linux-system-images.zip"
EMULATOR_PACKAGE_DIR="${PRODUCT_OUT}/emulator"
EMULATOR_PACKAGE_ABI_DIR="${EMULATOR_PACKAGE_DIR}/arm64-v8a"
[[ -f "$EMULATOR_PACKAGE_ZIP" ]] || die "emu_img_zip completed without ${EMULATOR_PACKAGE_ZIP}"
[[ -d "$EMULATOR_PACKAGE_ABI_DIR" ]] || die "emu_img_zip completed without ${EMULATOR_PACKAGE_ABI_DIR}"
for emulator_input in \
    NOTICE.txt \
    source.properties \
    build.prop \
    VerifiedBootParams.textproto \
    advancedFeatures.ini \
    kernel-ranchu \
    kernel_cmdline.txt \
    encryptionkey.img \
    system.img \
    ramdisk.img \
    vendor.img; do
    [[ -f "${EMULATOR_PACKAGE_ABI_DIR}/${emulator_input}" ]] || die "emu_img_zip is missing emulator/${emulator_input}"
done
[[ -d "${EMULATOR_PACKAGE_ABI_DIR}/data" ]] || die "emu_img_zip is missing emulator/data"

PROVENANCE_FILE="${PRODUCT_OUT}/meomeoplayer-provenance.txt"
MANIFEST_LOCK="${PRODUCT_OUT}/meomeoplayer-manifest.lock.xml"
ARTIFACT_HASHES="${PRODUCT_OUT}/meomeoplayer-artifacts.sha256"
OVERLAY_HASHES="${PRODUCT_OUT}/meomeoplayer-source.sha256"
EMULATOR_INPUT_HASHES="${PRODUCT_OUT}/meomeoplayer-emulator-inputs.sha256"
SAFETY_CENTER_CONFIG_PATH="${AOSP_ROOT}/packages/modules/Permission/SafetyCenter/Resources/res/raw-v36/safety_center_config.xml"
SAFETY_CENTER_STRINGS_PATH="${AOSP_ROOT}/packages/modules/Permission/SafetyCenter/Resources/res/values-v36/strings.xml"
[[ -f "$SAFETY_CENTER_CONFIG_PATH" && ! -L "$SAFETY_CENTER_CONFIG_PATH" ]] || die "patched Safety Center config is missing: ${SAFETY_CENTER_CONFIG_PATH}"
[[ -f "$SAFETY_CENTER_STRINGS_PATH" && ! -L "$SAFETY_CENTER_STRINGS_PATH" ]] || die "patched Safety Center strings are missing: ${SAFETY_CENTER_STRINGS_PATH}"
SAFETY_CENTER_CONFIG_SHA256="$(sha256sum "$SAFETY_CENTER_CONFIG_PATH" | awk '{print $1}')"
SAFETY_CENTER_STRINGS_SHA256="$(sha256sum "$SAFETY_CENTER_STRINGS_PATH" | awk '{print $1}')"
[[ "$SAFETY_CENTER_CONFIG_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash patched Safety Center config"
[[ "$SAFETY_CENTER_STRINGS_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash patched Safety Center strings"
PERMISSION_DIALOG_STYLES_PATH="${AOSP_ROOT}/${PERMISSION_DIALOG_STYLES_RELATIVE}"
[[ -f "$PERMISSION_DIALOG_STYLES_PATH" && ! -L "$PERMISSION_DIALOG_STYLES_PATH" ]] || die "patched Permission dialog styles are missing: ${PERMISSION_DIALOG_STYLES_PATH}"
PERMISSION_DIALOG_STYLES_SHA256="$(sha256sum "$PERMISSION_DIALOG_STYLES_PATH" | awk '{print $1}')"
[[ "$PERMISSION_DIALOG_STYLES_SHA256" == "$PERMISSION_DIALOG_STYLES_EXPECTED_SHA256" ]] || die "patched Permission dialog styles hash changed: ${PERMISSION_DIALOG_STYLES_SHA256}"

repo manifest -r -o "$MANIFEST_LOCK"

hash_tree() {
    local tree="$1"
    find "$tree" -type f -print0 \
        | sort -z \
        | xargs -0 sha256sum \
        | sha256sum \
        | awk '{ print $1 }'
}

{
    printf 'overlay %s  %s\n' "$(hash_tree "$OVERLAY_SRC")" "$OVERLAY_SRC"
    printf 'guest-home %s  %s\n' "$(hash_tree "$GUEST_HOME_SRC")" "$GUEST_HOME_SRC"
    printf 'guest-ui %s  %s\n' "$(hash_tree "$GUEST_UI_SRC")" "$GUEST_UI_SRC"
    printf 'guest-browser %s  %s\n' "$(hash_tree "$GUEST_BROWSER_SRC")" "$GUEST_BROWSER_SRC"
    printf 'guest-root %s  %s\n' "$(hash_tree "$GUEST_ROOT_SRC")" "$GUEST_ROOT_SRC"
    printf 'system-apps-ui-patches-script %s  %s\n' "$SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256" "$SYSTEM_APPS_UI_PATCH_SCRIPT"
    printf 'system-apps-ui-patches-provenance %s  %s\n' "$SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256" "$SYSTEM_APPS_UI_PATCH_PROVENANCE"
    printf 'system-apps-ui-patches-deskclock %s  %s\n' "$SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256" "$SYSTEM_APPS_UI_PATCH_DESKCLOCK"
    printf 'system-apps-ui-patches-documentsui %s  %s\n' "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256" "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI"
    printf 'system-apps-ui-patches-report %s  %s\n' "$SYSTEM_APPS_UI_PATCH_REPORT_SHA256" "$SYSTEM_APPS_UI_PATCH_REPORT"
    printf 'system-apps-ui-patches-report-export %s  %s\n' "$SYSTEM_APPS_UI_PATCH_EXPORT_SHA256" "$SYSTEM_APPS_UI_PATCH_EXPORT"
    printf 'system-apps-modernization-script %s  %s\n' "$SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256" "$SYSTEM_APPS_MODERNIZATION_SCRIPT"
    printf 'system-apps-modernization-provenance %s  %s\n' "$SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256" "$SYSTEM_APPS_MODERNIZATION_PROVENANCE"
    printf 'system-apps-modernization-report %s  %s\n' "$SYSTEM_APPS_MODERNIZATION_REPORT_SHA256" "$SYSTEM_APPS_MODERNIZATION_REPORT"
    printf 'system-apps-modernization-report-export %s  %s\n' "$SYSTEM_APPS_MODERNIZATION_EXPORT_SHA256" "$SYSTEM_APPS_MODERNIZATION_EXPORT"
    printf 'systemui %s  %s\n' "$(hash_tree "${REPO_ROOT}/GuestOS/systemui")" "${REPO_ROOT}/GuestOS/systemui"
    printf 'navigation %s  %s\n' "$(hash_tree "${REPO_ROOT}/GuestOS/navigation")" "${REPO_ROOT}/GuestOS/navigation"
    printf 'safety-center-patch-script %s  %s\n' "$SAFETY_CENTER_PATCH_SCRIPT_SHA256" "$SAFETY_CENTER_PATCH_SCRIPT"
    printf 'safety-center-patch-report %s  %s\n' "$SAFETY_CENTER_PATCH_REPORT_SHA256" "$SAFETY_CENTER_PATCH_REPORT"
    printf 'safety-center-patch-report-export %s  %s\n' "$SAFETY_CENTER_PATCH_EXPORT_SHA256" "$SAFETY_CENTER_PATCH_EXPORT"
    printf 'volume-panel-patch-script %s  %s\n' "$VOLUME_PANEL_PATCH_SCRIPT_SHA256" "$VOLUME_PANEL_PATCH_SCRIPT"
    printf 'volume-panel-patch-report %s  %s\n' "$VOLUME_PANEL_PATCH_REPORT_SHA256" "$VOLUME_PANEL_PATCH_REPORT"
    printf 'volume-panel-patch-report-export %s  %s\n' "$VOLUME_PANEL_PATCH_EXPORT_SHA256" "$VOLUME_PANEL_PATCH_EXPORT"
    printf 'permission-dialog-patch-script %s  %s\n' "$PERMISSION_DIALOG_PATCH_SCRIPT_SHA256" "$PERMISSION_DIALOG_PATCH_SCRIPT"
    printf 'permission-dialog-patch-report %s  %s\n' "$PERMISSION_DIALOG_PATCH_REPORT_SHA256" "$PERMISSION_DIALOG_PATCH_REPORT"
    printf 'permission-dialog-patch-report-export %s  %s\n' "$PERMISSION_DIALOG_PATCH_EXPORT_SHA256" "$PERMISSION_DIALOG_PATCH_EXPORT"
    printf 'quickstep-navigation-patch-script %s  %s\n' "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256" "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT"
    printf 'quickstep-navigation-patch %s  %s\n' "$QUICKSTEP_NAVIGATION_PATCH_SHA256" "$QUICKSTEP_NAVIGATION_PATCH"
    printf 'quickstep-navigation-patch-report %s  %s\n' "$QUICKSTEP_NAVIGATION_PATCH_REPORT_SHA256" "$QUICKSTEP_NAVIGATION_PATCH_REPORT"
    printf 'quickstep-navigation-patch-report-export %s  %s\n' "$QUICKSTEP_NAVIGATION_PATCH_EXPORT_SHA256" "$QUICKSTEP_NAVIGATION_PATCH_EXPORT"
    printf 'quickstep-modern-recents-patch-script %s  %s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256" "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT"
    printf 'quickstep-modern-recents-patch %s  %s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_SHA256" "$QUICKSTEP_MODERN_RECENTS_PATCH"
    printf 'quickstep-modern-recents-patch-report %s  %s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256" "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT"
    printf 'quickstep-modern-recents-patch-report-export %s  %s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT_SHA256" "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT"
    printf 'systemui-compact-qs-patch %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH"
    printf 'systemui-compact-qs-patch-script %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT"
    printf 'systemui-compact-qs-patch-report %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH_REPORT"
    printf 'systemui-compact-qs-patch-report-export %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT"
    printf 'systemui-statusbar-battery-patch %s  %s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256" "$SYSTEMUI_STATUSBAR_BATTERY_PATCH"
    printf 'systemui-statusbar-battery-patch-script %s  %s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256" "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT"
    printf 'systemui-statusbar-battery-patch-report %s  %s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_SHA256" "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT"
    printf 'systemui-statusbar-battery-patch-report-export %s  %s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT_SHA256" "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT"
    printf 'systemui-compact-notification-width-patch %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH"
    printf 'systemui-compact-notification-width-patch-script %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT"
    printf 'systemui-compact-notification-width-patch-report %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT"
    printf 'systemui-compact-notification-width-patch-report-export %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT"
    printf 'systemui-compact-notification-scroll-patch %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH"
    printf 'systemui-compact-notification-scroll-patch-script %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT"
    printf 'systemui-compact-notification-scroll-patch-report %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT"
    printf 'systemui-compact-notification-scroll-patch-report-export %s  %s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT_SHA256" "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT"
    printf 'systemui-continuous-corners-patch-script %s  %s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256" "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT"
    printf 'systemui-continuous-corners-patch %s  %s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256" "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH"
    printf 'systemui-continuous-corners-provenance %s  %s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256" "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE"
    printf 'systemui-continuous-corners-patch-report %s  %s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_SHA256" "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT"
    printf 'systemui-continuous-corners-patch-report-export %s  %s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT_SHA256" "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT"
    printf 'gfxstream-bind-sync-patch %s  %s\n' "$GFXSTREAM_BIND_SYNC_PATCH_SHA256" "$GFXSTREAM_BIND_SYNC_PATCH"
    printf 'gfxstream-bind-sync-report %s  %s\n' "$GFXSTREAM_BIND_SYNC_REPORT_SHA256" "$GFXSTREAM_BIND_SYNC_REPORT"
    printf 'gfxstream-bind-sync-report-export %s  %s\n' "$GFXSTREAM_BIND_SYNC_EXPORT_SHA256" "$GFXSTREAM_BIND_SYNC_EXPORT"
    printf 'gfxstream-process-metadata-patch-script %s  %s\n' "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256" "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT"
    printf 'gfxstream-process-metadata-patch %s  %s\n' "$GFXSTREAM_PROCESS_METADATA_PATCH_SHA256" "$GFXSTREAM_PROCESS_METADATA_PATCH"
    printf 'gfxstream-process-metadata-report %s  %s\n' "$GFXSTREAM_PROCESS_METADATA_REPORT_SHA256" "$GFXSTREAM_PROCESS_METADATA_REPORT"
    printf 'gfxstream-process-metadata-report-export %s  %s\n' "$GFXSTREAM_PROCESS_METADATA_EXPORT_SHA256" "$GFXSTREAM_PROCESS_METADATA_EXPORT"
    printf 'renderengine-context-priority-patch-script %s  %s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256" "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT"
    printf 'renderengine-context-priority-patch %s  %s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256" "$RENDERENGINE_CONTEXT_PRIORITY_PATCH"
    printf 'renderengine-context-priority-provenance %s  %s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256" "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE"
    printf 'renderengine-context-priority-report %s  %s\n' "$RENDERENGINE_CONTEXT_PRIORITY_REPORT_SHA256" "$RENDERENGINE_CONTEXT_PRIORITY_REPORT"
    printf 'renderengine-context-priority-report-export %s  %s\n' "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT_SHA256" "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT"
    printf 'safety-center-config %s  %s\n' "$SAFETY_CENTER_CONFIG_SHA256" "${SAFETY_CENTER_CONFIG_PATH#"$AOSP_ROOT"/}"
    printf 'safety-center-strings %s  %s\n' "$SAFETY_CENTER_STRINGS_SHA256" "${SAFETY_CENTER_STRINGS_PATH#"$AOSP_ROOT"/}"
    printf 'permission-dialog-styles %s  %s\n' "$PERMISSION_DIALOG_STYLES_SHA256" "${PERMISSION_DIALOG_STYLES_PATH#"$AOSP_ROOT"/}"
    printf 'goldfish-emu-img-zip-base %s  %s\n' "$GOLDFISH_EMU_IMG_ZIP_BASE_SHA256" "device/generic/goldfish/${GOLDFISH_EMU_IMG_ZIP_RELATIVE}@HEAD"
    printf 'goldfish-emu-img-zip-patched %s  %s\n' "$GOLDFISH_EMU_IMG_ZIP_PATCHED_SHA256" "device/generic/goldfish/${GOLDFISH_EMU_IMG_ZIP_RELATIVE}"
    printf 'goldfish-emu-img-zip-patch %s  %s\n' "$GOLDFISH_EMU_IMG_ZIP_PATCH_SHA256" "device/generic/goldfish/${GOLDFISH_EMU_IMG_ZIP_RELATIVE}.meomeoplayer.patch"
} > "$OVERLAY_HASHES"

(cd "$EMULATOR_PACKAGE_DIR" && find . -type f -print0 | sort -z | while IFS= read -r -d '' emulator_file; do
    sha256sum "$emulator_file"
done) > "$EMULATOR_INPUT_HASHES"
[[ -s "$EMULATOR_INPUT_HASHES" ]] || die "emu_img_zip produced no hashable emulator boot inputs"

: > "$ARTIFACT_HASHES"
for artifact in \
    meomeoplayer-system-apps-ui-patches.json \
    meomeoplayer-system-apps-modernization.json \
    meomeoplayer-safety-center-patch.json \
    meomeoplayer-volume-panel-patch.json \
    meomeoplayer-permission-dialog-patch.json \
    meomeoplayer-quickstep-hidden-navigation-patch.json \
    meomeoplayer-quickstep-modern-recents-patch.json \
    meomeoplayer-systemui-compact-qs-patch.json \
    meomeoplayer-systemui-statusbar-battery-patch.json \
    meomeoplayer-systemui-compact-notification-width-patch.json \
    meomeoplayer-systemui-compact-notification-scroll-patch.json \
    meomeoplayer-systemui-continuous-corners-patch.json \
    meomeoplayer-gfxstream-bind-sync-patch.json \
    meomeoplayer-gfxstream-process-metadata-patch.json \
    meomeoplayer-renderengine-context-priority-cache-patch.json \
    boot.img \
    ramdisk.img \
    system.img \
    vendor.img \
    product.img \
    userdata.img \
    super.img \
    vbmeta.img \
    kernel-ranchu \
    ramdisk-qemu.img \
    system-qemu.img \
    vendor-qemu.img \
    sdk-repo-linux-system-images.zip; do
    if [[ -f "${PRODUCT_OUT}/${artifact}" ]]; then
        sha256sum "${PRODUCT_OUT}/${artifact}" >> "$ARTIFACT_HASHES"
    fi
done

[[ -s "$ARTIFACT_HASHES" ]] || die "build completed but no expected image artifact was found in ${PRODUCT_OUT}"
APP_RESOURCE_PROOF_SHA256="$(sha256sum "$APP_RESOURCE_PROOF" | awk '{print $1}')"
[[ "$APP_RESOURCE_PROOF_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the MeoMeo APK resource proof"

{
    printf 'status=BUILT_NOT_BOOT_VERIFIED\n'
    printf 'source_manifest=%s\n' "$AOSP_MANIFEST_URL"
    printf 'source_tag=%s\n' "$AOSP_TAG"
    printf 'manifest_commit=%s\n' "$AOSP_MANIFEST_COMMIT_SHA"
    printf 'goldfish_commit=%s\n' "$AOSP_GOLDFISH_COMMIT_SHA"
    printf 'goldfish_emu_img_zip_path=device/generic/goldfish/%s\n' "$GOLDFISH_EMU_IMG_ZIP_RELATIVE"
    printf 'goldfish_emu_img_zip_base_sha256=%s\n' "$GOLDFISH_EMU_IMG_ZIP_BASE_SHA256"
    printf 'goldfish_emu_img_zip_patched_sha256=%s\n' "$GOLDFISH_EMU_IMG_ZIP_PATCHED_SHA256"
    printf 'goldfish_emu_img_zip_patch_sha256=%s\n' "$GOLDFISH_EMU_IMG_ZIP_PATCH_SHA256"
    printf 'goldfish_emu_img_zip_patch_applied=%s\n' "$GOLDFISH_EMU_IMG_ZIP_PATCH_APPLIED"
    printf 'system_apps_ui_patches_script=%s\n' "$SYSTEM_APPS_UI_PATCH_SCRIPT"
    printf 'system_apps_ui_patches_script_sha256=%s\n' "$SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256"
    printf 'system_apps_ui_patches_provenance=%s\n' "$SYSTEM_APPS_UI_PATCH_PROVENANCE"
    printf 'system_apps_ui_patches_provenance_sha256=%s\n' "$SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256"
    printf 'system_apps_ui_patches_deskclock=%s\n' "$SYSTEM_APPS_UI_PATCH_DESKCLOCK"
    printf 'system_apps_ui_patches_deskclock_sha256=%s\n' "$SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256"
    printf 'system_apps_ui_patches_documentsui=%s\n' "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI"
    printf 'system_apps_ui_patches_documentsui_sha256=%s\n' "$SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256"
    printf 'system_apps_ui_patches_status=PASSED\n'
    printf 'system_apps_ui_patches_report=%s\n' "$SYSTEM_APPS_UI_PATCH_REPORT"
    printf 'system_apps_ui_patches_report_sha256=%s\n' "$SYSTEM_APPS_UI_PATCH_REPORT_SHA256"
    printf 'system_apps_ui_patches_report_export=%s\n' "$SYSTEM_APPS_UI_PATCH_EXPORT"
    printf 'system_apps_ui_patches_report_export_sha256=%s\n' "$SYSTEM_APPS_UI_PATCH_EXPORT_SHA256"
    printf 'system_apps_ui_patches_runtime_verified=false\n'
    printf 'system_apps_modernization_script=%s\n' "$SYSTEM_APPS_MODERNIZATION_SCRIPT"
    printf 'system_apps_modernization_script_sha256=%s\n' "$SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256"
    printf 'system_apps_modernization_provenance=%s\n' "$SYSTEM_APPS_MODERNIZATION_PROVENANCE"
    printf 'system_apps_modernization_provenance_sha256=%s\n' "$SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256"
    printf 'system_apps_modernization_preimage_manifest=%s\n' "$SYSTEM_APPS_PREIMAGE_MANIFEST"
    printf 'system_apps_modernization_preimage_manifest_sha256=%s\n' "$SYSTEM_APPS_PREIMAGE_MANIFEST_SHA256"
    printf 'system_apps_modernization_status=PASSED\n'
    printf 'system_apps_modernization_report=%s\n' "$SYSTEM_APPS_MODERNIZATION_REPORT"
    printf 'system_apps_modernization_report_sha256=%s\n' "$SYSTEM_APPS_MODERNIZATION_REPORT_SHA256"
    printf 'system_apps_modernization_report_export=%s\n' "$SYSTEM_APPS_MODERNIZATION_EXPORT"
    printf 'system_apps_modernization_report_export_sha256=%s\n' "$SYSTEM_APPS_MODERNIZATION_EXPORT_SHA256"
    printf 'safety_center_patch_script=%s\n' "$SAFETY_CENTER_PATCH_SCRIPT"
    printf 'safety_center_patch_script_sha256=%s\n' "$SAFETY_CENTER_PATCH_SCRIPT_SHA256"
    printf 'safety_center_patch_report=%s\n' "$SAFETY_CENTER_PATCH_REPORT"
    printf 'safety_center_patch_report_sha256=%s\n' "$SAFETY_CENTER_PATCH_REPORT_SHA256"
    printf 'safety_center_patch_report_export=%s\n' "$SAFETY_CENTER_PATCH_EXPORT"
    printf 'safety_center_patch_report_export_sha256=%s\n' "$SAFETY_CENTER_PATCH_EXPORT_SHA256"
    printf 'volume_panel_patch_script=%s\n' "$VOLUME_PANEL_PATCH_SCRIPT"
    printf 'volume_panel_patch_script_sha256=%s\n' "$VOLUME_PANEL_PATCH_SCRIPT_SHA256"
    printf 'volume_panel_patch_report=%s\n' "$VOLUME_PANEL_PATCH_REPORT"
    printf 'volume_panel_patch_report_sha256=%s\n' "$VOLUME_PANEL_PATCH_REPORT_SHA256"
    printf 'volume_panel_patch_report_export=%s\n' "$VOLUME_PANEL_PATCH_EXPORT"
    printf 'volume_panel_patch_report_export_sha256=%s\n' "$VOLUME_PANEL_PATCH_EXPORT_SHA256"
    printf 'permission_dialog_patch_script=%s\n' "$PERMISSION_DIALOG_PATCH_SCRIPT"
    printf 'permission_dialog_patch_script_sha256=%s\n' "$PERMISSION_DIALOG_PATCH_SCRIPT_SHA256"
    printf 'permission_dialog_patch_report=%s\n' "$PERMISSION_DIALOG_PATCH_REPORT"
    printf 'permission_dialog_patch_report_sha256=%s\n' "$PERMISSION_DIALOG_PATCH_REPORT_SHA256"
    printf 'permission_dialog_patch_report_export=%s\n' "$PERMISSION_DIALOG_PATCH_EXPORT"
    printf 'permission_dialog_patch_report_export_sha256=%s\n' "$PERMISSION_DIALOG_PATCH_EXPORT_SHA256"
    printf 'quickstep_navigation_patch_script=%s\n' "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT"
    printf 'quickstep_navigation_patch_script_sha256=%s\n' "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256"
    printf 'quickstep_navigation_patch=%s\n' "$QUICKSTEP_NAVIGATION_PATCH"
    printf 'quickstep_navigation_patch_sha256=%s\n' "$QUICKSTEP_NAVIGATION_PATCH_SHA256"
    printf 'quickstep_navigation_patch_report=%s\n' "$QUICKSTEP_NAVIGATION_PATCH_REPORT"
    printf 'quickstep_navigation_patch_report_sha256=%s\n' "$QUICKSTEP_NAVIGATION_PATCH_REPORT_SHA256"
    printf 'quickstep_navigation_patch_report_export=%s\n' "$QUICKSTEP_NAVIGATION_PATCH_EXPORT"
    printf 'quickstep_navigation_patch_report_export_sha256=%s\n' "$QUICKSTEP_NAVIGATION_PATCH_EXPORT_SHA256"
    printf 'quickstep_modern_recents_patch_script=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT"
    printf 'quickstep_modern_recents_patch_script_sha256=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256"
    printf 'quickstep_modern_recents_patch=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH"
    printf 'quickstep_modern_recents_patch_sha256=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_SHA256"
    printf 'quickstep_modern_recents_patch_status=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_STATUS"
    printf 'quickstep_modern_recents_source_revision=%s\n' "$QUICKSTEP_MODERN_RECENTS_SOURCE_REVISION"
    printf 'quickstep_modern_recents_patch_report=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT"
    printf 'quickstep_modern_recents_patch_report_sha256=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256"
    printf 'quickstep_modern_recents_patch_report_export=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT"
    printf 'quickstep_modern_recents_patch_report_export_sha256=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT_SHA256"
    printf 'quickstep_modern_recents_runtime_verified=false\n'
    printf 'systemui_compact_qs_patch_script=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT"
    printf 'systemui_compact_qs_patch_script_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256"
    printf 'systemui_compact_qs_patch=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH"
    printf 'systemui_compact_qs_patch_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SHA256"
    printf 'systemui_compact_qs_patch_status=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_STATUS"
    printf 'systemui_compact_qs_source_revision=%s\n' "$SYSTEMUI_COMPACT_QS_SOURCE_REVISION"
    printf 'systemui_compact_qs_patch_report=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_REPORT"
    printf 'systemui_compact_qs_patch_report_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256"
    printf 'systemui_compact_qs_patch_report_export=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT"
    printf 'systemui_compact_qs_patch_report_export_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256"
    printf 'systemui_compact_qs_runtime_verified=false\n'
    printf 'systemui_statusbar_battery_patch_script=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT"
    printf 'systemui_statusbar_battery_patch_script_sha256=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256"
    printf 'systemui_statusbar_battery_patch=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH"
    printf 'systemui_statusbar_battery_patch_sha256=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256"
    printf 'systemui_statusbar_battery_legacy_patch=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH"
    printf 'systemui_statusbar_battery_legacy_patch_sha256=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_SHA256"
    printf 'systemui_statusbar_battery_patch_status=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_STATUS"
    printf 'systemui_statusbar_battery_source_revision=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_SOURCE_REVISION"
    printf 'systemui_statusbar_battery_patch_report=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT"
    printf 'systemui_statusbar_battery_patch_report_sha256=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_SHA256"
    printf 'systemui_statusbar_battery_patch_report_export=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT"
    printf 'systemui_statusbar_battery_patch_report_export_sha256=%s\n' "$SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPORT_SHA256"
    printf 'systemui_statusbar_battery_runtime_verified=false\n'
    printf 'systemui_compact_notification_width_patch_script=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT"
    printf 'systemui_compact_notification_width_patch_script_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256"
    printf 'systemui_compact_notification_width_patch=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH"
    printf 'systemui_compact_notification_width_patch_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256"
    printf 'systemui_compact_notification_width_patch_status=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_STATUS"
    printf 'systemui_compact_notification_width_source_revision=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_REVISION"
    printf 'systemui_compact_notification_width_patch_report=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT"
    printf 'systemui_compact_notification_width_patch_report_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_SHA256"
    printf 'systemui_compact_notification_width_patch_report_export=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT"
    printf 'systemui_compact_notification_width_patch_report_export_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPORT_SHA256"
    printf 'systemui_compact_notification_width_runtime_verified=false\n'
    printf 'systemui_compact_notification_scroll_patch_script=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT"
    printf 'systemui_compact_notification_scroll_patch_script_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256"
    printf 'systemui_compact_notification_scroll_patch=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH"
    printf 'systemui_compact_notification_scroll_patch_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256"
    printf 'systemui_compact_notification_scroll_patch_status=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_STATUS"
    printf 'systemui_compact_notification_scroll_source_revision=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_REVISION"
    printf 'systemui_compact_notification_scroll_patch_report=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT"
    printf 'systemui_compact_notification_scroll_patch_report_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_SHA256"
    printf 'systemui_compact_notification_scroll_patch_report_export=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT"
    printf 'systemui_compact_notification_scroll_patch_report_export_sha256=%s\n' "$SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPORT_SHA256"
    printf 'systemui_compact_notification_scroll_runtime_verified=false\n'
    printf 'systemui_continuous_corners_patch_script=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT"
    printf 'systemui_continuous_corners_patch_script_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256"
    printf 'systemui_continuous_corners_patch=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH"
    printf 'systemui_continuous_corners_patch_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256"
    printf 'systemui_continuous_corners_provenance=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE"
    printf 'systemui_continuous_corners_provenance_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256"
    printf 'systemui_continuous_corners_patch_status=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_STATUS"
    printf 'systemui_continuous_corners_source_revision=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_REVISION"
    printf 'systemui_continuous_corners_patch_report=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT"
    printf 'systemui_continuous_corners_patch_report_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_SHA256"
    printf 'systemui_continuous_corners_patch_report_export=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT"
    printf 'systemui_continuous_corners_patch_report_export_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT_SHA256"
    printf 'systemui_continuous_corners_runtime_verified=false\n'
    printf 'safety_center_config_sha256=%s\n' "$SAFETY_CENTER_CONFIG_SHA256"
    printf 'safety_center_strings_sha256=%s\n' "$SAFETY_CENTER_STRINGS_SHA256"
    printf 'permission_dialog_styles_sha256=%s\n' "$PERMISSION_DIALOG_STYLES_SHA256"
    printf 'gfxstream_bind_sync_patch=%s\n' "$GFXSTREAM_BIND_SYNC_PATCH"
    printf 'gfxstream_bind_sync_patch_sha256=%s\n' "$GFXSTREAM_BIND_SYNC_PATCH_SHA256"
    printf 'gfxstream_bind_sync_status=%s\n' "$GFXSTREAM_BIND_SYNC_STATUS"
    printf 'gfxstream_bind_sync_source_revision=%s\n' "$GFXSTREAM_BIND_SYNC_SOURCE_REVISION"
    printf 'gfxstream_bind_sync_report=%s\n' "$GFXSTREAM_BIND_SYNC_REPORT"
    printf 'gfxstream_bind_sync_report_sha256=%s\n' "$GFXSTREAM_BIND_SYNC_REPORT_SHA256"
    printf 'gfxstream_bind_sync_report_export=%s\n' "$GFXSTREAM_BIND_SYNC_EXPORT"
    printf 'gfxstream_bind_sync_report_export_sha256=%s\n' "$GFXSTREAM_BIND_SYNC_EXPORT_SHA256"
    printf 'gfxstream_process_metadata_patch_script=%s\n' "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT"
    printf 'gfxstream_process_metadata_patch_script_sha256=%s\n' "$GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256"
    printf 'gfxstream_process_metadata_patch=%s\n' "$GFXSTREAM_PROCESS_METADATA_PATCH"
    printf 'gfxstream_process_metadata_patch_sha256=%s\n' "$GFXSTREAM_PROCESS_METADATA_PATCH_SHA256"
    printf 'gfxstream_process_metadata_status=%s\n' "$GFXSTREAM_PROCESS_METADATA_STATUS"
    printf 'gfxstream_process_metadata_source_revision=%s\n' "$GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION"
    printf 'gfxstream_process_metadata_source_sha256=%s\n' "$GFXSTREAM_PROCESS_METADATA_SOURCE_SHA256"
    printf 'gfxstream_process_metadata_report=%s\n' "$GFXSTREAM_PROCESS_METADATA_REPORT"
    printf 'gfxstream_process_metadata_report_sha256=%s\n' "$GFXSTREAM_PROCESS_METADATA_REPORT_SHA256"
    printf 'gfxstream_process_metadata_report_export=%s\n' "$GFXSTREAM_PROCESS_METADATA_EXPORT"
    printf 'gfxstream_process_metadata_report_export_sha256=%s\n' "$GFXSTREAM_PROCESS_METADATA_EXPORT_SHA256"
    printf 'gfxstream_process_metadata_runtime_verified=false\n'
    printf 'renderengine_context_priority_patch_script=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT"
    printf 'renderengine_context_priority_patch_script_sha256=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256"
    printf 'renderengine_context_priority_patch=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PATCH"
    printf 'renderengine_context_priority_patch_sha256=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256"
    printf 'renderengine_context_priority_provenance=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE"
    printf 'renderengine_context_priority_provenance_sha256=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256"
    printf 'renderengine_context_priority_status=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_STATUS"
    printf 'renderengine_context_priority_source_revision=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION"
    printf 'renderengine_context_priority_report=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_REPORT"
    printf 'renderengine_context_priority_report_sha256=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_REPORT_SHA256"
    printf 'renderengine_context_priority_report_export=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT"
    printf 'renderengine_context_priority_report_export_sha256=%s\n' "$RENDERENGINE_CONTEXT_PRIORITY_EXPORT_SHA256"
    printf 'renderengine_context_priority_runtime_verified=false\n'
    printf 'manifest_lock=%s\n' "$MANIFEST_LOCK"
    printf 'product=%s\n' "$TARGET_PRODUCT"
    printf 'device=%s\n' "$TARGET_DEVICE"
    printf 'product_out_aosp=%s\n' "$PRODUCT_OUT_RAW"
    printf 'product_out=%s\n' "$PRODUCT_OUT"
    printf 'lunch=meomeo_arm64 aosp_current userdebug\n'
    printf 'selinux_neverallow_module=//system/sepolicy:sepolicy_neverallows\n'
    printf 'selinux_policy_module=//system/sepolicy:selinux_policy\n'
    printf 'selinux_policy_status=PASSED\n'
    printf 'selinux_neverallow_status=PASSED\n'
    printf 'host_os=%s\n' "$HOST_OS"
    printf 'host_arch=%s\n' "$HOST_ARCH"
    printf 'host_memtotal_kib=%s\n' "$MEM_KIB"
    printf 'host_ram_gib=%s\n' "$RAM_GIB"
    printf 'host_free_gib=%s\n' "$FREE_GIB"
    printf 'min_ram_gib=%s\n' "$MIN_RAM_GIB"
    printf 'min_ram_measured_kib=%s\n' "$RAM_MIN_MEASURED_KIB"
    printf 'ram_reserve_percent=%s\n' "$RAM_RESERVE_PERCENT"
    printf 'min_free_gib=%s\n' "$MIN_FREE_GIB"
    printf 'jobs=%s\n' "$JOBS"
    printf 'sync_jobs=%s\n' "$SYNC_JOBS"
    printf 'root=meomeorootd plus app-facing su; consent property persist.meomeo.root.enabled\n'
    if [[ -n "$GMS_BUNDLE" ]]; then
        printf 'google_bundle_status=PREBAKED_IN_GUEST\n'
        printf 'google_bundle_sha256=%s\n' "$GMS_BUNDLE_SHA256"
        printf 'play_store=operator-provided bundle staged and lineage-validated\n'
        printf 'gms_bundle_report=%s\n' "$GMS_REPORT"
    elif [[ "$GMS_MODE" == "aosp-only" ]]; then
        printf 'google_bundle_status=EXCLUDED_FROM_BUILD\n'
        printf 'distribution_mode=AOSP_ONLY\n'
        printf 'play_store=not included\n'
    else
        printf 'google_bundle_status=NOT_PROVIDED\n'
        printf 'play_store=not included\n'
    fi
    printf 'play_integrity=not verified\n'
    printf 'app_resources=%s\n' "$APP_RESOURCE_PROOF"
    printf 'app_resources_sha256=%s\n' "$APP_RESOURCE_PROOF_SHA256"
    printf 'browser_app=MeoMeoBrowser\n'
    printf 'browser_app_version=%s/%s\n' "$GUEST_BROWSER_EXPECTED_VERSION_CODE" "$GUEST_BROWSER_EXPECTED_VERSION_NAME"
    printf 'browser_app_install=%s\n' "$GUEST_BROWSER_EXPECTED_INSTALL_RELATIVE"
    printf 'wallpaper_resources=%s\n' "$WALLPAPER_RESOURCE_PROOF"
    printf 'wallpaper_resources_sha256=%s\n' "$WALLPAPER_RESOURCE_PROOF_SHA256"
    printf 'artifact_hashes=%s\n' "$ARTIFACT_HASHES"
    printf 'source_hashes=%s\n' "$OVERLAY_HASHES"
    printf 'emulator_inputs=%s\n' "$EMULATOR_INPUT_HASHES"
    printf 'emulator_package_zip=%s\n' "$EMULATOR_PACKAGE_ZIP"
} > "$PROVENANCE_FILE"

log "build complete; inspect ${PRODUCT_OUT}"
log "provenance: ${PROVENANCE_FILE}"
log "artifact hashes: ${ARTIFACT_HASHES}"
