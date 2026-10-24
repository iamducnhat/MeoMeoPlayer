#!/usr/bin/env bash
set -euo pipefail

# Offline build for two ordinary, separately installed QA APKs. The target and
# requester share only a signature-protected metadata Binder protocol and keep
# different Android application UIDs. This script never installs or starts a guest.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/../.." && pwd)"
sdk_dir="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
ndk_dir="${ANDROID_NDK_ROOT:-}"
target_output=""
requester_output=""
keystore_path="${MEOMEOPLAYER_ROOT_PROBE_CROSS_UID_KEYSTORE:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target-output)
            [[ $# -ge 2 ]] || { echo "--target-output requires a path" >&2; exit 2; }
            target_output="$2"; shift 2 ;;
        --requester-output)
            [[ $# -ge 2 ]] || { echo "--requester-output requires a path" >&2; exit 2; }
            requester_output="$2"; shift 2 ;;
        --output-dir)
            [[ $# -ge 2 ]] || { echo "--output-dir requires a path" >&2; exit 2; }
            target_output="$2/MeoMeoRootProbeCrossUid-target.apk"
            requester_output="$2/MeoMeoRootProbeCrossUid-requester.apk"; shift 2 ;;
        --sdk)
            [[ $# -ge 2 ]] || { echo "--sdk requires a path" >&2; exit 2; }
            sdk_dir="$2"; shift 2 ;;
        --ndk)
            [[ $# -ge 2 ]] || { echo "--ndk requires a path" >&2; exit 2; }
            ndk_dir="$2"; shift 2 ;;
        --keystore)
            [[ $# -ge 2 ]] || { echo "--keystore requires a path" >&2; exit 2; }
            keystore_path="$2"; shift 2 ;;
        --help|-h)
            sed -n '1,12p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

[[ -d "$sdk_dir" ]] || { echo "Android SDK not found: $sdk_dir" >&2; exit 2; }
[[ -n "$target_output" && -n "$requester_output" ]] || {
    echo "Pass --output-dir or both --target-output and --requester-output." >&2; exit 2;
}
absolute_path() { python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1"; }
target_output="$(absolute_path "$target_output")"
requester_output="$(absolute_path "$requester_output")"
for output_path in "$target_output" "$requester_output"; do
    case "$output_path" in
        "$repo_dir"|"$repo_dir"/*)
            echo "Refusing to write a build artifact inside the repository: $output_path" >&2; exit 2 ;;
    esac
done

build_tools_dir="$sdk_dir/build-tools/36.1.0"
platform_jar="$sdk_dir/platforms/android-36/android.jar"
[[ -d "$build_tools_dir" && -f "$platform_jar" ]] || {
    echo "Required Android SDK 36 / build-tools 36.1.0 not found under $sdk_dir" >&2; exit 2;
}
aapt2="$build_tools_dir/aapt2"; d8="$build_tools_dir/d8"
apksigner="$build_tools_dir/apksigner"; zipalign="$build_tools_dir/zipalign"
for tool in "$aapt2" "$d8" "$apksigner" "$zipalign"; do
    [[ -x "$tool" ]] || { echo "Missing executable: $tool" >&2; exit 2; }
done
command -v javac >/dev/null 2>&1 || { echo "javac is required" >&2; exit 2; }
command -v keytool >/dev/null 2>&1 || { echo "keytool is required" >&2; exit 2; }
command -v zip >/dev/null 2>&1 || { echo "zip is required" >&2; exit 2; }

if [[ -z "$ndk_dir" ]]; then
    ndk_dir="$(find "$sdk_dir/ndk" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort | tail -n 1 || true)"
fi
[[ -n "$ndk_dir" && -d "$ndk_dir" ]] || {
    echo "An Android NDK is required for the target canary; pass --ndk or set ANDROID_NDK_ROOT." >&2; exit 2;
}
host_tags=()
if [[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]]; then
    host_tags=("darwin-arm64" "darwin-x86_64")
elif [[ "$(uname -s)" == "Darwin" ]]; then
    host_tags=("darwin-x86_64")
elif [[ "$(uname -s)" == "Linux" && "$(uname -m)" == "aarch64" ]]; then
    host_tags=("linux-aarch64" "linux-x86_64")
else
    host_tags=("linux-x86_64")
fi
toolchain_dir=""; clang=""
for host_tag in "${host_tags[@]}"; do
    candidate_toolchain="$ndk_dir/toolchains/llvm/prebuilt/$host_tag"
    candidate_clang="$candidate_toolchain/bin/aarch64-linux-android31-clang"
    if [[ -x "$candidate_clang" ]]; then
        toolchain_dir="$candidate_toolchain"; clang="$candidate_clang"; break
    fi
done
[[ -n "$clang" ]] || { echo "arm64 NDK clang not found under $ndk_dir" >&2; exit 2; }

mkdir -p "$(dirname "$target_output")" "$(dirname "$requester_output")"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-root-cross-uid.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT

target_classes="$work_dir/target-classes"; requester_classes="$work_dir/requester-classes"
target_dex="$work_dir/target-dex"; requester_dex="$work_dir/requester-dex"
generated="$work_dir/generated"
mkdir -p "$target_classes" "$requester_classes" "$target_dex" "$requester_dex" "$generated"

common_sources=(); target_sources=(); requester_sources=()
while IFS= read -r source_file; do common_sources+=("$source_file"); done < <(find "$script_dir/src/common" -type f -name '*.java' -print | sort)
while IFS= read -r source_file; do target_sources+=("$source_file"); done < <(find "$script_dir/src/target" -type f -name '*.java' -print | sort)
while IFS= read -r source_file; do requester_sources+=("$source_file"); done < <(find "$script_dir/src/requester" -type f -name '*.java' -print | sort)
[[ "${#common_sources[@]}" -gt 0 && "${#target_sources[@]}" -gt 0 && "${#requester_sources[@]}" -gt 0 ]] || {
    echo "Java sources are missing" >&2; exit 1;
}
javac -source 8 -target 8 -Xlint:-options -classpath "$platform_jar" -d "$target_classes" "${common_sources[@]}" "${target_sources[@]}"
javac -source 8 -target 8 -Xlint:-options -classpath "$platform_jar" -d "$requester_classes" "${common_sources[@]}" "${requester_sources[@]}"

target_class_files=(); requester_class_files=()
while IFS= read -r class_file; do target_class_files+=("$class_file"); done < <(find "$target_classes" -type f -name '*.class' -print)
while IFS= read -r class_file; do requester_class_files+=("$class_file"); done < <(find "$requester_classes" -type f -name '*.class' -print)
"$d8" --lib "$platform_jar" --min-api 31 --output "$target_dex" "${target_class_files[@]}"
"$d8" --lib "$platform_jar" --min-api 31 --output "$requester_dex" "${requester_class_files[@]}"

native_dir="$work_dir/native/lib/arm64-v8a"; mkdir -p "$native_dir"
"$clang" -fPIC -shared -fvisibility=hidden -ffunction-sections -fdata-sections -Wl,--gc-sections -Wl,-soname,libmeomeo_cross_uid_canary.so -Werror -Wall -Wextra -I"$toolchain_dir/sysroot/usr/include" -o "$native_dir/libmeomeo_cross_uid_canary.so" "$script_dir/src/native/cross_uid_canary.c"

target_unsigned="$work_dir/target-unsigned.apk"; requester_unsigned="$work_dir/requester-unsigned.apk"
"$aapt2" link --manifest "$script_dir/target/AndroidManifest.xml" --min-sdk-version 31 --target-sdk-version 36 --auto-add-overlay -I "$platform_jar" --java "$generated" -o "$target_unsigned"
"$aapt2" link --manifest "$script_dir/requester/AndroidManifest.xml" --min-sdk-version 31 --target-sdk-version 36 --auto-add-overlay -I "$platform_jar" --java "$generated" -o "$requester_unsigned"
(cd "$target_dex" && zip -q -j "$target_unsigned" classes.dex)
(cd "$requester_dex" && zip -q -j "$requester_unsigned" classes.dex)
(cd "$work_dir/native" && zip -q -r "$target_unsigned" lib)

target_aligned="$work_dir/target-aligned.apk"; requester_aligned="$work_dir/requester-aligned.apk"
"$zipalign" -f 4 "$target_unsigned" "$target_aligned"
"$zipalign" -f 4 "$requester_unsigned" "$requester_aligned"
if [[ -n "$keystore_path" ]]; then
    keystore_path="$(absolute_path "$keystore_path")"
    [[ -f "$keystore_path" ]] || { echo "Keystore not found: $keystore_path" >&2; exit 2; }
else
    keystore_path="$work_dir/debug.keystore"
    keytool -genkeypair -keystore "$keystore_path" -storepass android -keypass android -alias androiddebugkey -dname 'CN=MeoMeo Cross UID QA,O=MeoMeoPlayer,C=VN' -keyalg RSA -keysize 2048 -validity 10000 >/dev/null 2>&1
fi
"$apksigner" sign --ks "$keystore_path" --ks-key-alias androiddebugkey --ks-pass pass:android --key-pass pass:android --out "$target_output" "$target_aligned"
"$apksigner" sign --ks "$keystore_path" --ks-key-alias androiddebugkey --ks-pass pass:android --key-pass pass:android --out "$requester_output" "$requester_aligned"
"$apksigner" verify --verbose "$target_output" >/dev/null
"$apksigner" verify --verbose "$requester_output" >/dev/null
python3 - "$target_output" "$requester_output" <<'PY'
import hashlib
import os
import sys
for path in sys.argv[1:]:
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    print(f"{os.path.abspath(path)} sha256={digest.hexdigest()}")
PY
