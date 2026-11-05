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
GUEST_HOME_EXPECTED_VERSION_CODE="2026103101"
GUEST_HOME_EXPECTED_VERSION_NAME="0.9.29"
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
QUICKSTEP_NAVIGATION_SOURCE_AFTER_SHA256="3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
QUICKSTEP_CONFIG_PRELOAD_READINESS_V4_SOURCE_AFTER_SHA256="61efe3e8054d455bfbdba571d9b29eb418bcb6f822710874ba054d08b2bb9113"
QUICKSTEP_CONFIG_PRELOAD_READINESS_V5_SOURCE_AFTER_SHA256="ae2e269e39d109ee12b0d9ad74d9b22a4d5dc6607aa2bcea8bb8abc45e476f0a"
QUICKSTEP_CONFIG_PRELOAD_READINESS_V6_LEGACY_SOURCE_AFTER_SHA256="fe2e96b338c4b574c5e5457c5c3eaa8dcab166c5138c7ec5b70fdb619579dfb4"
QUICKSTEP_CONFIG_PRELOAD_READINESS_V7_SOURCE_AFTER_SHA256="3aa94d94990c4a968869ea9e88324a2db293cd30a473af7fc44ce6bf9a3fd67a"
QUICKSTEP_CONFIG_PRELOAD_READINESS_COMBINED_SOURCE_AFTER_SHA256="e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/navigation/apply-quickstep-modern-recents.py"
QUICKSTEP_MODERN_RECENTS_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-modern-recents.patch"
QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-modern-recents-v12.patch"
QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_NAME="meomeoplayer-quickstep-modern-recents-patch.json"
QUICKSTEP_MODERN_RECENTS_PATCH_EXPECTED_SHA256="0e8afde005e03d51dc23563aea0d5dfb017cf766941c377789d148cc53ec8992"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_EXPECTED_SHA256="547cd2ada049fa72cea2be615377d34baa49b963296ef55a8662c3ab14f05b46"
QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_EXPECTED_SHA256="973d3421ab110de00fc8247a4ac08714a2424c9dd9c1c73956d9b872cd8ec89a"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/navigation/apply-quickstep-config-preload-readiness.py"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-config-preload-readiness.patch"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE="${REPO_ROOT}/GuestOS/navigation/quickstep-config-preload-readiness.provenance.json"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_NAME="meomeoplayer-quickstep-config-preload-readiness-patch.json"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPECTED_SHA256="1a31600b8746e22d984a1dd47ecba5886f00fb6f7419d8ae0a9f5a2b4b6ad16e"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_EXPECTED_SHA256="dbf0760d7465504e6e5ad3ca14ed03fbbb0ad67e303961c34987f1343eed579c"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_EXPECTED_SHA256="42b7767113b7ca0bfe876acf3488e08febe9fd47f8402233e8eac981b907ed14"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/navigation/apply-quickstep-landscape-recents-balance.py"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-landscape-recents-balance.patch"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-landscape-recents-balance-v2.patch"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE="${REPO_ROOT}/GuestOS/navigation/quickstep-landscape-recents-balance.provenance.json"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_NAME="meomeoplayer-quickstep-landscape-recents-balance.json"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPECTED_SHA256="5841f7fbabacc896d2a6694ed61db787a43c578c6639f7af8d4f1138ceeb7791"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_EXPECTED_SHA256="1a5c60a27e828223dcedf906a66af76bde018fab2e5ac2c23ba6b561837c45f8"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_EXPECTED_SHA256="06663953165b2a25a743f956dec2bd6d9b24c00436c406aaed333acda80a3a84"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SCRIPT_EXPECTED_SHA256="5bcb3b46c98080ec15d33337255e6502e6a93c57280c6e64668bb38957745f53"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_EXPECTED_SHA256="8b180ac982685337cd592d0f7c6c2e36882a3afbe7fb51888e2ab2c88140f0e6"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PROVENANCE_EXPECTED_SHA256="8860e15e0e35e36a3450526b966ac24a7aad67977d8e617ae5b7ddd2555da010"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE="packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PREIMAGE_SHA256="a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_PREIMAGE_SHA256="a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256="f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256="2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE="packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PREIMAGE_SHA256="015848a01f86a2bcf1279bf0252e870a1f5053a77ae3a5a70fad320015286677"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256="7d3ffb99905ecb21bdb7eb54b3465033f92096f2b13e3c48174b0ead459de91e"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE="packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PREIMAGE_SHA256="cd26c97652b4bcf5cb75afcbf1eb5846c1e9838f4bff1de60741f039c4338e7a"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256="56414bd06ee7fe5d0eff232c8a40d76afcbd012babb0b9b3af67a8569790ff3e"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/navigation/apply-quickstep-landscape-recents-diagnostics.py"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-landscape-recents-diagnostics.patch"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH="${REPO_ROOT}/GuestOS/navigation/quickstep-landscape-recents-diagnostics-v1.patch"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE="${REPO_ROOT}/GuestOS/navigation/quickstep-landscape-recents-diagnostics.provenance.json"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_NAME="meomeoplayer-quickstep-landscape-recents-diagnostics.json"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPECTED_SHA256="d30fedb2c5a178ff968abaef25b60a8db0f68254889ff5cb74c7bf29068bff82"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_EXPECTED_SHA256="146d58f34a569e84801d8c818f7478852897b6af2938e2c821acd620c1fc01f7"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_EXPECTED_SHA256="9944924819ac717e7cb831f6385669d2e1630f170437666a586fd14a61489f2c"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SCRIPT_EXPECTED_SHA256="a0d3b7c6de01cbe714e436773648bece8ec6393d708080a93d97fa6f90d4ef2a"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_EXPECTED_SHA256="1e945520194bb12d1faf9441f21e0db70ebdb038703633d7664f99ea64f78a9a"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PROVENANCE_EXPECTED_SHA256="bf706d0e1849a234e7d3858164d72de3e440698ff0a421d211f06ef1218a2758"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_PREIMAGE_SHA256="f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_PREIMAGE_SHA256="2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_POSTIMAGE_SHA256="5fa57954b14955659b2a08678ea08170dd63b6f18d5894eca9d85ec9c1144029"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_POSTIMAGE_SHA256="bfd05bf462bc2eb0502cc03263e44c804404d796ac42a04c33ef254f3bdbd223"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_PREIMAGE_SHA256="e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_POSTIMAGE_SHA256="0fbdeb8b96547dd1a8f5408ba48e8e03911b81c98c8a18f0b658b3504ec164cc"
SYSTEMUI_COMPACT_QS_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-compact-qs-patch.py"
SYSTEMUI_COMPACT_QS_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
SYSTEMUI_COMPACT_QS_PATCH_EXPECTED_SHA256="0deab4275ccc2c333c0a1562c944ee629371af4f31138ff508a6aaadc90ad5c7"
SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_EXPECTED_SHA256="128d1cf359ff4b9cbd36b706919f8c465df9bd53ad4191e19bbf80ac7ea29bb1"
SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v3.patch"
SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH_EXPECTED_SHA256="fce4538d61bfb9686f7392dc99a2a310bec7b0e46a7d73a2d4393d286c82ab06"
SYSTEMUI_COMPACT_QS_V18_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v18.patch"
SYSTEMUI_COMPACT_QS_V18_PATCH_EXPECTED_SHA256="c4adce95ad5e12c51b21f1d6006a3b83ba566060d456bb6be072b0ce853dba16"
SYSTEMUI_COMPACT_QS_V19_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v19.patch"
SYSTEMUI_COMPACT_QS_V19_PATCH_EXPECTED_SHA256="535ddb0728214c1254b0d0be929e1c0d646db4b69fbcca3cb4034e91ce56f1f8"
SYSTEMUI_COMPACT_QS_PROVENANCE="${REPO_ROOT}/GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs.json"
SYSTEMUI_COMPACT_QS_PROVENANCE_EXPECTED_SHA256="4a4db66aa1f6a22497400a715704501286bb9cdd595d0f17d0ed1546211da7f9"
SYSTEMUI_COMPACT_QS_LEGACY_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-legacy.patch"
SYSTEMUI_COMPACT_QS_LEGACY_PATCH_EXPECTED_SHA256="eedb10af4e8df369a8aeaea7eda8cb2fb75007d1754f83911ac8d6c14556e43a"
SYSTEMUI_COMPACT_QS_ALPHA2_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-alpha2.patch"
SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_EXPECTED_SHA256="a5938a64057fec6eeb6ae0a83e17b368968888471c7201799dadfa11db34cfd5"
SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE="${REPO_ROOT}/GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-alpha2.json"
SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_EXPECTED_SHA256="1d0f96045afad6af30ae1ecd78a0c72e00bf8e4df9ca54069e5815ae40da41e9"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-finite-qs-expansion-patch.py"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-finite-qs-expansion.patch"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPECTED_SHA256="e64ed77020bde5f47e9c8b5d28588209db5de1b599d6c5c2dea85e672cd34fb5"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_EXPECTED_SHA256="b98733f03d1ab72df71ea40932a285551a4e23f8293bc094897e700ce97741a2"
SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE="${REPO_ROOT}/GuestOS/systemui/provenance/android-16.0.0_r4-finite-qs-expansion.json"
SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_EXPECTED_SHA256="0e5f737bf5bbc183c673d695b0184618a7da1e57af471c383c13849d0d2534b0"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_NAME="meomeoplayer-systemui-finite-qs-expansion-patch.json"
SYSTEMUI_OVERLAY_VALIDATOR="${REPO_ROOT}/GuestOS/systemui/validate-overlay.py"
SYSTEMUI_OVERLAY_VALIDATOR_EXPECTED_SHA256="e3d78479409d0c001e4f207f74dcfaf0d7d3fa8856245c72a3f0510aff4ce3ab"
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
SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v1.patch"
SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v12.patch"
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE="${REPO_ROOT}/GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_NAME="meomeoplayer-systemui-continuous-corners-patch.json"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPECTED_SHA256="545740e56dee8f97fc6af07a5ee508127184d39df608925617e962327ec078d2"
SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_EXPECTED_SHA256="5009157ad157694b8ae717e852701c059937b31d0e5f9e898fe49f0cec53fc7f"
SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_EXPECTED_SHA256="5020314cd4fff6e83e153ecc83b78215abfce302278f3248bd30384430f7eebd"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_EXPECTED_SHA256="ee010c054a9ce2dec0b1c5ff9fa1155129f58d7e2e7bd79df60572d04613dc79"
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_EXPECTED_SHA256="5d7ab88293271dfd21a0ce9a4b5fef5231fff15b0dd12f28c439d971e92f42ef"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT="${REPO_ROOT}/GuestOS/systemui/apply-compact-qs-footer-patch.py"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH="${REPO_ROOT}/GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-footer-accessibility.patch"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPECTED_SHA256="91c5e8e750c3e61ec80954f1461771fd91e900e76b6653e2fffc614aa7b816be"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_EXPECTED_SHA256="3806933fa5406553404e70f75a21e39e24439b08d6c4e606c6e9e94cb5b8983f"
SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE="${REPO_ROOT}/GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-footer-accessibility.json"
SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_EXPECTED_SHA256="7a22fd162f7e9a75c23e240ae9ce6615db70b906bd48e3d3340a9ca6d18596ae"
SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR="${REPO_ROOT}/GuestOS/systemui/validate-compact-qs-footer.py"
SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_EXPECTED_SHA256="78d7b2e4127b11a8b7ccbd6e82cded5c7f759cf7fe926844bb70ee69b1ea3f83"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_NAME="meomeoplayer-systemui-compact-qs-footer-patch.json"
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
WMS_BOOT_LOCK_PATCH_SCRIPT="$REPO_ROOT/GuestOS/patches/apply-wms-boot-lock-patch.py"
WMS_BOOT_LOCK_PATCH_SCRIPT_EXPECTED_SHA256="815510de17445e55083470ad556348391e8cb1d3ae17363f4b45ffe95b52e2cb"
WMS_BOOT_LOCK_PATCH="$REPO_ROOT/GuestOS/patches/new0012-wms-boot-lock.patch"
WMS_BOOT_LOCK_PATCH_EXPECTED_SHA256="1a133b7b66f80561efc7b0272e94dde2a8a2bbd16005891a2e4a5152a956dec6"
WMS_BOOT_LOCK_PROVENANCE="$REPO_ROOT/GuestOS/patches/new0012-wms-boot-lock.provenance.json"
WMS_BOOT_LOCK_PROVENANCE_EXPECTED_SHA256="2116ebd6994937839caaff304f8c3ab3dbf1ee0824db176d6a71677e96d398b6"
WMS_BOOT_LOCK_PATCH_REPORT_NAME="meomeoplayer-wms-boot-lock-patch.json"
WMS_BOOT_LOCK_SOURCE_RELATIVE="frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java"
WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256="a4f3890b225a6a1d5b6376d659caf353f55c37549185413ab2ce90f9009f1c4e"
WMS_BOOT_LOCK_SOURCE_AFTER_SHA256="0efe9616350e71c57a03efc1ba7db95399bb71c08874a4967f02bf8273a70df1"
WMS_BOOT_LOCK_SOURCE_BLOB_SHA1="686a2208a14ea8c52697a9cc6185d727150aba4b"
WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION="45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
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
[[ -f "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH" && ! -L "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH" ]] || die "missing Quickstep modern Recents V12 legacy patch: ${QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH}"
QUICKSTEP_MODERN_RECENTS_PATCH_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_PATCH" | awk '{print $1}')"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT" | awk '{print $1}')"
QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH" | awk '{print $1}')"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_SHA256" == "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPECTED_SHA256" ]] || die "Quickstep modern Recents patch hash changed: ${QUICKSTEP_MODERN_RECENTS_PATCH_SHA256}"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256" == "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "Quickstep modern Recents patch helper hash changed: ${QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256}"
[[ "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256" == "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_EXPECTED_SHA256" ]] || die "Quickstep modern Recents V12 legacy patch hash changed: ${QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256}"
[[ -f "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT" && ! -L "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT" ]] || die "missing Quickstep config preload readiness patch helper: ${QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT}"
[[ -f "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH" && ! -L "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH" ]] || die "missing Quickstep config preload readiness source patch: ${QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH}"
[[ -f "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE" && ! -L "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE" ]] || die "missing Quickstep config preload readiness provenance: ${QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE}"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256="$(sha256sum "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH" | awk '{print $1}')"
[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPECTED_SHA256" ]] || die "Quickstep config preload readiness patch hash changed: ${QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256}"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256="$(sha256sum "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "Quickstep config preload readiness patch helper hash changed: ${QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256}"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256="$(sha256sum "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE" | awk '{print $1}')"
[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_EXPECTED_SHA256" ]] || die "Quickstep config preload readiness provenance hash changed: ${QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT" ]] || die "missing Quickstep landscape Recents balance patch helper: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH" ]] || die "missing Quickstep landscape Recents balance source patch: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH" ]] || die "missing archived Quickstep landscape Recents balance predecessor patch: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE" ]] || die "missing Quickstep landscape Recents balance provenance: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPECTED_SHA256" ]] || die "Quickstep landscape Recents balance patch hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_EXPECTED_SHA256" ]] || die "archived Quickstep landscape Recents balance predecessor patch hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "Quickstep landscape Recents balance patch helper hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_EXPECTED_SHA256" ]] || die "Quickstep landscape Recents balance provenance hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT" ]] || die "missing Quickstep landscape Recents diagnostics patch helper: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH" ]] || die "missing Quickstep landscape Recents diagnostics source patch: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH" ]] || die "missing archived Quickstep landscape Recents diagnostics predecessor patch: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE" ]] || die "missing Quickstep landscape Recents diagnostics provenance: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE}"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPECTED_SHA256" ]] || die "Quickstep landscape Recents diagnostics patch hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_EXPECTED_SHA256" ]] || die "archived Quickstep landscape Recents diagnostics predecessor patch hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "Quickstep landscape Recents diagnostics patch helper hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_EXPECTED_SHA256" ]] || die "Quickstep landscape Recents diagnostics provenance hash changed: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256}"
[[ -f "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT" && ! -L "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT" ]] || die "missing SystemUI compact QS patch helper: ${SYSTEMUI_COMPACT_QS_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_COMPACT_QS_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_PATCH" ]] || die "missing SystemUI compact QS source patch: ${SYSTEMUI_COMPACT_QS_PATCH}"
[[ -f "$SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH" ]] || die "missing historical composed SystemUI compact QS patch: ${SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH}"
[[ -f "$SYSTEMUI_COMPACT_QS_V18_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_V18_PATCH" ]] || die "missing SystemUI compact QS V18 predecessor patch: ${SYSTEMUI_COMPACT_QS_V18_PATCH}"
[[ -f "$SYSTEMUI_COMPACT_QS_V19_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_V19_PATCH" ]] || die "missing SystemUI compact QS V19 predecessor patch: ${SYSTEMUI_COMPACT_QS_V19_PATCH}"
[[ -f "$SYSTEMUI_COMPACT_QS_PROVENANCE" && ! -L "$SYSTEMUI_COMPACT_QS_PROVENANCE" ]] || die "missing SystemUI compact QS provenance: ${SYSTEMUI_COMPACT_QS_PROVENANCE}"
[[ -f "$SYSTEMUI_COMPACT_QS_LEGACY_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_LEGACY_PATCH" ]] || die "missing SystemUI compact QS legacy predecessor patch: ${SYSTEMUI_COMPACT_QS_LEGACY_PATCH}"
[[ -f "$SYSTEMUI_COMPACT_QS_ALPHA2_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_ALPHA2_PATCH" ]] || die "missing SystemUI compact QS Alpha2 predecessor patch: ${SYSTEMUI_COMPACT_QS_ALPHA2_PATCH}"
[[ -f "$SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE" && ! -L "$SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE" ]] || die "missing SystemUI compact QS Alpha2 predecessor provenance: ${SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE}"
[[ -f "$SYSTEMUI_OVERLAY_VALIDATOR" && ! -L "$SYSTEMUI_OVERLAY_VALIDATOR" ]] || die "missing SystemUI overlay validator: ${SYSTEMUI_OVERLAY_VALIDATOR}"
SYSTEMUI_COMPACT_QS_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact QS patch hash changed: ${SYSTEMUI_COMPACT_QS_PATCH_SHA256}"
SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH_EXPECTED_SHA256" ]] || die "historical composed SystemUI compact QS patch hash changed: ${SYSTEMUI_COMPACT_QS_HISTORICAL_COMPOSED_PATCH_SHA256}"
SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_V18_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_V18_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact QS V18 predecessor patch hash changed: ${SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256}"
SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_V19_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_V19_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact QS V19 predecessor patch hash changed: ${SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256}"
SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI compact QS patch helper hash changed: ${SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256}"
SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PROVENANCE" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256" == "$SYSTEMUI_COMPACT_QS_PROVENANCE_EXPECTED_SHA256" ]] || die "SystemUI compact QS provenance hash changed: ${SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256}"
SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_LEGACY_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_LEGACY_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact QS legacy predecessor patch hash changed: ${SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256}"
SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_ALPHA2_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact QS Alpha2 predecessor patch hash changed: ${SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256}"
SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256" == "$SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_EXPECTED_SHA256" ]] || die "SystemUI compact QS Alpha2 predecessor provenance hash changed: ${SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256}"
[[ -f "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT" && ! -L "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT" ]] || die "missing SystemUI finite QS expansion patch helper: ${SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH" && ! -L "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH" ]] || die "missing SystemUI finite QS expansion source patch: ${SYSTEMUI_FINITE_QS_EXPANSION_PATCH}"
[[ -f "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE" && ! -L "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE" ]] || die "missing SystemUI finite QS expansion provenance: ${SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE}"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256="$(sha256sum "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH" | awk '{print $1}')"
[[ "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256" == "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPECTED_SHA256" ]] || die "SystemUI finite QS expansion patch hash changed: ${SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256}"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT" | awk '{print $1}')"
[[ "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI finite QS expansion patch helper hash changed: ${SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256}"
SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256="$(sha256sum "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE" | awk '{print $1}')"
[[ "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256" == "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_EXPECTED_SHA256" ]] || die "SystemUI finite QS expansion provenance hash changed: ${SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256}"
[[ -f "$WMS_BOOT_LOCK_PATCH_SCRIPT" && ! -L "$WMS_BOOT_LOCK_PATCH_SCRIPT" ]] || die "missing WMS boot-lock patch helper: ${WMS_BOOT_LOCK_PATCH_SCRIPT}"
[[ -f "$WMS_BOOT_LOCK_PATCH" && ! -L "$WMS_BOOT_LOCK_PATCH" ]] || die "missing WMS boot-lock source patch: ${WMS_BOOT_LOCK_PATCH}"
[[ -f "$WMS_BOOT_LOCK_PROVENANCE" && ! -L "$WMS_BOOT_LOCK_PROVENANCE" ]] || die "missing WMS boot-lock provenance: ${WMS_BOOT_LOCK_PROVENANCE}"
WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256="$(sha256sum "$WMS_BOOT_LOCK_PATCH_SCRIPT" | awk '{print $1}')"
WMS_BOOT_LOCK_PATCH_SHA256="$(sha256sum "$WMS_BOOT_LOCK_PATCH" | awk '{print $1}')"
WMS_BOOT_LOCK_PROVENANCE_SHA256="$(sha256sum "$WMS_BOOT_LOCK_PROVENANCE" | awk '{print $1}')"
[[ "$WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256" == "$WMS_BOOT_LOCK_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "WMS boot-lock patch helper hash changed: ${WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256}"
[[ "$WMS_BOOT_LOCK_PATCH_SHA256" == "$WMS_BOOT_LOCK_PATCH_EXPECTED_SHA256" ]] || die "WMS boot-lock patch hash changed: ${WMS_BOOT_LOCK_PATCH_SHA256}"
[[ "$WMS_BOOT_LOCK_PROVENANCE_SHA256" == "$WMS_BOOT_LOCK_PROVENANCE_EXPECTED_SHA256" ]] || die "WMS boot-lock provenance hash changed: ${WMS_BOOT_LOCK_PROVENANCE_SHA256}"
python3 - "$REPO_ROOT" "$WMS_BOOT_LOCK_PATCH_SCRIPT" <<'PY' || die "WMS boot-lock provenance does not match the reviewed helper contract"
import importlib.util
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
helper_path = Path(sys.argv[2]).resolve()
spec = importlib.util.spec_from_file_location("wms_boot_lock_helper", helper_path)
if spec is None or spec.loader is None:
    raise SystemExit("could not import WMS boot-lock helper")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.validate_provenance(root)
PY
SYSTEMUI_OVERLAY_VALIDATOR_SHA256="$(sha256sum "$SYSTEMUI_OVERLAY_VALIDATOR" | awk '{print $1}')"
[[ "$SYSTEMUI_OVERLAY_VALIDATOR_SHA256" == "$SYSTEMUI_OVERLAY_VALIDATOR_EXPECTED_SHA256" ]] || die "SystemUI overlay validator hash changed: ${SYSTEMUI_OVERLAY_VALIDATOR_SHA256}"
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
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH" ]] || die "missing pinned legacy SystemUI continuous-corners patch: ${SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH}"
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH" ]] || die "missing pinned V12 legacy SystemUI continuous-corners patch: ${SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH}"
[[ -f "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE" && ! -L "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE" ]] || die "missing SystemUI continuous-corners provenance: ${SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE}"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH" | awk '{print $1}')"
SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH" | awk '{print $1}')"
SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH" | awk '{print $1}')"
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT" | awk '{print $1}')"
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256="$(sha256sum "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE" | awk '{print $1}')"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPECTED_SHA256" ]] || die "SystemUI continuous-corners patch hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256}"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_EXPECTED_SHA256" ]] || die "pinned legacy SystemUI continuous-corners patch hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_SHA256}"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_EXPECTED_SHA256" ]] || die "pinned V12 legacy SystemUI continuous-corners patch hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_SHA256}"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI continuous-corners patch helper hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256}"
[[ "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256" == "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_EXPECTED_SHA256" ]] || die "SystemUI continuous-corners provenance hash changed: ${SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256}"
[[ -f "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT" && ! -L "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT" ]] || die "missing SystemUI compact QS footer patch helper: ${SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT}"
[[ -f "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH" && ! -L "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH" ]] || die "missing SystemUI compact QS footer source patch: ${SYSTEMUI_COMPACT_QS_FOOTER_PATCH}"
[[ -f "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE" && ! -L "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE" ]] || die "missing SystemUI compact QS footer provenance: ${SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE}"
[[ -f "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR" && ! -L "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR" ]] || die "missing SystemUI compact QS footer validator: ${SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR}"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH" | awk '{print $1}')"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT" | awk '{print $1}')"
SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE" | awk '{print $1}')"
SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256" == "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPECTED_SHA256" ]] || die "SystemUI compact QS footer patch hash changed: ${SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256}"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256" == "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_EXPECTED_SHA256" ]] || die "SystemUI compact QS footer patch helper hash changed: ${SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256}"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256" == "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_EXPECTED_SHA256" ]] || die "SystemUI compact QS footer provenance hash changed: ${SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256}"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256" == "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_EXPECTED_SHA256" ]] || die "SystemUI compact QS footer validator hash changed: ${SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256}"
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

# Split the framework WMS boot-finished SurfaceFlinger wait from the global
# lock before any Ninja target. The helper is source-only and idempotent; this
# receipt is retained as package evidence and is checked again at the package
# boundary. It must attest the real patched WMS postimage and the pinned
# frameworks/base revision, rather than a copied or manually-authored report.
WMS_BOOT_LOCK_PATCH_REPORT="${PWD}/.meomeoplayer-wms-boot-lock-patch.json"
WMS_BOOT_LOCK_PATCH_INFO="$(python3 "$WMS_BOOT_LOCK_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$WMS_BOOT_LOCK_PATCH" \
    --report "$WMS_BOOT_LOCK_PATCH_REPORT")" || die "could not apply the reviewed WMS boot-lock patch"
[[ -f "$WMS_BOOT_LOCK_PATCH_REPORT" && ! -L "$WMS_BOOT_LOCK_PATCH_REPORT" ]] || die "WMS boot-lock patch receipt is missing or symlinked: ${WMS_BOOT_LOCK_PATCH_REPORT}"
WMS_BOOT_LOCK_PATCH_INFO="$(python3 - "$WMS_BOOT_LOCK_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed WMS boot-lock patch receipt: {error}")

expected_keys = {
    "schema", "status", "aosp_tag", "source_project",
    "source_project_revision", "source_file", "source_blob_sha1",
    "source_before_sha256", "source_after_sha256", "patch",
    "runtime_verified", "observed_source_sha256", "patch_input", "design",
}
if set(value) != expected_keys:
    raise SystemExit("WMS boot-lock patch receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.wms-boot-lock-patch.v1":
    raise SystemExit("WMS boot-lock patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("WMS boot-lock patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("WMS boot-lock patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "frameworks/base":
    raise SystemExit("WMS boot-lock patch receipt has an unexpected source project")
if value.get("source_project_revision") != "45034f0663f960d9ee5fb0a101a4732b71f6e2f4":
    raise SystemExit("WMS boot-lock patch receipt has an unexpected source revision")
if value.get("source_file") != "frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java":
    raise SystemExit("WMS boot-lock patch receipt source file changed")
if value.get("source_blob_sha1") != "686a2208a14ea8c52697a9cc6185d727150aba4b":
    raise SystemExit("WMS boot-lock patch receipt source blob changed")
if value.get("source_before_sha256") != "a4f3890b225a6a1d5b6376d659caf353f55c37549185413ab2ce90f9009f1c4e":
    raise SystemExit("WMS boot-lock patch receipt source preimage changed")
if value.get("source_after_sha256") != "0efe9616350e71c57a03efc1ba7db95399bb71c08874a4967f02bf8273a70df1":
    raise SystemExit("WMS boot-lock patch receipt source postimage changed")
if value.get("patch") != {
    "path": "GuestOS/patches/new0012-wms-boot-lock.patch",
    "sha256": "1a133b7b66f80561efc7b0272e94dde2a8a2bbd16005891a2e4a5152a956dec6",
}:
    raise SystemExit("WMS boot-lock patch receipt patch record changed")
if value.get("runtime_verified") is not False:
    raise SystemExit("WMS boot-lock patch receipt cannot claim runtime verification")
patch_input = value.get("patch_input")
if not isinstance(patch_input, str) or not patch_input.startswith("/"):
    raise SystemExit("WMS boot-lock patch receipt patch_input must be absolute")
patch_input_path = Path(patch_input)
if ".." in patch_input_path.parts or patch_input_path.name != "new0012-wms-boot-lock.patch":
    raise SystemExit("WMS boot-lock patch receipt patch_input is not a safe reviewed path")
if value.get("design") != {
    "global_lock_held_during_surface_flinger_wait": False,
    "concurrent_callers": "guarded in-progress gate with wait/notify",
    "interrupted_wait": "restore interrupt and return without retrying",
    "failed_attempt_waiters": "re-enter the full locked precondition phase without recursion",
    "completion_order": [
        "bootFinished", "wm_boot_animation_done_event", "stop_bootanim_trace_end",
        "display_enabled", "input_dispatch_enabled",
        "activity_manager_boot_animation_complete", "policy_enable_screen_after_boot",
        "rotation_update", "transition_display_ready",
    ],
    "runtime_verified": False,
}:
    raise SystemExit("WMS boot-lock patch receipt design contract changed")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
print(f"source_after_sha256={value['source_after_sha256']}")
print(f"observed_source_sha256={value['observed_source_sha256']}")
PY
)" || die "WMS boot-lock patch receipt is not a passing source contract"
WMS_BOOT_LOCK_PATCH_STATUS=""
WMS_BOOT_LOCK_SOURCE_REVISION=""
WMS_BOOT_LOCK_REPORTED_SOURCE_AFTER_SHA256=""
WMS_BOOT_LOCK_OBSERVED_SOURCE_SHA256=""
while IFS='=' read -r key value; do
    case "$key" in
        status) WMS_BOOT_LOCK_PATCH_STATUS="$value" ;;
        source_revision) WMS_BOOT_LOCK_SOURCE_REVISION="$value" ;;
        source_after_sha256) WMS_BOOT_LOCK_REPORTED_SOURCE_AFTER_SHA256="$value" ;;
        observed_source_sha256) WMS_BOOT_LOCK_OBSERVED_SOURCE_SHA256="$value" ;;
    esac
done <<< "$WMS_BOOT_LOCK_PATCH_INFO"
[[ "$WMS_BOOT_LOCK_PATCH_STATUS" == "applied" || "$WMS_BOOT_LOCK_PATCH_STATUS" == "already_applied" ]] || die "WMS boot-lock patch did not report a verified status"
[[ "$WMS_BOOT_LOCK_SOURCE_REVISION" == "$WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION" ]] || die "WMS boot-lock source revision is not pinned"
[[ "$WMS_BOOT_LOCK_REPORTED_SOURCE_AFTER_SHA256" == "$WMS_BOOT_LOCK_SOURCE_AFTER_SHA256" ]] || die "WMS boot-lock receipt source postimage is not pinned"
[[ "$WMS_BOOT_LOCK_OBSERVED_SOURCE_SHA256" == "$WMS_BOOT_LOCK_SOURCE_AFTER_SHA256" ]] || die "WMS boot-lock receipt did not observe the reviewed source postimage"
WMS_BOOT_LOCK_SOURCE_PATH="$AOSP_ROOT/$WMS_BOOT_LOCK_SOURCE_RELATIVE"
[[ -f "$WMS_BOOT_LOCK_SOURCE_PATH" && ! -L "$WMS_BOOT_LOCK_SOURCE_PATH" ]] || die "WMS boot-lock source is missing or symlinked: ${WMS_BOOT_LOCK_SOURCE_PATH}"
WMS_BOOT_LOCK_SOURCE_SHA256="$(sha256sum "$WMS_BOOT_LOCK_SOURCE_PATH" | awk '{print $1}')"
[[ "$WMS_BOOT_LOCK_SOURCE_SHA256" == "$WMS_BOOT_LOCK_SOURCE_AFTER_SHA256" ]] || die "WMS boot-lock source postimage changed after helper receipt"
WMS_BOOT_LOCK_BASE_REVISION="$(git -C "$AOSP_ROOT/frameworks/base" rev-parse HEAD 2>/dev/null || true)"
[[ "$WMS_BOOT_LOCK_BASE_REVISION" == "$WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION" ]] || die "frameworks/base revision changed after WMS boot-lock patch"
WMS_BOOT_LOCK_BASE_BLOB_SHA1="$(git -C "$AOSP_ROOT/frameworks/base" rev-parse "HEAD:services/core/java/com/android/server/wm/WindowManagerService.java" 2>/dev/null || true)"
[[ "$WMS_BOOT_LOCK_BASE_BLOB_SHA1" == "$WMS_BOOT_LOCK_SOURCE_BLOB_SHA1" ]] || die "WMS boot-lock source base blob is not pinned"
WMS_BOOT_LOCK_PATCH_REPORT_SHA256="$(sha256sum "$WMS_BOOT_LOCK_PATCH_REPORT" | awk '{print $1}')"
[[ "$WMS_BOOT_LOCK_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the WMS boot-lock patch receipt"

# On a resumed source checkout, remove the exact diagnostics layer before the
# earlier Quickstep helpers inspect their own source boundaries. A clean build
# is allowed to report not_needed only for the helper/upstream hashes pinned by
# the diagnostics helper; an unknown or one-file diagnostic state fails closed.
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT="${PWD}/.meomeoplayer-quickstep-landscape-recents-diagnostics.json"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_REENTRY_REPORT="${PWD}/.meomeoplayer-quickstep-landscape-recents-diagnostics-reentry.json"
log "preparing the pinned Quickstep landscape Recents diagnostics layer for helper reentry"
python3 "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT" \
    --aosp-root "$PWD" \
    --patch "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH" \
    --existing-report "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" \
    --report "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_REENTRY_REPORT" \
    --prepare-for-reentry \
    --allow-absent \
    >/dev/null || die "could not prepare the Quickstep landscape Recents diagnostics layer for helper reentry"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_REENTRY_REPORT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_REENTRY_REPORT" ]] || die "Quickstep landscape Recents diagnostics reentry receipt is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_REENTRY_REPORT}"
python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_REENTRY_REPORT" \
    "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256" <<'PY' || die "Quickstep landscape Recents diagnostics reentry receipt failed strict source validation"
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
expected_patch_sha256 = sys.argv[2]
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed Quickstep landscape Recents diagnostics reentry receipt: {error}")
expected_keys = {
    "aosp_tag", "build_claim", "diagnostic_only", "patch_relative", "patch_sha256",
    "prior_receipt_sha256", "runtime_claim", "schema", "source_after_sha256",
    "source_before_sha256", "source_files", "status", "lineage",
}
if not isinstance(value, dict) or set(value) != expected_keys:
    raise SystemExit("Quickstep landscape Recents diagnostics reentry receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.quickstep-landscape-recents-diagnostics-reentry.v2":
    raise SystemExit("Quickstep landscape Recents diagnostics reentry receipt has an unsupported schema")
if value.get("status") not in {"not_needed", "reversed_for_reentry"}:
    raise SystemExit("Quickstep landscape Recents diagnostics reentry receipt has an unsupported status")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("Quickstep landscape Recents diagnostics reentry receipt has an unexpected AOSP tag")
if value.get("patch_relative") != "GuestOS/navigation/quickstep-landscape-recents-diagnostics.patch":
    raise SystemExit("Quickstep landscape Recents diagnostics reentry patch path changed")
if value.get("patch_sha256") != expected_patch_sha256:
    raise SystemExit("Quickstep landscape Recents diagnostics reentry patch hash changed")
if value.get("diagnostic_only") is not True or value.get("runtime_claim") is not False or value.get("build_claim") is not False:
    raise SystemExit("Quickstep landscape Recents diagnostics reentry receipt cannot claim build or runtime verification")
if set(value.get("source_files", {})) != {"recents_view", "touch_interaction_service"}:
    raise SystemExit("Quickstep landscape Recents diagnostics reentry source file set changed")
lineage = value.get("lineage")
if not isinstance(lineage, dict) or set(lineage) != {
    "migration_required", "predecessor_patch_sha256", "predecessor_recents_postimage_sha256"
}:
    raise SystemExit("Quickstep landscape Recents diagnostics reentry lineage changed")
if lineage.get("migration_required") is True:
    if lineage.get("predecessor_patch_sha256") != "146d58f34a569e84801d8c818f7478852897b6af2938e2c821acd620c1fc01f7" or lineage.get("predecessor_recents_postimage_sha256") != "bfd05bf462bc2eb0502cc03263e44c804404d796ac42a04c33ef254f3bdbd223":
        raise SystemExit("Quickstep landscape Recents diagnostics legacy lineage changed")
elif lineage != {
    "migration_required": False,
    "predecessor_patch_sha256": None,
    "predecessor_recents_postimage_sha256": None,
}:
    raise SystemExit("Quickstep landscape Recents diagnostics current lineage changed")
print(f"status={value['status']}")
PY

# Keep Quickstep's bottom-edge InputMonitor out of the physical-navigation
# product. The helper validates the exact Launcher3 r4 revision and source
# hashes, applies the patch with --fuzz=0, and is idempotent on a resumed
# build. It runs after repo sync and before any Ninja target. When the later
# v8 source contract is already present, its explicit composition receipt is
# the only accepted reason to skip replaying this single-file helper. Exact
# reviewed v4/v5/v6 readiness postimages are also accepted as resumed states,
# but an arbitrary combined TouchInteractionService hash still fails closed.
QUICKSTEP_NAVIGATION_PATCH_REPORT="${PWD}/.meomeoplayer-quickstep-hidden-navigation-patch.json"
QUICKSTEP_TIS_SOURCE="${PWD}/packages/apps/Launcher3/quickstep/src/com/android/quickstep/TouchInteractionService.java"
[[ -f "$QUICKSTEP_TIS_SOURCE" && ! -L "$QUICKSTEP_TIS_SOURCE" ]] || die "Quickstep TouchInteractionService source is missing or symlinked: ${QUICKSTEP_TIS_SOURCE}"
QUICKSTEP_TIS_SOURCE_SHA256="$(sha256sum "$QUICKSTEP_TIS_SOURCE" | awk '{print $1}')"
if [[ "$QUICKSTEP_TIS_SOURCE_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_COMBINED_SOURCE_AFTER_SHA256" ]]; then
    log "reusing the verified Quickstep hidden-navigation receipt for the v8 combined source"
elif [[ "$QUICKSTEP_TIS_SOURCE_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_V7_SOURCE_AFTER_SHA256" ]]; then
    [[ -s "$QUICKSTEP_NAVIGATION_PATCH_REPORT" ]] || die "reviewed V7 Quickstep source requires an existing hidden-navigation receipt: ${QUICKSTEP_NAVIGATION_PATCH_REPORT}"
    log "reusing the verified Quickstep hidden-navigation receipt for the reviewed v7 source"
elif [[ "$QUICKSTEP_TIS_SOURCE_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_V6_LEGACY_SOURCE_AFTER_SHA256" ]]; then
    [[ -s "$QUICKSTEP_NAVIGATION_PATCH_REPORT" ]] || die "superseded V6 Quickstep source requires an existing hidden-navigation receipt: ${QUICKSTEP_NAVIGATION_PATCH_REPORT}"
    log "reusing the verified Quickstep hidden-navigation receipt for the superseded v6 source"
elif [[ "$QUICKSTEP_TIS_SOURCE_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_V5_SOURCE_AFTER_SHA256" ]]; then
    [[ -s "$QUICKSTEP_NAVIGATION_PATCH_REPORT" ]] || die "reviewed V5 Quickstep source requires an existing hidden-navigation receipt: ${QUICKSTEP_NAVIGATION_PATCH_REPORT}"
    log "reusing the verified Quickstep hidden-navigation receipt for the reviewed v5 source"
elif [[ "$QUICKSTEP_TIS_SOURCE_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_V4_SOURCE_AFTER_SHA256" ]]; then
    # A resumed V4 checkout already contains the reviewed hidden-navigation
    # guard plus the V4 readiness source.  The hidden-navigation helper only
    # accepts its own before/after image, so reuse the existing receipt here;
    # the strict receipt parser below still validates every field and hash.
    [[ -s "$QUICKSTEP_NAVIGATION_PATCH_REPORT" ]] || die "reviewed V4 Quickstep source requires an existing hidden-navigation receipt: ${QUICKSTEP_NAVIGATION_PATCH_REPORT}"
    log "reusing the verified Quickstep hidden-navigation receipt for the reviewed v4 source"
else
    log "applying the pinned Quickstep hidden-navigation source guard"
    python3 "$QUICKSTEP_NAVIGATION_PATCH_SCRIPT" \
        --aosp-root "$PWD" \
        --report "$QUICKSTEP_NAVIGATION_PATCH_REPORT" \
        >/dev/null
fi
[[ -s "$QUICKSTEP_NAVIGATION_PATCH_REPORT" ]] || die "Quickstep navigation patch helper returned without a receipt: ${QUICKSTEP_NAVIGATION_PATCH_REPORT}"
QUICKSTEP_NAVIGATION_PATCH_INFO="$(python3 - "$QUICKSTEP_NAVIGATION_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed Quickstep hidden-navigation patch receipt: {error}")

expected_keys = {
    "aosp_tag", "patch", "runtime_verified", "schema", "source_after_sha256",
    "source_before_sha256", "source_blob_sha1", "source_file", "source_project",
    "source_project_revision", "source_project_tag_object", "status",
}
if set(value) != expected_keys:
    raise SystemExit("Quickstep hidden-navigation patch receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.quickstep-hidden-navigation-patch.v1":
    raise SystemExit("Quickstep hidden-navigation patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("Quickstep hidden-navigation patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("Quickstep hidden-navigation patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "packages/apps/Launcher3":
    raise SystemExit("Quickstep hidden-navigation patch receipt has an unexpected source project")
if value.get("source_project_revision") != "bbd0e27be08cf2f957b62f5af95669b3203b92a0":
    raise SystemExit("Quickstep hidden-navigation patch receipt has an unexpected source revision")
if value.get("source_project_tag_object") != "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e":
    raise SystemExit("Quickstep hidden-navigation patch receipt has an unexpected tag object")
if value.get("source_file") != "packages/apps/Launcher3/quickstep/src/com/android/quickstep/TouchInteractionService.java":
    raise SystemExit("Quickstep hidden-navigation patch receipt source file changed")
if value.get("source_blob_sha1") != "1cebd811f9dbc34bfacaf694232b3b6d40a709b8":
    raise SystemExit("Quickstep hidden-navigation patch receipt source blob changed")
if value.get("source_before_sha256") != "326eb47a64d92b5c394e03962220b41545026c9bf04a8eb0a4946f0190102a1b":
    raise SystemExit("Quickstep hidden-navigation patch receipt source preimage changed")
if value.get("source_after_sha256") != "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea":
    raise SystemExit("Quickstep hidden-navigation patch receipt source postimage changed")
if value.get("patch") != {
    "path": "GuestOS/navigation/quickstep-hidden-navigation.patch",
    "sha256": "bc1d3e7cef950566150cc84de250329450afb67816ff052a5c4231513c6129e5",
}:
    raise SystemExit("Quickstep hidden-navigation patch record changed")
if value.get("runtime_verified") is not False:
    raise SystemExit("Quickstep hidden-navigation patch receipt cannot claim runtime verification")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
PY
)"
QUICKSTEP_NAVIGATION_PATCH_REPORT_SHA256="$(sha256sum "$QUICKSTEP_NAVIGATION_PATCH_REPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_NAVIGATION_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep navigation patch receipt"

# A repeated build can enter with the bounded landscape-balance layer already
# applied.  Expose the exact reviewed preimages before the modern Recents and
# configuration helpers, then reapply the balance layer below.  The preparation
# helper validates the prior receipt and reverses only its exact three-file
# postimage; it does not weaken the modern helper's source contract.
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT="${PWD}/.meomeoplayer-quickstep-landscape-recents-balance.json"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_MODERN_PREP_REPORT="${PWD}/.meomeoplayer-quickstep-landscape-recents-balance-modern-prep.json"
log "preparing the pinned Quickstep landscape Recents balance layer for modern-helper reentry"
python3 "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT" \
    --aosp-root "$PWD" \
    --patch "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH" \
    --existing-report "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" \
    --report "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_MODERN_PREP_REPORT" \
    --prepare-for-modern \
    >/dev/null || die "could not prepare the Quickstep landscape Recents balance layer for modern-helper reentry"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_MODERN_PREP_REPORT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_MODERN_PREP_REPORT" ]] || die "Quickstep landscape Recents balance modern-prep receipt is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_MODERN_PREP_REPORT}"
python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_MODERN_PREP_REPORT" <<'PY' || die "Quickstep landscape Recents balance modern-prep receipt failed strict source validation"
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed Quickstep landscape Recents balance modern-prep receipt: {error}")
expected_keys = {
    "aosp_tag", "build_claim", "patch_relative", "patch_sha256", "prior_receipt_sha256",
    "runtime_claim", "schema", "source_after_sha256", "source_before_sha256",
    "source_files", "source_postimage_sha256", "source_preimage_sha256", "status", "lineage",
}
if not isinstance(value, dict) or set(value) != expected_keys:
    raise SystemExit("Quickstep landscape Recents balance modern-prep receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.quickstep-landscape-recents-balance-modern-prep.v1":
    raise SystemExit("Quickstep landscape Recents balance modern-prep receipt has an unsupported schema")
if value.get("status") not in {"not_needed", "reversed_for_modern"}:
    raise SystemExit("Quickstep landscape Recents balance modern-prep receipt has an unsupported status")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("Quickstep landscape Recents balance modern-prep receipt has an unexpected AOSP tag")
if value.get("patch_relative") != "GuestOS/navigation/quickstep-landscape-recents-balance.patch":
    raise SystemExit("Quickstep landscape Recents balance modern-prep patch path changed")
if value.get("patch_sha256") != "5841f7fbabacc896d2a6694ed61db787a43c578c6639f7af8d4f1138ceeb7791":
    raise SystemExit("Quickstep landscape Recents balance modern-prep patch hash changed")
if value.get("source_preimage_sha256") != "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07":
    raise SystemExit("Quickstep landscape Recents balance modern-prep Recents preimage changed")
if value.get("source_postimage_sha256") != "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196":
    raise SystemExit("Quickstep landscape Recents balance modern-prep Recents postimage changed")
if value.get("source_after_sha256") != value.get("source_preimage_sha256"):
    raise SystemExit("Quickstep landscape Recents balance modern-prep did not expose the Recents preimage")
if value.get("source_before_sha256") not in {
    value.get("source_preimage_sha256"), value.get("source_postimage_sha256"),
    "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90",
}:
    raise SystemExit("Quickstep landscape Recents balance modern-prep source state changed")
expected_source_files = {
    "recents_view": {
        "relative": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java",
        "preimage_sha256": "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07",
        "postimage_sha256": "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196",
    },
    "task_view": {
        "relative": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt",
        "preimage_sha256": "015848a01f86a2bcf1279bf0252e870a1f5053a77ae3a5a70fad320015286677",
        "postimage_sha256": "7d3ffb99905ecb21bdb7eb54b3465033f92096f2b13e3c48174b0ead459de91e",
    },
    "clear_all_button": {
        "relative": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt",
        "preimage_sha256": "cd26c97652b4bcf5cb75afcbf1eb5846c1e9838f4bff1de60741f039c4338e7a",
        "postimage_sha256": "56414bd06ee7fe5d0eff232c8a40d76afcbd012babb0b9b3af67a8569790ff3e",
    },
}
source_files = value.get("source_files")
if not isinstance(source_files, dict) or set(source_files) != set(expected_source_files):
    raise SystemExit("Quickstep landscape Recents balance modern-prep source file set changed")
for name, expected in expected_source_files.items():
    row = source_files.get(name)
    if not isinstance(row, dict) or set(row) != {
        "after_sha256", "before_sha256", "postimage_sha256", "preimage_sha256", "relative"
    }:
        raise SystemExit(f"Quickstep landscape Recents balance modern-prep {name} source record changed")
    for key, expected_value in expected.items():
        if row.get(key) != expected_value:
            raise SystemExit(f"Quickstep landscape Recents balance modern-prep {name} source contract changed")
    if row.get("after_sha256") != expected["preimage_sha256"]:
        raise SystemExit(f"Quickstep landscape Recents balance modern-prep {name} did not expose its preimage")
    if row.get("before_sha256") not in {
        expected["preimage_sha256"], expected["postimage_sha256"],
        "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90",
    }:
        raise SystemExit(f"Quickstep landscape Recents balance modern-prep {name} source state changed")
prior = value.get("prior_receipt_sha256")
if value.get("status") == "not_needed" and prior is not None:
    raise SystemExit("Quickstep landscape Recents balance modern-prep unexpectedly used a prior receipt")
if value.get("status") == "reversed_for_modern" and (
    not isinstance(prior, str) or len(prior) != 64 or any(character not in "0123456789abcdef" for character in prior)
):
    raise SystemExit("Quickstep landscape Recents balance modern-prep prior receipt hash is invalid")
if value.get("runtime_claim") is not False or value.get("build_claim") is not False:
    raise SystemExit("Quickstep landscape Recents balance modern-prep receipt cannot claim build or runtime verification")
if value.get("lineage") != {
    "state": "legacy_v2" if value.get("source_before_sha256") == "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90" else "current_v3",
    "predecessor_patch_relative": "GuestOS/navigation/quickstep-landscape-recents-balance-v2.patch",
    "predecessor_patch_sha256": "1a5c60a27e828223dcedf906a66af76bde018fab2e5ac2c23ba6b561837c45f8",
    "predecessor_source_postimage_sha256": "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90",
}:
    raise SystemExit("Quickstep landscape Recents balance modern-prep lineage changed")
PY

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
if value.get("schema") != "meomeoplayer.quickstep-modern-recents-patch.v2":
    raise SystemExit("Quickstep modern Recents patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied", "migrated_from_v12"}:
    raise SystemExit("Quickstep modern Recents patch receipt does not report a verified source status")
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
    "sha256": "0e8afde005e03d51dc23563aea0d5dfb017cf766941c377789d148cc53ec8992",
}:
    raise SystemExit("Quickstep modern Recents patch record does not match the reviewed patch")
if value.get("shared_ui_sources") != [
    {"path": "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java", "sha256": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5"},
    {"path": "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java", "sha256": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31"},
]:
    raise SystemExit("Quickstep modern Recents shared UI source contract changed")
if not isinstance(value.get("source_files"), list) or len(value["source_files"]) != 10:
    raise SystemExit("Quickstep modern Recents receipt must contain the reviewed ten source files")
scope = value.get("scope", {})
for key in ("font_scale_mutated_or_clamped", "platform_touch_target_shrunk", "activity_root_clipped", "software_rendering_requested"):
    if scope.get(key) is not False:
        raise SystemExit(f"Quickstep modern Recents receipt violates scope guard: {key}")
for key in ("fallback_recents_opaque_material_surface", "fallback_recents_dynamic_light_dark_surface", "fallback_recents_home_state_unchanged", "fallback_recents_empty_state_semantics_preserved", "non_finite_corner_radius_sanitized"):
    if scope.get(key) is not True:
        raise SystemExit(f"Quickstep modern Recents receipt is missing the reviewed contract: {key}")
v12_legacy = value.get("v12_legacy_patch")
if v12_legacy is not None and v12_legacy != {
    "path": "GuestOS/navigation/quickstep-modern-recents-v12.patch",
    "sha256": "973d3421ab110de00fc8247a4ac08714a2424c9dd9c1c73956d9b872cd8ec89a",
    "reverse_applied_before_current_patch": True,
}:
    raise SystemExit("Quickstep modern Recents V12 migration record changed")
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
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_STATUS" == "applied" || "$QUICKSTEP_MODERN_RECENTS_PATCH_STATUS" == "already_applied" || "$QUICKSTEP_MODERN_RECENTS_PATCH_STATUS" == "migrated_from_v12" ]] || die "Quickstep modern Recents patch did not report a verified status"
[[ "$QUICKSTEP_MODERN_RECENTS_SOURCE_REVISION" == "bbd0e27be08cf2f957b62f5af95669b3203b92a0" ]] || die "Quickstep modern Recents patch did not report the pinned source revision"
QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256="$(sha256sum "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep modern Recents patch receipt"

# Apply the source-only Quickstep configuration-preload/readiness patch after
# the hidden-navigation guard. The v8 helper requires that hidden-navigation
# composition and accepts only the exact four-file source contract. It emits
# the receipt exported into guest provenance below; it does not claim a build or
# runtime verification.
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT="${PWD}/.meomeoplayer-quickstep-config-preload-readiness-patch.json"
log "applying the pinned Quickstep configuration-preload/readiness source patch"
python3 "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT" \
    --aosp-root "$PWD" \
    --patch "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH" \
    --report "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" \
    --previous-report "$QUICKSTEP_NAVIGATION_PATCH_REPORT" \
    >/dev/null || die "could not apply the pinned Quickstep configuration-preload/readiness patch"
[[ -f "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" && ! -L "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" ]] || die "Quickstep configuration-preload/readiness patch receipt is missing or symlinked: ${QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT}"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_INFO="$(python3 - "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" "$QUICKSTEP_NAVIGATION_PATCH_REPORT" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
previous_path = Path(sys.argv[2])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed Quickstep configuration-preload/readiness patch receipt: {error}")
if previous_path.is_symlink() or not previous_path.is_file():
    raise SystemExit("required Quickstep hidden-navigation patch receipt is missing or symlinked")
try:
    previous = json.loads(previous_path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed required Quickstep hidden-navigation patch receipt: {error}")
previous_keys = {
    "aosp_tag", "patch", "runtime_verified", "schema", "source_after_sha256",
    "source_before_sha256", "source_blob_sha1", "source_file", "source_project",
    "source_project_revision", "source_project_tag_object", "status",
}
if not isinstance(previous, dict) or set(previous) != previous_keys:
    raise SystemExit("required Quickstep hidden-navigation patch receipt has unexpected fields")
if previous.get("schema") != "meomeoplayer.quickstep-hidden-navigation-patch.v1":
    raise SystemExit("required Quickstep hidden-navigation patch receipt has an unsupported schema")
if previous.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("required Quickstep hidden-navigation patch receipt does not report an applied patch")
if previous.get("source_after_sha256") != "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea":
    raise SystemExit("required Quickstep hidden-navigation patch receipt source postimage changed")

expected_keys = {
    "aosp_tag", "composition", "patch", "previous_receipt", "provenance", "runtime_verified",
    "schema", "scope", "source_after_sha256", "source_before_sha256",
    "source_blob_sha1", "source_file", "source_files", "source_project",
    "source_project_revision", "source_project_tag_object", "status",
}
if set(value) != expected_keys:
    raise SystemExit("Quickstep configuration-preload/readiness patch receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.quickstep-config-preload-readiness-patch.v8":
    raise SystemExit("Quickstep configuration-preload/readiness patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("Quickstep configuration-preload/readiness patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("Quickstep configuration-preload/readiness patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "packages/apps/Launcher3":
    raise SystemExit("Quickstep configuration-preload/readiness patch receipt has an unexpected source project")
if value.get("source_project_revision") != "bbd0e27be08cf2f957b62f5af95669b3203b92a0":
    raise SystemExit("Quickstep configuration-preload/readiness patch receipt has an unexpected source revision")
if value.get("source_project_tag_object") != "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e":
    raise SystemExit("Quickstep configuration-preload/readiness patch receipt has an unexpected source tag object")
expected_source_files = [
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/util/ActivityPreloadUtil.kt",
        "blob_sha1": "8110f27da613cb8e2715fe75a589b44bb3321850",
        "before_sha256": "7a277481790455ec61bac38b01da0f2b0d733010d277e9bb23a88d84bde7991a",
        "after_sha256": "b043614d4bcbcc47345ddcbd2cb9dafe44a396fc69875362960124a89e171122",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/OverviewCommandHelper.kt",
        "blob_sha1": "d32e1226ef3988f4b6329542f9445ff8cfcaf0a9",
        "before_sha256": "a470ee93f6a780c6b425c5c0a7a048663cea1710be946696ffcfdd70a7191169",
        "after_sha256": "46655537353915d506114f5ccfa573fd95ec70410e6de5790f793a4bd62685c9",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/TouchInteractionService.java",
        "blob_sha1": "1cebd811f9dbc34bfacaf694232b3b6d40a709b8",
        "before_sha256": "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea",
        "after_sha256": "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/AbsSwipeUpHandler.java",
        "blob_sha1": "cac4a95ded0bf599c855f45a09e8015be00a4d52",
        "before_sha256": "353ae952f6d1e90413cffc48cb4a1fe1794a593e8fd82891f8b1694ed5bfb44c",
        "after_sha256": "34fe9ee871460feb46f941b420666a464d7554956e5b31d1b8336dd24b6a7187",
    },
]
if value.get("source_files") != expected_source_files:
    raise SystemExit("Quickstep configuration-preload/readiness receipt source_files changed")
if value.get("source_file") != expected_source_files[2]["path"]:
    raise SystemExit("Quickstep configuration-preload/readiness receipt source_file changed")
if value.get("source_blob_sha1") != expected_source_files[2]["blob_sha1"]:
    raise SystemExit("Quickstep configuration-preload/readiness receipt source blob changed")
if value.get("source_before_sha256") != expected_source_files[2]["before_sha256"]:
    raise SystemExit("Quickstep configuration-preload/readiness receipt source preimage changed")
if value.get("source_after_sha256") != expected_source_files[2]["after_sha256"]:
    raise SystemExit("Quickstep configuration-preload/readiness receipt source postimage changed")
if value.get("patch") != {
    "path": "GuestOS/navigation/quickstep-config-preload-readiness.patch",
    "sha256": "1a31600b8746e22d984a1dd47ecba5886f00fb6f7419d8ae0a9f5a2b4b6ad16e",
}:
    raise SystemExit("Quickstep configuration-preload/readiness patch record changed")
if value.get("provenance") != {
    "path": "GuestOS/navigation/quickstep-config-preload-readiness.provenance.json",
    "sha256": "42b7767113b7ca0bfe876acf3488e08febe9fd47f8402233e8eac981b907ed14",
}:
    raise SystemExit("Quickstep configuration-preload/readiness provenance record changed")
if value.get("composition") != {
    "required_previous_helper": {
        "path": "GuestOS/navigation/apply-quickstep-hidden-navigation.py",
        "sha256": "0fcae636eb9cb53c0b66b8359f771517bbc67bdd0b54ea4e0890888d3f55a41d",
    },
    "required_previous_patch": {
        "path": "GuestOS/navigation/quickstep-hidden-navigation.patch",
        "sha256": "bc1d3e7cef950566150cc84de250329450afb67816ff052a5c4231513c6129e5",
    },
    "required_previous_source_sha256": "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea",
    "required_previous_receipt": {
        "schema": "meomeoplayer.quickstep-hidden-navigation-patch.v1",
        "keys": [
            "aosp_tag", "patch", "runtime_verified", "schema",
            "source_after_sha256", "source_before_sha256", "source_blob_sha1",
            "source_file", "source_project", "source_project_revision",
            "source_project_tag_object", "status",
        ],
        "status": ["applied", "already_applied"],
        "source_after_sha256": "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea",
        "runtime_verified": False,
        "explicit_argument": "--previous-report",
        "dynamic_report_hash_not_pinned": True,
    },
    "combined_source_after_sha256": "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45",
}:
    raise SystemExit("Quickstep configuration-preload/readiness composition changed")
expected_previous_receipt = {
    "schema": previous["schema"],
    "status": previous["status"],
    "source_after_sha256": previous["source_after_sha256"],
    "sha256": hashlib.sha256(previous_path.read_bytes()).hexdigest(),
}
if set(value["previous_receipt"]) != set(expected_previous_receipt) or value["previous_receipt"] != expected_previous_receipt:
    raise SystemExit("Quickstep configuration-preload/readiness previous_receipt is not bound to the actual hidden-navigation receipt")
if value.get("scope") != {
    "dedicated_config_preload_path": "only unhandled density/font-scale RecentsActivity path",
    "boot_home_overview_gate_preserved_outside_config_path": True,
    "readiness_callback": "ContextTracker reports a different RecentsActivity container with matching density/fontScale",
    "replacement_container_started_required": True,
    "replacement_started_event": "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)",
    "same_container_is_never_ready": True,
    "direct_state_recheck": True,
    "configuration_recreation_preserves_animation_handler": True,
    "ordinary_destroy_invalidates_animation_handler": True,
    "destroy_classification_log": "AbsSwipeUpHandler changingConfigurations/handlerPreserved",
    "rapid_configuration_updates_retarget_pending": True,
    "generation_diagnostics": True,
    "existing_command_timeout_ms": 5000,
    "arbitrary_delay_poll_retry": False,
    "runtime_cached_process_behavior_masked": False,
    "runtime_mutation_or_tested": False,
    "pending_overview_command_uses_native_foreground_request": True,
    "native_foreground_request_waits_for_latest_generation": True,
    "blind_recents_activity_recreate": False,
    "existing_lifecycle_path": [
        "src/com/android/launcher3/BaseActivity.java",
        "src/com/android/launcher3/util/ContextTracker.java",
        "quickstep/src/com/android/quickstep/BaseContainerInterface.java",
        "quickstep/src/com/android/quickstep/FallbackActivityInterface.java",
        "quickstep/src/com/android/quickstep/RecentsActivity.java",
        "quickstep/src/com/android/quickstep/views/RecentsViewContainer.java",
        "quickstep/src/com/android/quickstep/OverviewComponentObserver.java",
        "quickstep/src/com/android/quickstep/TouchInteractionService.java",
        "quickstep/src/com/android/quickstep/util/ContextInitListener.java",
        "quickstep/src/com/android/quickstep/util/ActivityPreloadUtil.kt",
        "quickstep/src/com/android/quickstep/OverviewCommandHelper.kt",
    ],
}:
    raise SystemExit("Quickstep configuration-preload/readiness scope changed")
if value.get("runtime_verified") is not False:
    raise SystemExit("Quickstep configuration-preload/readiness receipt cannot claim runtime verification")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
PY
)" || die "Quickstep configuration-preload/readiness patch receipt failed strict source validation"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_STATUS=""
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_STATUS="$value" ;;
        source_revision) QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_REVISION="$value" ;;
    esac
done <<< "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_INFO"
[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_STATUS" == "applied" || "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_STATUS" == "already_applied" ]] || die "Quickstep configuration-preload/readiness patch did not report a verified status"
[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_REVISION" == "bbd0e27be08cf2f957b62f5af95669b3203b92a0" ]] || die "Quickstep configuration-preload/readiness patch did not report the pinned source revision"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_SHA256="$(sha256sum "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep configuration-preload/readiness patch receipt"

# Reapply the bounded landscape tablet Recents group-balance source patch after
# the modern Recents and configuration-preload helpers.  On repeat builds this
# is the exact second half of the preimage boundary above.  The helper is a
# three-file source contract; its receipt is retained and revalidated at the
# package boundary, while neither this step nor the receipt claims a build or
# runtime result.
log "applying the pinned Quickstep landscape Recents balance source patch"
python3 "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT" \
    --aosp-root "$PWD" \
    --patch "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH" \
    --report "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" \
    >/dev/null || die "could not apply the pinned Quickstep landscape Recents balance patch"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" ]] || die "Quickstep landscape Recents balance patch receipt is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT}"
python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY' || die "Quickstep landscape Recents balance patch receipt failed strict source validation"
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed Quickstep landscape Recents balance patch receipt: {error}")
expected_keys = {
    "aosp_tag", "build_claim", "patch_relative", "patch_sha256", "policy",
    "runtime_claim", "schema", "source_after_sha256", "source_before_sha256",
    "source_files", "source_postimage_sha256", "source_preimage_sha256",
    "source_relative", "status", "lineage",
}
if set(value) != expected_keys:
    raise SystemExit("Quickstep landscape Recents balance patch receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.quickstep-landscape-recents-balance.v3":
    raise SystemExit("Quickstep landscape Recents balance patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("Quickstep landscape Recents balance patch receipt does not report an applied source patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("Quickstep landscape Recents balance patch receipt has an unexpected AOSP tag")
if value.get("source_relative") != "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java":
    raise SystemExit("Quickstep landscape Recents balance source path changed")
if value.get("source_preimage_sha256") != "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07":
    raise SystemExit("Quickstep landscape Recents balance source preimage changed")
if value.get("source_postimage_sha256") != "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196":
    raise SystemExit("Quickstep landscape Recents balance source postimage changed")
if value.get("source_after_sha256") != value.get("source_postimage_sha256"):
    raise SystemExit("Quickstep landscape Recents balance receipt does not report the reviewed postimage")
if value.get("source_before_sha256") not in {
    value.get("source_preimage_sha256"), value.get("source_postimage_sha256")
}:
    raise SystemExit("Quickstep landscape Recents balance receipt has an unknown preimage state")
expected_source_files = {
    "recents_view": {
        "relative": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java",
        "preimage_sha256": "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07",
        "postimage_sha256": "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196",
    },
    "task_view": {
        "relative": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt",
        "preimage_sha256": "015848a01f86a2bcf1279bf0252e870a1f5053a77ae3a5a70fad320015286677",
        "postimage_sha256": "7d3ffb99905ecb21bdb7eb54b3465033f92096f2b13e3c48174b0ead459de91e",
    },
    "clear_all_button": {
        "relative": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt",
        "preimage_sha256": "cd26c97652b4bcf5cb75afcbf1eb5846c1e9838f4bff1de60741f039c4338e7a",
        "postimage_sha256": "56414bd06ee7fe5d0eff232c8a40d76afcbd012babb0b9b3af67a8569790ff3e",
    },
}
source_files = value.get("source_files")
if not isinstance(source_files, dict) or set(source_files) != set(expected_source_files):
    raise SystemExit("Quickstep landscape Recents balance source file set changed")
for name, expected in expected_source_files.items():
    row = source_files.get(name)
    if not isinstance(row, dict) or set(row) != {
        "after_sha256", "before_sha256", "postimage_sha256", "preimage_sha256", "relative"
    }:
        raise SystemExit(f"Quickstep landscape Recents balance {name} source record changed")
    if any(row.get(key) != value for key, value in expected.items()):
        raise SystemExit(f"Quickstep landscape Recents balance {name} source contract changed")
    if row.get("before_sha256") not in {
        row.get("preimage_sha256"), row.get("postimage_sha256")
    } or row.get("after_sha256") != row.get("postimage_sha256"):
        raise SystemExit(f"Quickstep landscape Recents balance {name} source state changed")
if value.get("patch_relative") != "GuestOS/navigation/quickstep-landscape-recents-balance.patch":
    raise SystemExit("Quickstep landscape Recents balance patch path changed")
if value.get("patch_sha256") != "5841f7fbabacc896d2a6694ed61db787a43c578c6639f7af8d4f1138ceeb7791":
    raise SystemExit("Quickstep landscape Recents balance patch hash changed")
if value.get("policy") != {
    "show_as_grid_required": True,
    "grid_only_required": True,
    "tablet_required": True,
    "landscape_required": True,
    "large_task_disables_balance": True,
    "group_must_fit_grid": True,
    "phone_portrait_density_font_scale_unchanged": True,
    "snapped_and_clear_all_reference_edges_shift_together": True,
}:
    raise SystemExit("Quickstep landscape Recents balance policy changed")
if value.get("runtime_claim") is not False or value.get("build_claim") is not False:
    raise SystemExit("Quickstep landscape Recents balance receipt cannot claim build or runtime verification")
if value.get("lineage") != {
    "migration_required": True,
    "predecessor_patch_relative": "GuestOS/navigation/quickstep-landscape-recents-balance-v2.patch",
    "predecessor_patch_sha256": "1a5c60a27e828223dcedf906a66af76bde018fab2e5ac2c23ba6b561837c45f8",
    "predecessor_source_postimage_sha256": "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90",
}:
    raise SystemExit("Quickstep landscape Recents balance receipt lineage changed")
PY
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_STATUS="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

print(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["status"])
PY
)"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_STATUS" == "applied" || "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_STATUS" == "already_applied" ]] || die "Quickstep landscape Recents balance patch did not report a verified status"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_BEFORE_SHA256="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

print(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["source_before_sha256"])
PY
)"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_AFTER_SHA256="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

print(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["source_after_sha256"])
PY
)"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PREIMAGE_SHA256" || "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance receipt source preimage state changed"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_AFTER_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance receipt source postimage changed"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PATH="$PWD/$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PATH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PATH" ]] || die "Quickstep landscape Recents balance source is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PATH}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PATH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance source postimage changed after helper receipt: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_BEFORE_SHA256="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

print(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["source_files"]["task_view"]["before_sha256"])
PY
)"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_AFTER_SHA256="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

print(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["source_files"]["task_view"]["after_sha256"])
PY
)"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PREIMAGE_SHA256" || "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance receipt TaskView preimage state changed"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_AFTER_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance receipt TaskView postimage changed"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PATH="$PWD/$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PATH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PATH" ]] || die "Quickstep landscape Recents balance TaskView source is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PATH}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PATH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance TaskView postimage changed after helper receipt: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_BEFORE_SHA256="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

print(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["source_files"]["clear_all_button"]["before_sha256"])
PY
)"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_AFTER_SHA256="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

print(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["source_files"]["clear_all_button"]["after_sha256"])
PY
)"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PREIMAGE_SHA256" || "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance receipt ClearAllButton preimage state changed"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_AFTER_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance receipt ClearAllButton postimage changed"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PATH="$PWD/$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PATH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PATH" ]] || die "Quickstep landscape Recents balance ClearAllButton source is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PATH}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PATH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents balance ClearAllButton postimage changed after helper receipt: ${QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep landscape Recents balance patch receipt"

# Capture Recents guard inputs and settled geometry through the existing
# TouchInteractionService dump path. This source-only layer is applied after
# the balance/config helpers and has no continuous logging or layout mutation.
log "applying the pinned Quickstep landscape Recents diagnostics source patch"
python3 "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT" \
    --aosp-root "$PWD" \
    --patch "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH" \
    --report "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" \
    >/dev/null || die "could not apply the pinned Quickstep landscape Recents diagnostics source patch"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" ]] || die "Quickstep landscape Recents diagnostics patch receipt is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT}"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_INFO="$(python3 - "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" \
    "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256" \
    "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_PREIMAGE_SHA256" \
    "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_POSTIMAGE_SHA256" \
    "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_PREIMAGE_SHA256" \
    "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_POSTIMAGE_SHA256" <<'PY' || die "Quickstep landscape Recents diagnostics patch receipt failed strict source validation"
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed Quickstep landscape Recents diagnostics receipt: {error}")
expected_keys = {
    "aosp_tag", "build_claim", "diagnostic_only", "patch_relative", "patch_sha256",
    "policy", "runtime_claim", "schema", "source_after_sha256", "source_before_sha256",
    "source_files", "status",
}
if not isinstance(value, dict) or set(value) != expected_keys:
    raise SystemExit("Quickstep landscape Recents diagnostics receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.quickstep-landscape-recents-diagnostics.v1":
    raise SystemExit("Quickstep landscape Recents diagnostics receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("Quickstep landscape Recents diagnostics patch did not report an applied status")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("Quickstep landscape Recents diagnostics receipt has an unexpected AOSP tag")
if value.get("patch_relative") != "GuestOS/navigation/quickstep-landscape-recents-diagnostics.patch":
    raise SystemExit("Quickstep landscape Recents diagnostics patch path changed")
if value.get("patch_sha256") != sys.argv[2]:
    raise SystemExit("Quickstep landscape Recents diagnostics patch hash changed")
if value.get("diagnostic_only") is not True or value.get("runtime_claim") is not False or value.get("build_claim") is not False:
    raise SystemExit("Quickstep landscape Recents diagnostics receipt cannot claim build or runtime verification")
expected_sources = {
    "recents_view": (sys.argv[3], sys.argv[4]),
    "touch_interaction_service": (sys.argv[5], sys.argv[6]),
}
source_files = value.get("source_files")
if not isinstance(source_files, dict) or set(source_files) != set(expected_sources):
    raise SystemExit("Quickstep landscape Recents diagnostics source file set changed")
for name, (preimage, postimage) in expected_sources.items():
    row = source_files.get(name)
    if not isinstance(row, dict):
        raise SystemExit(f"Quickstep landscape Recents diagnostics source row malformed: {name}")
    if row.get("preimage_sha256") != preimage or row.get("postimage_sha256") != postimage:
        raise SystemExit(f"Quickstep landscape Recents diagnostics source contract changed: {name}")
    if row.get("after_sha256") != postimage or row.get("before_sha256") not in {preimage, postimage}:
        raise SystemExit(f"Quickstep landscape Recents diagnostics source state changed: {name}")
print(f"status={value['status']}")
print(f"source_before_sha256={value['source_before_sha256']}")
print(f"source_after_sha256={value['source_after_sha256']}")
PY
)"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_STATUS=""
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_BEFORE_SHA256=""
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_AFTER_SHA256=""
while IFS='=' read -r key value; do
    case "$key" in
        status) QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_STATUS="$value" ;;
        source_before_sha256) QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_BEFORE_SHA256="$value" ;;
        source_after_sha256) QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_AFTER_SHA256="$value" ;;
    esac
done <<< "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_INFO"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_AFTER_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents diagnostics receipt Recents postimage changed"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_PREIMAGE_SHA256" || "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_BEFORE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents diagnostics receipt Recents preimage state changed"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PATH="$PWD/packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PATH="$PWD/packages/apps/Launcher3/quickstep/src/com/android/quickstep/TouchInteractionService.java"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PATH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PATH" ]] || die "Quickstep landscape Recents diagnostics Recents source is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PATH}"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PATH" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PATH" ]] || die "Quickstep landscape Recents diagnostics TouchInteractionService source is missing or symlinked: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PATH}"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PATH" | awk '{print $1}')"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PATH" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents diagnostics Recents source postimage changed after helper receipt: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_SHA256}"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_POSTIMAGE_SHA256" ]] || die "Quickstep landscape Recents diagnostics TouchInteractionService postimage changed after helper receipt: ${QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_SHA256}"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the Quickstep landscape Recents diagnostics patch receipt"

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
if report.get("status") not in {"restored", "migrated", "already_preimage", "not_applied"}:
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
SYSTEMUI_COMPACT_QS_PATCH_INFO="$(python3 - "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed SystemUI compact QS patch receipt: {error}")

expected_source_files = [
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/composefragment/QSFragmentCompose.kt",
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "95d04d049fdc5dc693ec9e9d8e11995e61cbd0bcc1dd5d504f1c438c5a714a7d",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/PaginatedGridLayout.kt",
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "ba192ee35a4cda47c1c51f8c92ae1167d551df3fbfb6f215ff7fc001fe6a4b3c",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt",
        "blob_sha1": "1d254bff91a38ef492e19193fbbd226d3871fc9e",
        "before_sha256": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
    },
    {
        "path": "frameworks/base/packages/SystemUI/res/values/dimens.xml",
        "blob_sha1": "db7d27110a888627d97a58f4f790062a4185ed8b",
        "before_sha256": "cf3403d84e5bb30680a60018f10914bb9c047c62de1417435de0de88d58c427d",
        "after_sha256": "eab0d827c1427cb881c6bde5d938adba734829de7a4788d17b770415b17d851a",
    },
]
expected_layout = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "natural_cross_axis_height_in_outer_vertical_scroll",
    "pager_intrinsic_height_measurement": "horizontal_pager_explicit_infinite_cross_axis_with_natural_delegate",
    "pager_page_height_policy": "delegate_intrinsic_rows_with_72dp_minimum",
    "pager_required_height_overrides_viewport": True,
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "tile_height_policy": "heightIn_minimum_72dp_intrinsic_content",
    "tile_height_components": ["TileContainer", "LargeStaticTile"],
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
    "compact_top_spacing_dp": 4,
    "compact_section_spacing_dp": 4,
    "compact_brightness_thumb_height_dp": 48,
    "compact_spacing_selection": "meomeo_qs_compact_top_spacing_and_section_spacing_resources",
}
expected_composition = {
    "required_order": [
        "volume-panel-accessibility",
        "compact-qs",
        "compact-notification-width",
        "continuous-corners",
    ],
    "continuous_corners_tile_contract": {
        "patch_sha256": "545740e56dee8f97fc6af07a5ee508127184d39df608925617e962327ec078d2",
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt",
        "preimage_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
        "postimage_sha256": "e829368f490dfc1adaa5271f90b5cbaf1274b0b5b6c9f5bbcd806d50946a4c8d",
    },
    "unknown_or_mixed_state": "reject",
    "forward_reverse_fuzz": 0,
}
if value.get("schema") != "meomeoplayer.android16-systemui-compact-qs-patch.v1":
    raise SystemExit("SystemUI compact QS patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("SystemUI compact QS patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("SystemUI compact QS patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "frameworks/base":
    raise SystemExit("SystemUI compact QS patch receipt has an unexpected source project")
if value.get("source_project_revision") != "45034f0663f960d9ee5fb0a101a4732b71f6e2f4":
    raise SystemExit("SystemUI compact QS patch receipt has an unexpected source revision")
if value.get("patch") != {
    "path": "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch",
    "sha256": "0deab4275ccc2c333c0a1562c944ee629371af4f31138ff508a6aaadc90ad5c7",
}:
    raise SystemExit("SystemUI compact QS patch record does not match the reviewed patch")
if value.get("source_files") != expected_source_files:
    raise SystemExit("SystemUI compact QS patch source_files do not match the reviewed 4-file contract")
if value.get("layout_contract") != expected_layout:
    raise SystemExit("SystemUI compact QS patch layout contract does not match the reviewed contract")
if value.get("composition") != expected_composition:
    raise SystemExit("SystemUI compact QS patch composition does not match the reviewed contract")
if value.get("source_inventory_roles") != {
    "patch": "systemui-compact-qs-patch",
    "helper": "systemui-compact-qs-patch-script",
    "checkout_report": "systemui-compact-qs-patch-report",
    "exported_report": "systemui-compact-qs-patch-report-export",
}:
    raise SystemExit("SystemUI compact QS patch source inventory roles do not match the reviewed contract")
if value.get("runtime_verified") is not False:
    raise SystemExit("SystemUI compact QS patch receipt cannot claim runtime verification")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
PY
)" || die "SystemUI compact QS patch receipt failed strict source validation"
SYSTEMUI_COMPACT_QS_PATCH_STATUS=""
SYSTEMUI_COMPACT_QS_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_COMPACT_QS_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_COMPACT_QS_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_COMPACT_QS_PATCH_INFO"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_STATUS" == "applied" || "$SYSTEMUI_COMPACT_QS_PATCH_STATUS" == "already_applied" ]] || die "SystemUI compact QS patch receipt did not report a verified status"
[[ "$SYSTEMUI_COMPACT_QS_SOURCE_REVISION" == "45034f0663f960d9ee5fb0a101a4732b71f6e2f4" ]] || die "SystemUI compact QS patch receipt did not report the pinned source revision"

# These release values select implementations in the pinned Android 16 tree,
# including resources introduced by the compact-QS source patch above.  Run the
# strict overlay/resource validators only after that patch has materialized its
# four-file source contract, while still keeping the gate before any Ninja
# target or generated-overlay staging.
log "validating product SystemUI resources and staging Expressive release values"
python3 "$SYSTEMUI_OVERLAY_VALIDATOR" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/phosphor/validate-phosphor.py" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/rectangular-profile/validate-rectangular-profile.py" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/statusbar/validate-statusbar-accessibility.py" --aosp-root "$AOSP_ROOT"
python3 "${REPO_ROOT}/GuestOS/systemui/stage-releaseflags.py" --aosp-root "$AOSP_ROOT"

# Apply the finite Quick Settings expansion guard after the compact QS source
# patch. The helper is pinned to the same frameworks/base revision and validates
# the exact one-file before/after contract, so this gate cannot silently accept
# a mixed or manually edited SystemUI tree. It is source-only evidence; build
# and boot/runtime verification remain separate acceptance gates.
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-finite-qs-expansion-patch.json"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_INFO="$(python3 "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH" \
    --report "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT")" || die "could not apply the pinned SystemUI finite QS expansion patch"
[[ -f "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" && ! -L "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" ]] || die "SystemUI finite QS expansion patch receipt is missing or symlinked: ${SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT}"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_INFO="$(python3 - "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed SystemUI finite QS expansion patch receipt: {error}")

expected_source_file = {
    "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/shade/QuickSettingsControllerImpl.java",
    "blob_sha1": "9391d2785473e75e3ecade6605043cda83bfe227",
    "before_sha256": "05f36a630af185097361dcf1b61d59f1be7c024ee8800dac62ef36f71fb043ee",
    "after_sha256": "056d7e7d7a5c8f066875efad4b8949b4af1c8a4161ba5bb208fffec40a64cb6b",
}
expected_contract = {
    "consumer": "QuickSettingsControllerImpl.computeExpansionFraction and setExpansionHeight",
    "zero_length_range_guard": "mMaxExpansionHeight - mMinExpansionHeight <= 0",
    "collapsed_outer_shade_result": "0 when mShadeExpandedFraction <= 0 or mShadeExpandedHeight <= 0",
    "expanded_outer_shade_result": "1 only when maxHeight > 0, mShadeExpandedFraction > 0, mShadeExpandedHeight > 0, (mShadeExpandedFraction >= 1 or isExpandImmediate), and not mAnimatingHiddenFromCollapsed",
    "zero_length_logical_qs_expansion": "promote only when maxHeight > 0 and shade is fully expanded (fraction >= 1) or isExpandImmediate, with positive shade height",
    "zero_length_logical_qs_collapse": "collapse when the outer shade is closed or the zero-range expansion intent is absent",
    "equal_height_state_recomputed": True,
    "hidden_animation_result": "0 before zero-length range guard",
    "positive_range_expression": "Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange)",
    "positive_range_state_transition_unchanged": True,
    "overscroll_guard_unchanged": True,
    "doze_guard_unchanged": True,
    "animating_away_guard_unchanged": True,
    "normal_range_unchanged": True,
    "font_scale_clamped": False,
    "finite_height_invariant": True,
    "nonfinite_height_policy": "NaN or infinity uses the full zero-range max, otherwise the finite current height or min height",
    "nonfinite_positive_range_fraction": "0",
    "renderer_changed": False,
}
expected_roles = {
    "patch": "systemui-finite-qs-expansion-patch",
    "helper": "systemui-finite-qs-expansion-patch-script",
    "checkout_report": "systemui-finite-qs-expansion-patch-report",
    "exported_report": "systemui-finite-qs-expansion-patch-report-export",
}
if value.get("schema") != "meomeoplayer.android16-systemui-finite-qs-expansion-patch.v2":
    raise SystemExit("SystemUI finite QS expansion patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied", "migrated_legacy_after", "migrated_v26_after"}:
    raise SystemExit("SystemUI finite QS expansion patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("SystemUI finite QS expansion patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "frameworks/base":
    raise SystemExit("SystemUI finite QS expansion patch receipt has an unexpected source project")
if value.get("source_project_revision") != "45034f0663f960d9ee5fb0a101a4732b71f6e2f4":
    raise SystemExit("SystemUI finite QS expansion patch receipt has an unexpected source revision")
if value.get("patch") != {
    "path": "GuestOS/systemui/patches/android-16.0.0_r4-finite-qs-expansion.patch",
    "sha256": "e64ed77020bde5f47e9c8b5d28588209db5de1b599d6c5c2dea85e672cd34fb5",
}:
    raise SystemExit("SystemUI finite QS expansion patch record does not match the reviewed patch")
if value.get("source_file") != expected_source_file:
    raise SystemExit("SystemUI finite QS expansion source_file does not match the reviewed one-file contract")
if value.get("contract") != expected_contract:
    raise SystemExit("SystemUI finite QS expansion contract does not match the reviewed guard")
if value.get("migration") != {
    "legacy_source_after_sha256": "2d2393c8e57ba4ce43d38ed64bd644c552e1320049c6ae25f3b9e8afa58284ce",
    "patch_sha256": "8c4142f04e31f988ac480b3f93249af3ee1ce3ce83ca9208727950d9fee849ff",
    "predecessor_source_after_sha256": "d83c0d2e9df60c4d1a1dde496a19006cce6b2aea60f5ac9acdc4241bffa1da39",
    "predecessor_patch_sha256": "f22b496179a8e617bb0ac0bf822f7e1e21db99f84f4c6d72819e4d09ccf282ff",
    "strict": True,
}:
    raise SystemExit("SystemUI finite QS expansion migration contract does not match the reviewed successor")
if value.get("source_inventory_roles") != expected_roles:
    raise SystemExit("SystemUI finite QS expansion source inventory roles do not match the reviewed contract")
if value.get("runtime_verified") is not False:
    raise SystemExit("SystemUI finite QS expansion patch receipt cannot claim runtime verification")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
PY
)" || die "SystemUI finite QS expansion patch receipt failed strict source validation"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS=""
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_INFO"
[[ "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS" == "applied" || "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS" == "already_applied" || "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS" == "migrated_legacy_after" || "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS" == "migrated_v26_after" ]] || die "SystemUI finite QS expansion patch did not report a verified status"
[[ "$SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_REVISION" == "45034f0663f960d9ee5fb0a101a4732b71f6e2f4" ]] || die "SystemUI finite QS expansion patch receipt did not report the pinned source revision"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI finite QS expansion patch receipt"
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
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/ui/MeoMeoContinuousCornerShape.kt", "1e88f736c9475db845d135765970a297192d9e552d402fce53bab8ecda3364f5"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt", "e829368f490dfc1adaa5271f90b5cbaf1274b0b5b6c9f5bbcd806d50946a4c8d"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/ExpandableOutlineView.java", "b08a9e3d955107b88c978e817ab5af98abbda2a8d6eb37cf81480f4a153ec8c2"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationBackgroundView.java", "f1117417a4fa4f848edfd06a4e6cb834e428c50f7573c50ad87b63faf9bde360"),
    ("frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/NotificationStackScrollLayout.java", "b1e324b417f9a7caf35c3d02f225cb1713d84324553bf549e0d910d6a88125f8"),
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
if value.get("patch") != {"path": "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch", "sha256": "545740e56dee8f97fc6af07a5ee508127184d39df608925617e962327ec078d2"}:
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
expected_footer_successor_files = list(expected_files)
expected_footer_successor_files[0] = (
    expected_footer_successor_files[0][0],
    "9791c80d2e745a630e3a3429d0beb332987d977a8608e400df92353a9dcbe2e5",
)
expected_source_file_variants = [
    [{"path": path, "sha256": digest} for path, digest in variant]
    for variant in (expected_files, expected_footer_successor_files)
]
if value.get("source_files") not in expected_source_file_variants:
    raise SystemExit(
        "SystemUI continuous-corners patch source_files do not match the reviewed "
        "11-file post-image or exact footer-successor contract"
    )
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

# Apply the bounded footer-width correction after continuous-corners. The
# footer helper accepts the continuous-corners FooterActions.kt postimage as
# its exact preimage, then emits a source-only receipt. The dedicated
# validator runs before any Ninja target and binds the resulting AOSP source,
# resource values and native 48dp interaction floor.
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT="${AOSP_ROOT}/.meomeoplayer-systemui-compact-qs-footer-patch.json"
log "applying the pinned SystemUI compact QS footer source patch after continuous-corners"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_INFO="$(python3 "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT" \
    --aosp-root "$AOSP_ROOT" \
    --patch "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH" \
    --report "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT")" || die "could not apply the pinned SystemUI compact QS footer patch"
[[ -f "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT" ]] || die "SystemUI compact QS footer patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT}"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_STATUS=""
SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_REVISION=""
while IFS='=' read -r key value; do
    case "$key" in
        status) SYSTEMUI_COMPACT_QS_FOOTER_PATCH_STATUS="$value" ;;
        source_revision) SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_REVISION="$value" ;;
    esac
done <<< "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_INFO"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_STATUS" == "applied" || "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_STATUS" == "already_applied" ]] || die "SystemUI compact QS footer patch did not report a verified status"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_REVISION" == "45034f0663f960d9ee5fb0a101a4732b71f6e2f4" ]] || die "SystemUI compact QS footer patch did not report the pinned source revision"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "could not hash the SystemUI compact QS footer patch receipt"
python3 - "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT" <<'PY' || die "SystemUI compact QS footer patch receipt failed strict source validation"
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    value = json.loads(path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"malformed SystemUI compact QS footer patch receipt: {error}")

expected_keys = {
    "aosp_tag",
    "application_order",
    "layout_contract",
    "patch",
    "runtime_verified",
    "schema",
    "source_files",
    "source_project",
    "source_project_revision",
    "status",
}
if set(value) != expected_keys:
    raise SystemExit("SystemUI compact QS footer patch receipt has unexpected fields")
if value.get("schema") != "meomeoplayer.android16-systemui-compact-qs-footer-patch.v1":
    raise SystemExit("SystemUI compact QS footer patch receipt has an unsupported schema")
if value.get("status") not in {"applied", "already_applied"}:
    raise SystemExit("SystemUI compact QS footer patch receipt does not report an applied patch")
if value.get("aosp_tag") != "android-16.0.0_r4":
    raise SystemExit("SystemUI compact QS footer patch receipt has an unexpected AOSP tag")
if value.get("source_project") != "frameworks/base":
    raise SystemExit("SystemUI compact QS footer patch receipt has an unexpected source project")
if value.get("source_project_revision") != "45034f0663f960d9ee5fb0a101a4732b71f6e2f4":
    raise SystemExit("SystemUI compact QS footer patch receipt has an unexpected source revision")
if value.get("application_order") != ["compact-qs", "continuous-corners", "compact-qs-footer-accessibility"]:
    raise SystemExit("SystemUI compact QS footer patch receipt application order changed")
if value.get("patch") != {
    "path": "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-footer-accessibility.patch",
    "sha256": "91c5e8e750c3e61ec80954f1461771fd91e900e76b6653e2fffc614aa7b816be",
}:
    raise SystemExit("SystemUI compact QS footer patch record does not match the reviewed patch")
if value.get("source_files") != [
    {
        "path": "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt",
        "before_sha256": "eb1143e135a7e28572192249dc06ee7b0c7f03a49bfe6c544e2767a212ac68b7",
        "after_sha256": "9791c80d2e745a630e3a3429d0beb332987d977a8608e400df92353a9dcbe2e5",
    }
]:
    raise SystemExit("SystemUI compact QS footer patch receipt source_files changed")
if value.get("layout_contract") != {
    "footer_action_button_dp": 48,
    "footer_actions_height_dp": 60,
    "footer_text_row_width": "finite_parent_width",
    "weighted_text_ellipsis": True,
    "native_animated_content_preserved": True,
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "navigation_touched": False,
}:
    raise SystemExit("SystemUI compact QS footer patch receipt layout contract changed")
if value.get("runtime_verified") is not False:
    raise SystemExit("SystemUI compact QS footer patch receipt cannot claim runtime verification")
print(f"status={value['status']}")
print(f"source_revision={value['source_project_revision']}")
PY
log "validating product SystemUI compact QS footer source and overlay contract"
python3 "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR" --aosp-root "$AOSP_ROOT" || die "SystemUI compact QS footer validator failed before build"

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

# Goldfish reads this knob while BoardConfigCommon.mk expands the filesystem
# assignments. Export it before lunch, rather than relying on product-file
# parsing order. Its fstab already contains EROFS/ext4 first-stage alternatives.
export EMULATOR_RO_PARTITION_FS=erofs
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

# An accepted source edit is not proof that Kati selected the intended image
# format. Refuse an ext4 fallback before spending time on the image build.
for filesystem_variable in \
    BOARD_SYSTEMIMAGE_FILE_SYSTEM_TYPE \
    BOARD_PRODUCTIMAGE_FILE_SYSTEM_TYPE \
    BOARD_SYSTEM_EXTIMAGE_FILE_SYSTEM_TYPE \
    BOARD_VENDORIMAGE_FILE_SYSTEM_TYPE; do
    filesystem_value="$(aosp_with_nounset_disabled get_build_var "$filesystem_variable")" \
        || die "could not read ${filesystem_variable}"
    [[ "$filesystem_value" == erofs ]] \
        || die "${filesystem_variable} must be erofs, observed ${filesystem_value}"
done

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

# Reuse compiled objects, but rebuild the installed product trees. AOSP's
# incremental removed-file sweep can leave symlinks under an overridden app
# (for example DeviceAsWebcam/lib/arm64) after its APK and JNI target disappear.
# Those stale entries must not enter a filesystem image or distribution audit.
# This checkout contains factory build outputs, never a running user's AVD.
log "cleaning installed product outputs while retaining compiled build objects"
if ! aosp_with_nounset_disabled m installclean; then
    die "AOSP installed-product cleanup failed"
fi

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

# Bind the completed image metadata too: a stale or ignored board setting must
# not be reported as a compressed guest just because the source requested it.
python3 - "${PRODUCT_OUT}/misc_info.txt" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
if path.is_symlink() or not path.is_file():
    raise SystemExit("Missing regular image filesystem metadata")
values = dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
for partition in ("system", "product", "system_ext", "vendor"):
    key = partition + "_fs_type"
    if values.get(key) != "erofs":
        raise SystemExit(f"Built {key} must be erofs, observed {values.get(key)!r}")
print("Built read-only filesystem metadata: EROFS for system/product/system_ext/vendor")
PY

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

QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT="$PRODUCT_OUT/$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_NAME"
[[ -f "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" && ! -L "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" ]] || die "Quickstep config preload readiness patch receipt is missing or a symlink: $QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT"
[[ ! -L "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT" ]] || die "refusing a symlink at the Quickstep config preload readiness patch export path: $QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT"
cp -- "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT"
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT_SHA256="$(sha256sum "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT_SHA256" == "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_SHA256" ]] || die "Quickstep config preload readiness patch export receipt does not match the checkout receipt"

QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT="$PRODUCT_OUT/$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_NAME"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" ]] || die "Quickstep landscape Recents balance patch receipt is missing or a symlink: $QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT"
[[ ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT" ]] || die "refusing a symlink at the Quickstep landscape Recents balance patch export path: $QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT"
cp -- "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT"
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_SHA256" ]] || die "Quickstep landscape Recents balance patch export receipt does not match the checkout receipt"

QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT="$PRODUCT_OUT/$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_NAME"
[[ -f "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" && ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" ]] || die "Quickstep landscape Recents diagnostics patch receipt is missing or a symlink: $QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT"
[[ ! -L "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT" ]] || die "refusing a symlink at the Quickstep landscape Recents diagnostics patch export path: $QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT"
cp -- "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT"
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT_SHA256="$(sha256sum "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT" | awk '{print $1}')"
[[ "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT_SHA256" == "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_SHA256" ]] || die "Quickstep landscape Recents diagnostics patch export receipt does not match the checkout receipt"

SYSTEMUI_COMPACT_QS_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-systemui-compact-qs-patch.json"
[[ -f "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" ]] || die "SystemUI compact QS patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_QS_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI compact QS patch export path: ${SYSTEMUI_COMPACT_QS_PATCH_EXPORT}"
cp -- "$SYSTEMUI_COMPACT_QS_PATCH_REPORT" "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT"
SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256" == "$SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256" ]] || die "SystemUI compact QS patch export receipt does not match the checkout receipt"

SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT="${PRODUCT_OUT}/${SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_NAME}"
[[ -f "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" && ! -L "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" ]] || die "SystemUI finite QS expansion patch receipt is missing or symlinked: ${SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI finite QS expansion patch export path: ${SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT}"
cp -- "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT"
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT_SHA256" == "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_SHA256" ]] || die "SystemUI finite QS expansion patch export receipt does not match the checkout receipt"

WMS_BOOT_LOCK_PATCH_EXPORT="${PRODUCT_OUT}/${WMS_BOOT_LOCK_PATCH_REPORT_NAME}"
[[ -f "$WMS_BOOT_LOCK_PATCH_REPORT" && ! -L "$WMS_BOOT_LOCK_PATCH_REPORT" ]] || die "WMS boot-lock patch receipt is missing or symlinked: ${WMS_BOOT_LOCK_PATCH_REPORT}"
[[ ! -L "$WMS_BOOT_LOCK_PATCH_EXPORT" ]] || die "refusing a symlink at the WMS boot-lock patch export path: ${WMS_BOOT_LOCK_PATCH_EXPORT}"
cp -- "$WMS_BOOT_LOCK_PATCH_REPORT" "$WMS_BOOT_LOCK_PATCH_EXPORT"
WMS_BOOT_LOCK_PATCH_EXPORT_SHA256="$(sha256sum "$WMS_BOOT_LOCK_PATCH_EXPORT" | awk '{print $1}')"
[[ "$WMS_BOOT_LOCK_PATCH_EXPORT_SHA256" == "$WMS_BOOT_LOCK_PATCH_REPORT_SHA256" ]] || die "WMS boot-lock patch export receipt does not match the checkout receipt"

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

SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT="${PRODUCT_OUT}/${SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_NAME}"
[[ -f "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT" && ! -L "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT" ]] || die "SystemUI compact QS footer patch receipt is missing or symlinked: ${SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT}"
[[ ! -L "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT" ]] || die "refusing a symlink at the SystemUI compact QS footer patch export path: ${SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT}"
cp -- "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT" "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT"
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT_SHA256="$(sha256sum "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT" | awk '{print $1}')"
[[ "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT_SHA256" == "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_SHA256" ]] || die "SystemUI compact QS footer patch export receipt does not match the checkout receipt"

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
    printf 'quickstep-modern-recents-v12-legacy-patch %s  %s\n' "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256" "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH"
    printf 'quickstep-modern-recents-patch-report %s  %s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256" "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT"
    printf 'quickstep-modern-recents-patch-report-export %s  %s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT_SHA256" "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT"
    printf 'quickstep-config-preload-readiness-patch %s  %s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH"
    printf 'quickstep-config-preload-readiness-patch-script %s  %s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT"
    printf 'quickstep-config-preload-readiness-provenance %s  %s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE"
    printf 'quickstep-config-preload-readiness-patch-report %s  %s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT"
    printf 'quickstep-config-preload-readiness-patch-report-export %s  %s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT_SHA256" "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT"
    printf 'quickstep-landscape-recents-balance-patch-script %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT"
    printf 'quickstep-landscape-recents-balance-patch %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH"
    printf 'quickstep-landscape-recents-balance-legacy-patch %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH"
    printf 'quickstep-landscape-recents-balance-provenance %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE"
    printf 'quickstep-landscape-recents-balance-patch-report %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT"
    printf 'quickstep-landscape-recents-balance-patch-report-export %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT"
    printf 'quickstep-landscape-recents-balance-source %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PATH"
    printf 'quickstep-landscape-recents-balance-task-view-source %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PATH"
    printf 'quickstep-landscape-recents-balance-clear-all-source %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PATH"
    printf 'quickstep-landscape-recents-diagnostics-patch-script %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT"
    printf 'quickstep-landscape-recents-diagnostics-patch %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH"
    printf 'quickstep-landscape-recents-diagnostics-legacy-patch %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH"
    printf 'quickstep-landscape-recents-diagnostics-provenance %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE"
    printf 'quickstep-landscape-recents-diagnostics-patch-report %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT"
    printf 'quickstep-landscape-recents-diagnostics-patch-report-export %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT"
    printf 'quickstep-landscape-recents-diagnostics-recents-source %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PATH"
    printf 'quickstep-landscape-recents-diagnostics-touch-service-source %s  %s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_SHA256" "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PATH"
    printf 'systemui-compact-qs-patch %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH"
    printf 'systemui-compact-qs-patch-script %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT"
    printf 'systemui-compact-qs-v18-patch %s  %s\n' "$SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256" "$SYSTEMUI_COMPACT_QS_V18_PATCH"
    printf 'systemui-compact-qs-v19-patch %s  %s\n' "$SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256" "$SYSTEMUI_COMPACT_QS_V19_PATCH"
    printf 'systemui-compact-qs-provenance %s  %s\n' "$SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256" "$SYSTEMUI_COMPACT_QS_PROVENANCE"
    printf 'systemui-compact-qs-legacy-patch %s  %s\n' "$SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256" "$SYSTEMUI_COMPACT_QS_LEGACY_PATCH"
    printf 'systemui-compact-qs-alpha2-patch %s  %s\n' "$SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256" "$SYSTEMUI_COMPACT_QS_ALPHA2_PATCH"
    printf 'systemui-compact-qs-alpha2-provenance %s  %s\n' "$SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256" "$SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE"
    printf 'systemui-overlay-validator %s  %s\n' "$SYSTEMUI_OVERLAY_VALIDATOR_SHA256" "$SYSTEMUI_OVERLAY_VALIDATOR"
    printf 'systemui-compact-qs-patch-report %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH_REPORT"
    printf 'systemui-compact-qs-patch-report-export %s  %s\n' "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256" "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT"
    printf 'systemui-finite-qs-expansion-patch %s  %s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256" "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH"
    printf 'systemui-finite-qs-expansion-patch-script %s  %s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256" "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT"
    printf 'systemui-finite-qs-expansion-provenance %s  %s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256" "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE"
    printf 'systemui-finite-qs-expansion-patch-report %s  %s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_SHA256" "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT"
    printf 'systemui-finite-qs-expansion-patch-report-export %s  %s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT_SHA256" "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT"
    printf 'wms-boot-lock-patch %s  %s\n' "$WMS_BOOT_LOCK_PATCH_SHA256" "$WMS_BOOT_LOCK_PATCH"
    printf 'wms-boot-lock-patch-script %s  %s\n' "$WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256" "$WMS_BOOT_LOCK_PATCH_SCRIPT"
    printf 'wms-boot-lock-provenance %s  %s\n' "$WMS_BOOT_LOCK_PROVENANCE_SHA256" "$WMS_BOOT_LOCK_PROVENANCE"
    printf 'wms-boot-lock-patch-report %s  %s\n' "$WMS_BOOT_LOCK_PATCH_REPORT_SHA256" "$WMS_BOOT_LOCK_PATCH_REPORT"
    printf 'wms-boot-lock-patch-report-export %s  %s\n' "$WMS_BOOT_LOCK_PATCH_EXPORT_SHA256" "$WMS_BOOT_LOCK_PATCH_EXPORT"
    printf 'wms-boot-lock-source %s  %s\n' "$WMS_BOOT_LOCK_SOURCE_SHA256" "$WMS_BOOT_LOCK_SOURCE_PATH"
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
    printf 'systemui-compact-qs-footer-patch %s  %s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256" "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH"
    printf 'systemui-compact-qs-footer-patch-script %s  %s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256" "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT"
    printf 'systemui-compact-qs-footer-provenance %s  %s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256" "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE"
    printf 'systemui-compact-qs-footer-validator %s  %s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256" "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR"
    printf 'systemui-compact-qs-footer-patch-report %s  %s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_SHA256" "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT"
    printf 'systemui-compact-qs-footer-patch-report-export %s  %s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT_SHA256" "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT"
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
    meomeoplayer-quickstep-config-preload-readiness-patch.json \
    meomeoplayer-quickstep-landscape-recents-balance.json \
    meomeoplayer-quickstep-landscape-recents-diagnostics.json \
    meomeoplayer-systemui-compact-qs-patch.json \
    meomeoplayer-systemui-finite-qs-expansion-patch.json \
    meomeoplayer-wms-boot-lock-patch.json \
    meomeoplayer-systemui-statusbar-battery-patch.json \
    meomeoplayer-systemui-compact-notification-width-patch.json \
    meomeoplayer-systemui-compact-notification-scroll-patch.json \
    meomeoplayer-systemui-continuous-corners-patch.json \
    meomeoplayer-systemui-compact-qs-footer-patch.json \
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
    printf 'quickstep_modern_recents_v12_legacy_patch=%s\n' "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH"
    printf 'quickstep_modern_recents_v12_legacy_patch_sha256=%s\n' "$QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256"
    printf 'quickstep_modern_recents_patch_status=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_STATUS"
    printf 'quickstep_modern_recents_source_revision=%s\n' "$QUICKSTEP_MODERN_RECENTS_SOURCE_REVISION"
    printf 'quickstep_modern_recents_patch_report=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT"
    printf 'quickstep_modern_recents_patch_report_sha256=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_SHA256"
    printf 'quickstep_modern_recents_patch_report_export=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT"
    printf 'quickstep_modern_recents_patch_report_export_sha256=%s\n' "$QUICKSTEP_MODERN_RECENTS_PATCH_EXPORT_SHA256"
    printf 'quickstep_modern_recents_runtime_verified=false\n'
    printf 'quickstep_config_preload_readiness_patch_script=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT"
    printf 'quickstep_config_preload_readiness_patch_script_sha256=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256"
    printf 'quickstep_config_preload_readiness_patch=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH"
    printf 'quickstep_config_preload_readiness_patch_sha256=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256"
    printf 'quickstep_config_preload_readiness_provenance=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE"
    printf 'quickstep_config_preload_readiness_provenance_sha256=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256"
    printf 'quickstep_config_preload_readiness_patch_status=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_STATUS"
    printf 'quickstep_config_preload_readiness_source_revision=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_REVISION"
    printf 'quickstep_config_preload_readiness_patch_report=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT"
    printf 'quickstep_config_preload_readiness_patch_report_sha256=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_SHA256"
    printf 'quickstep_config_preload_readiness_patch_report_export=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT"
    printf 'quickstep_config_preload_readiness_patch_report_export_sha256=%s\n' "$QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_EXPORT_SHA256"
    printf 'quickstep_config_preload_readiness_runtime_verified=false\n'
    printf 'quickstep_landscape_recents_balance_patch_script=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT"
    printf 'quickstep_landscape_recents_balance_patch_script_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256"
    printf 'quickstep_landscape_recents_balance_patch=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH"
    printf 'quickstep_landscape_recents_balance_patch_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256"
    printf 'quickstep_landscape_recents_balance_provenance=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE"
    printf 'quickstep_landscape_recents_balance_provenance_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256"
    printf 'quickstep_landscape_recents_balance_patch_status=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_STATUS"
    printf 'quickstep_landscape_recents_balance_source=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PATH"
    printf 'quickstep_landscape_recents_balance_source_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_SHA256"
    printf 'quickstep_landscape_recents_balance_source_before_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_BEFORE_SHA256"
    printf 'quickstep_landscape_recents_balance_source_after_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_AFTER_SHA256"
    printf 'quickstep_landscape_recents_balance_task_view_source=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PATH"
    printf 'quickstep_landscape_recents_balance_task_view_source_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_SHA256"
    printf 'quickstep_landscape_recents_balance_task_view_source_before_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_BEFORE_SHA256"
    printf 'quickstep_landscape_recents_balance_task_view_source_after_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_AFTER_SHA256"
    printf 'quickstep_landscape_recents_balance_clear_all_source=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PATH"
    printf 'quickstep_landscape_recents_balance_clear_all_source_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_SHA256"
    printf 'quickstep_landscape_recents_balance_clear_all_source_before_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_BEFORE_SHA256"
    printf 'quickstep_landscape_recents_balance_clear_all_source_after_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_AFTER_SHA256"
    printf 'quickstep_landscape_recents_balance_patch_report=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT"
    printf 'quickstep_landscape_recents_balance_patch_report_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_SHA256"
    printf 'quickstep_landscape_recents_balance_patch_report_export=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT"
    printf 'quickstep_landscape_recents_balance_patch_report_export_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_EXPORT_SHA256"
    printf 'quickstep_landscape_recents_balance_runtime_verified=false\n'
    printf 'quickstep_landscape_recents_diagnostics_patch_script=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT"
    printf 'quickstep_landscape_recents_diagnostics_patch_script_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_patch=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH"
    printf 'quickstep_landscape_recents_diagnostics_patch_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_provenance=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE"
    printf 'quickstep_landscape_recents_diagnostics_provenance_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_patch_status=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_STATUS"
    printf 'quickstep_landscape_recents_diagnostics_source_before_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_BEFORE_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_source_after_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_AFTER_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_recents_source=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PATH"
    printf 'quickstep_landscape_recents_diagnostics_recents_source_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_touch_service_source=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PATH"
    printf 'quickstep_landscape_recents_diagnostics_touch_service_source_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_patch_report=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT"
    printf 'quickstep_landscape_recents_diagnostics_patch_report_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_patch_report_export=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT"
    printf 'quickstep_landscape_recents_diagnostics_patch_report_export_sha256=%s\n' "$QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_EXPORT_SHA256"
    printf 'quickstep_landscape_recents_diagnostics_runtime_verified=false\n'
    printf 'systemui_compact_qs_patch_script=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT"
    printf 'systemui_compact_qs_patch_script_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256"
    printf 'systemui_compact_qs_patch=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH"
    printf 'systemui_compact_qs_patch_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_SHA256"
    printf 'systemui_compact_qs_provenance=%s\n' "$SYSTEMUI_COMPACT_QS_PROVENANCE"
    printf 'systemui_compact_qs_provenance_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256"
    printf 'systemui_compact_qs_patch_status=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_STATUS"
    printf 'systemui_compact_qs_source_revision=%s\n' "$SYSTEMUI_COMPACT_QS_SOURCE_REVISION"
    printf 'systemui_compact_qs_patch_report=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_REPORT"
    printf 'systemui_compact_qs_patch_report_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_REPORT_SHA256"
    printf 'systemui_compact_qs_patch_report_export=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT"
    printf 'systemui_compact_qs_patch_report_export_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_PATCH_EXPORT_SHA256"
    printf 'systemui_compact_qs_runtime_verified=false\n'
    printf 'systemui_finite_qs_expansion_patch_script=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT"
    printf 'systemui_finite_qs_expansion_patch_script_sha256=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256"
    printf 'systemui_finite_qs_expansion_patch=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH"
    printf 'systemui_finite_qs_expansion_patch_sha256=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256"
    printf 'systemui_finite_qs_expansion_provenance=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE"
    printf 'systemui_finite_qs_expansion_provenance_sha256=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256"
    printf 'systemui_finite_qs_expansion_patch_status=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS"
    printf 'systemui_finite_qs_expansion_source_revision=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_REVISION"
    printf 'systemui_finite_qs_expansion_patch_report=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT"
    printf 'systemui_finite_qs_expansion_patch_report_sha256=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_SHA256"
    printf 'systemui_finite_qs_expansion_patch_report_export=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT"
    printf 'systemui_finite_qs_expansion_patch_report_export_sha256=%s\n' "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_EXPORT_SHA256"
    printf 'systemui_finite_qs_expansion_runtime_verified=false\n'
    printf 'wms_boot_lock_patch_script=%s\n' "$WMS_BOOT_LOCK_PATCH_SCRIPT"
    printf 'wms_boot_lock_patch_script_sha256=%s\n' "$WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256"
    printf 'wms_boot_lock_patch=%s\n' "$WMS_BOOT_LOCK_PATCH"
    printf 'wms_boot_lock_patch_sha256=%s\n' "$WMS_BOOT_LOCK_PATCH_SHA256"
    printf 'wms_boot_lock_provenance=%s\n' "$WMS_BOOT_LOCK_PROVENANCE"
    printf 'wms_boot_lock_provenance_sha256=%s\n' "$WMS_BOOT_LOCK_PROVENANCE_SHA256"
    printf 'wms_boot_lock_patch_status=%s\n' "$WMS_BOOT_LOCK_PATCH_STATUS"
    printf 'wms_boot_lock_source_revision=%s\n' "$WMS_BOOT_LOCK_SOURCE_REVISION"
    printf 'wms_boot_lock_source_file=%s\n' "$WMS_BOOT_LOCK_SOURCE_PATH"
    printf 'wms_boot_lock_source_blob_sha1=%s\n' "$WMS_BOOT_LOCK_SOURCE_BLOB_SHA1"
    printf 'wms_boot_lock_source_before_sha256=%s\n' "$WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256"
    printf 'wms_boot_lock_source_after_sha256=%s\n' "$WMS_BOOT_LOCK_SOURCE_AFTER_SHA256"
    printf 'wms_boot_lock_source_sha256=%s\n' "$WMS_BOOT_LOCK_SOURCE_SHA256"
    printf 'wms_boot_lock_patch_report=%s\n' "$WMS_BOOT_LOCK_PATCH_REPORT"
    printf 'wms_boot_lock_patch_report_sha256=%s\n' "$WMS_BOOT_LOCK_PATCH_REPORT_SHA256"
    printf 'wms_boot_lock_patch_report_export=%s\n' "$WMS_BOOT_LOCK_PATCH_EXPORT"
    printf 'wms_boot_lock_patch_report_export_sha256=%s\n' "$WMS_BOOT_LOCK_PATCH_EXPORT_SHA256"
    printf 'wms_boot_lock_runtime_verified=false\n'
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
    printf 'systemui_continuous_corners_legacy_patch=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH"
    printf 'systemui_continuous_corners_legacy_patch_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_SHA256"
    printf 'systemui_continuous_corners_v12_legacy_patch=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH"
    printf 'systemui_continuous_corners_v12_legacy_patch_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_SHA256"
    printf 'systemui_continuous_corners_provenance=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE"
    printf 'systemui_continuous_corners_provenance_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256"
    printf 'systemui_continuous_corners_patch_status=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_STATUS"
    printf 'systemui_continuous_corners_source_revision=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_REVISION"
    printf 'systemui_continuous_corners_patch_report=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT"
    printf 'systemui_continuous_corners_patch_report_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_SHA256"
    printf 'systemui_continuous_corners_patch_report_export=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT"
    printf 'systemui_continuous_corners_patch_report_export_sha256=%s\n' "$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPORT_SHA256"
    printf 'systemui_continuous_corners_runtime_verified=false\n'
    printf 'systemui_compact_qs_footer_patch_script=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT"
    printf 'systemui_compact_qs_footer_patch_script_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256"
    printf 'systemui_compact_qs_footer_patch=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH"
    printf 'systemui_compact_qs_footer_patch_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256"
    printf 'systemui_compact_qs_footer_provenance=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE"
    printf 'systemui_compact_qs_footer_provenance_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256"
    printf 'systemui_compact_qs_footer_validator=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR"
    printf 'systemui_compact_qs_footer_validator_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256"
    printf 'systemui_compact_qs_footer_patch_status=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_STATUS"
    printf 'systemui_compact_qs_footer_source_revision=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_REVISION"
    printf 'systemui_compact_qs_footer_patch_report=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT"
    printf 'systemui_compact_qs_footer_patch_report_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_SHA256"
    printf 'systemui_compact_qs_footer_patch_report_export=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT"
    printf 'systemui_compact_qs_footer_patch_report_export_sha256=%s\n' "$SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPORT_SHA256"
    printf 'systemui_compact_qs_footer_runtime_verified=false\n'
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
    printf 'readonly_partition_filesystem=erofs\n'
    printf 'readonly_partition_filesystem_metadata_verified=true\n'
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
