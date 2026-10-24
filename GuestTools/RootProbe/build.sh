#!/usr/bin/env bash
set -euo pipefail

# Build the ordinary app UID probe without Gradle or a network fetch.
#
# Usage:
#   ANDROID_SDK_ROOT=/path/to/sdk GuestTools/RootProbe/build.sh \
#       --output /tmp/MeoMeoRootProbe.apk
#   ANDROID_SDK_ROOT=/path/to/sdk GuestTools/RootProbe/build.sh \
#       --keystore "$HOME/.android/debug.keystore" \
#       --output /tmp/MeoMeoRootProbe.apk
#   ANDROID_SDK_ROOT=/path/to/sdk ANDROID_NDK_ROOT=/path/to/ndk GuestTools/RootProbe/build.sh \
#       --own-canary --keystore "$HOME/.android/debug.keystore" \
#       --output /tmp/MeoMeoRootProbe-own-canary.apk
#
# The output must be outside this repository. The acceptance runner receives
# the APK explicitly with --root-probe-apk and never silently builds or installs
# it.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/../.." && pwd)"
sdk_dir="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
ndk_dir="${ANDROID_NDK_ROOT:-}"
output_path=""
keystore_path="${MEOMEOPLAYER_ROOT_PROBE_KEYSTORE:-}"
own_canary=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output)
            [[ $# -ge 2 ]] || { echo "--output requires a path" >&2; exit 2; }
            output_path="$2"
            shift 2
            ;;
        --sdk)
            [[ $# -ge 2 ]] || { echo "--sdk requires a path" >&2; exit 2; }
            sdk_dir="$2"
            shift 2
            ;;
        --keystore)
            [[ $# -ge 2 ]] || { echo "--keystore requires a path" >&2; exit 2; }
            keystore_path="$2"
            shift 2
            ;;
        --own-canary|--memory-canary)
            own_canary=true
            shift
            ;;
        --ndk)
            [[ $# -ge 2 ]] || { echo "--ndk requires a path" >&2; exit 2; }
            ndk_dir="$2"
            shift 2
            ;;
        *)
            echo "unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

[[ -n "$sdk_dir" && -d "$sdk_dir" ]] || {
    echo "Set ANDROID_SDK_ROOT/ANDROID_HOME or pass --sdk." >&2
    exit 2
}
[[ -n "$output_path" ]] || {
    echo "Pass --output with a path outside the repository." >&2
    exit 2
}

output_path="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$output_path")"
case "$output_path" in
    "$repo_dir"|"$repo_dir"/*)
        echo "Refusing to write a build artifact inside the repository: $output_path" >&2
        exit 2
        ;;
esac

build_tools_dir="$(find "$sdk_dir/build-tools" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort | tail -n 1)"
platform_jar="$(find "$sdk_dir/platforms" -mindepth 2 -maxdepth 2 -type f -name android.jar -print 2>/dev/null | sort | tail -n 1)"
[[ -n "$build_tools_dir" && -n "$platform_jar" ]] || {
    echo "Android build-tools/platform android.jar not found under $sdk_dir" >&2
    exit 2
}

aapt2="$build_tools_dir/aapt2"
d8="$build_tools_dir/d8"
apksigner="$build_tools_dir/apksigner"
zipalign="$build_tools_dir/zipalign"
for tool in "$aapt2" "$d8" "$apksigner" "$zipalign"; do
    [[ -x "$tool" ]] || { echo "Missing executable: $tool" >&2; exit 2; }
done
command -v javac >/dev/null 2>&1 || { echo "javac is required" >&2; exit 2; }
command -v keytool >/dev/null 2>&1 || { echo "keytool is required" >&2; exit 2; }
command -v zip >/dev/null 2>&1 || { echo "zip is required" >&2; exit 2; }

mkdir -p "$(dirname "$output_path")"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-root-probe.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT

classes_dir="$work_dir/classes"
dex_dir="$work_dir/dex"
generated_dir="$work_dir/generated"
mkdir -p "$classes_dir" "$dex_dir" "$generated_dir"

native_staging_dir="$work_dir/native/lib/arm64-v8a"
native_library_path=""
if [[ "$own_canary" == true ]]; then
    if [[ -z "$ndk_dir" ]]; then
        ndk_dir="$(find "$sdk_dir/ndk" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort | tail -n 1 || true)"
    fi
    [[ -n "$ndk_dir" && -d "$ndk_dir" ]] || {
        echo "--own-canary requires an Android NDK; pass --ndk or set ANDROID_NDK_ROOT." >&2
        exit 2
    }
    host_tags=()
    if [[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]]; then
        # Older NDK packages ship only the x86_64 Darwin host tools; macOS
        # runs that toolchain through the platform's translation layer.
        host_tags=("darwin-arm64" "darwin-x86_64")
    elif [[ "$(uname -s)" == "Darwin" ]]; then
        host_tags=("darwin-x86_64")
    elif [[ "$(uname -s)" == "Linux" && "$(uname -m)" == "aarch64" ]]; then
        host_tags=("linux-aarch64" "linux-x86_64")
    else
        host_tags=("linux-x86_64")
    fi
    toolchain_dir=""
    clang=""
    for host_tag in "${host_tags[@]}"; do
        candidate_toolchain="$ndk_dir/toolchains/llvm/prebuilt/$host_tag"
        candidate_clang="$candidate_toolchain/bin/aarch64-linux-android31-clang"
        if [[ -x "$candidate_clang" ]]; then
            toolchain_dir="$candidate_toolchain"
            clang="$candidate_clang"
            break
        fi
    done
    [[ -n "$clang" ]] || {
        echo "Android arm64 NDK clang not found under $ndk_dir" >&2
        exit 2
    }
    native_library_path="$native_staging_dir/libmeomeo_root_probe_canary.so"
    mkdir -p "$native_staging_dir"
    "$clang" \
        -fPIC \
        -shared \
        -fvisibility=hidden \
        -ffunction-sections \
        -fdata-sections \
        -Wl,--gc-sections \
        -Wl,-soname,libmeomeo_root_probe_canary.so \
        -Werror -Wall -Wextra \
        -I"$toolchain_dir/sysroot/usr/include" \
        -o "$native_library_path" \
        "$script_dir/src/native/root_probe_canary.c"
fi

javac \
    -source 8 \
    -target 8 \
    -Xlint:-options \
    -classpath "$platform_jar" \
    -d "$classes_dir" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/MainActivity.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/OwnCanary.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/OwnCanaryCommand.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/CompanionCanary.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/CompanionCanaryCommand.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/MemoryProbeOutput.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/BoundedCommandOutput.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/CommandTimeoutClassifier.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/CommandCleanupStatus.java" \
    "$script_dir/src/dev/meomeoplayer/rootprobe/CompanionCanaryService.java"

class_files=()
while IFS= read -r class_file; do
    class_files+=("$class_file")
done < <(find "$classes_dir" -type f -name '*.class' -print)
[[ "${#class_files[@]}" -gt 0 ]] || { echo "javac produced no class files" >&2; exit 1; }

"$d8" \
    --lib "$platform_jar" \
    --min-api 31 \
    --output "$dex_dir" \
    "${class_files[@]}"

unsigned_apk="$work_dir/unsigned.apk"
"$aapt2" link \
    --manifest "$script_dir/AndroidManifest.xml" \
    --min-sdk-version 31 \
    --target-sdk-version 36 \
    --auto-add-overlay \
    -I "$platform_jar" \
    --java "$generated_dir" \
    -o "$unsigned_apk"

(cd "$dex_dir" && zip -q -j "$unsigned_apk" classes.dex)
if [[ "$own_canary" == true ]]; then
    (cd "$work_dir/native" && zip -q -r "$unsigned_apk" lib)
fi

aligned_apk="$work_dir/aligned.apk"
"$zipalign" -f 4 "$unsigned_apk" "$aligned_apk"

if [[ -n "$keystore_path" ]]; then
    keystore_path="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$keystore_path")"
    [[ -f "$keystore_path" ]] || {
        echo "The supplied debug keystore does not exist: $keystore_path" >&2
        exit 2
    }
    # Keep the ordinary probe on the standard Android debug identity. The
    # keystore is supplied outside the checkout so repeated QA APKs retain
    # the same certificate without committing private signing material.
    "$apksigner" sign \
        --ks "$keystore_path" \
        --ks-key-alias androiddebugkey \
        --ks-pass pass:android \
        --key-pass pass:android \
        --out "$output_path" \
        "$aligned_apk"
else
    keystore="$work_dir/debug.keystore"
    keytool -genkeypair \
        -keystore "$keystore" \
        -storepass android \
        -keypass android \
        -alias androiddebugkey \
        -dname 'CN=MeoMeo Root Probe,O=MeoMeoPlayer,C=VN' \
        -keyalg RSA \
        -keysize 2048 \
        -validity 10000 \
        >/dev/null 2>&1

    "$apksigner" sign \
        --ks "$keystore" \
        --ks-pass pass:android \
        --key-pass pass:android \
        --out "$output_path" \
        "$aligned_apk"
fi
"$apksigner" verify --verbose "$output_path" >/dev/null
echo "$output_path"
