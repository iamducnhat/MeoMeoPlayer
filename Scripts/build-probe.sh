#!/usr/bin/env bash
set -euo pipefail

# Build the self-owned Orbit Probe fixture without Gradle or a network fetch.
# Usage: Scripts/build-probe.sh [output-apk]

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
fixture_dir="$repo_dir/Tests/Fixtures/MemoryProbe"

sdk_dir="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
if [[ ! -d "$sdk_dir" ]]; then
    echo "Android SDK not found: $sdk_dir" >&2
    exit 2
fi

build_tools_dir="$(find "$sdk_dir/build-tools" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort | tail -n 1)"
platform_jar="$(find "$sdk_dir/platforms" -mindepth 2 -maxdepth 2 -type f -name android.jar -print 2>/dev/null | sort | tail -n 1)"
if [[ -z "$build_tools_dir" || -z "$platform_jar" ]]; then
    echo "Android SDK build-tools/platform android.jar not found under: $sdk_dir" >&2
    exit 2
fi

aapt2="$build_tools_dir/aapt2"
d8="$build_tools_dir/d8"
apksigner="$build_tools_dir/apksigner"
zipalign="$build_tools_dir/zipalign"
for tool in "$aapt2" "$d8" "$apksigner" "$zipalign"; do
    if [[ ! -x "$tool" ]]; then
        echo "Required Android build tool is missing or not executable: $tool" >&2
        exit 2
    fi
done
if ! command -v javac >/dev/null 2>&1 || ! command -v keytool >/dev/null 2>&1 || ! command -v zip >/dev/null 2>&1; then
    echo "javac, keytool and zip are required to build Orbit Probe." >&2
    exit 2
fi

output_apk="${1:-$repo_dir/.build/MemoryProbe/OrbitProbe.apk}"
mkdir -p "$(dirname "$output_apk")"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/orbit-probe.XXXXXX")"
cleanup() {
    rm -rf "$work_dir"
}
trap cleanup EXIT

classes_dir="$work_dir/classes"
dex_dir="$work_dir/dex"
gen_dir="$work_dir/generated"
mkdir -p "$classes_dir" "$dex_dir" "$gen_dir"

javac \
    -source 8 \
    -target 8 \
    -Xlint:-options \
    -classpath "$platform_jar" \
    -d "$classes_dir" \
    "$fixture_dir/src/dev/orbit/memoryprobe/MainActivity.java"

class_files=()
while IFS= read -r class_file; do
    class_files+=("$class_file")
done < <(find "$classes_dir" -type f -name '*.class' -print)
if [[ "${#class_files[@]}" -eq 0 ]]; then
    echo "javac produced no class files." >&2
    exit 1
fi

"$d8" \
    --lib "$platform_jar" \
    --min-api 23 \
    --output "$dex_dir" \
    "${class_files[@]}"

unsigned_apk="$work_dir/unsigned.apk"
"$aapt2" link \
    --manifest "$fixture_dir/AndroidManifest.xml" \
    --min-sdk-version 23 \
    --target-sdk-version 36 \
    --auto-add-overlay \
    -I "$platform_jar" \
    --java "$gen_dir" \
    -o "$unsigned_apk"

(cd "$dex_dir" && zip -q -j "$unsigned_apk" classes.dex)

aligned_apk="$work_dir/aligned.apk"
"$zipalign" -f 4 "$unsigned_apk" "$aligned_apk"

keystore="$work_dir/debug.keystore"
keytool -genkeypair \
    -keystore "$keystore" \
    -storepass android \
    -keypass android \
    -alias androiddebugkey \
    -dname 'CN=Android Debug,O=Android,C=US' \
    -keyalg RSA \
    -keysize 2048 \
    -validity 10000 \
    >/dev/null 2>&1

"$apksigner" sign \
    --ks "$keystore" \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$output_apk" \
    "$aligned_apk"

"$apksigner" verify --verbose "$output_apk" >/dev/null
echo "$output_apk"
