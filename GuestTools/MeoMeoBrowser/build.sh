#!/usr/bin/env bash
set -euo pipefail

# Build the dependency-free MeoMeo Browser APK.  This is a create-only
# validation build: it never installs an APK, starts a guest, or downloads a
# WebView/Chromium runtime.
#
# Usage:
#   GuestTools/MeoMeoBrowser/build.sh \
#     --output "$HOME/Library/Developer/MeoMeoPlayer/BrowserValidation/MeoMeoBrowser.apk"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/../.." && pwd)"
ui_source_dir="$script_dir/../MeoMeoUI/src"
sdk_dir="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
output_path=""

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
        --help|-h)
            sed -n '1,14p' "$0"
            exit 0
            ;;
        *)
            echo "unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

[[ -d "$sdk_dir" ]] || {
    echo "Android SDK not found: $sdk_dir (set ANDROID_SDK_ROOT or pass --sdk)" >&2
    exit 2
}
[[ -n "$output_path" ]] || {
    echo "Pass --output with a path outside the repository." >&2
    exit 2
}
[[ -d "$ui_source_dir" ]] || {
    echo "Shared MeoMeoUI source is required: $ui_source_dir" >&2
    exit 2
}

output_path="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$output_path")"
case "$output_path" in
    "$repo_dir"|"$repo_dir"/*)
        echo "Refusing to write a build artifact inside the repository: $output_path" >&2
        exit 2
        ;;
esac

build_tools_dir="$sdk_dir/build-tools/36.1.0"
platform_jar="$sdk_dir/platforms/android-36/android.jar"
[[ -d "$build_tools_dir" && -f "$platform_jar" ]] || {
    echo "Required Android SDK 36 / build-tools 36.1.0 not found under $sdk_dir" >&2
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
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-browser.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT

classes_dir="$work_dir/classes"
dex_dir="$work_dir/dex"
generated_dir="$work_dir/generated"
compiled_res="$work_dir/resources.zip"
mkdir -p "$classes_dir" "$dex_dir" "$generated_dir"

"$aapt2" compile --dir "$script_dir/res" -o "$compiled_res"
unsigned_apk="$work_dir/unsigned.apk"
"$aapt2" link \
    --manifest "$script_dir/AndroidManifest.xml" \
    --min-sdk-version 31 \
    --target-sdk-version 36 \
    --auto-add-overlay \
    -I "$platform_jar" \
    --java "$generated_dir" \
    -o "$unsigned_apk" \
    "$compiled_res"

source_files=()
while IFS= read -r source_file; do
    source_files+=("$source_file")
done < <(find "$script_dir/src" "$ui_source_dir" -type f -name '*.java' -print | sort)
[[ "${#source_files[@]}" -gt 0 ]] || { echo "No Java sources found" >&2; exit 1; }

javac \
    -source 8 \
    -target 8 \
    -Xlint:-options \
    -classpath "$platform_jar:$generated_dir" \
    -d "$classes_dir" \
    "${source_files[@]}"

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

(cd "$dex_dir" && zip -q -j "$unsigned_apk" classes.dex)
aligned_apk="$work_dir/aligned.apk"
"$zipalign" -f 4 "$unsigned_apk" "$aligned_apk"

keystore="$work_dir/debug.keystore"
keytool -genkeypair \
    -keystore "$keystore" \
    -storepass android \
    -keypass android \
    -alias androiddebugkey \
    -dname 'CN=MeoMeo Browser,O=MeoMeoPlayer,C=VN' \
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
"$apksigner" verify --verbose "$output_path" >/dev/null
echo "$output_path"
