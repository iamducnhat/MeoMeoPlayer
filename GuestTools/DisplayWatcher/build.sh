#!/usr/bin/env bash
set -euo pipefail

# Build the dependency-free app_process DEX/JAR helper. The output is a raw
# JAR containing classes.dex; it is deliberately not an APK and needs no
# signing. This script never installs the helper, launches a guest, or starts
# ADB.
#
# Example:
#   GuestTools/DisplayWatcher/build.sh \
#       --output /tmp/MeoMeoDisplayWatcher.jar

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/../.." && pwd)"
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
            sed -n '1,16p' "$0"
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

output_path="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$output_path")"
case "$output_path" in
    "$repo_dir"|"$repo_dir"/*)
        echo "Refusing to write a build artifact inside the repository: $output_path" >&2
        exit 2
        ;;
esac

build_tools_dir="$(find "$sdk_dir/build-tools" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort -V | tail -n 1)"
platform_jar="$(find "$sdk_dir/platforms" -mindepth 2 -maxdepth 2 -type f -name android.jar -print 2>/dev/null | sort -V | tail -n 1)"
[[ -n "$build_tools_dir" && -n "$platform_jar" ]] || {
    echo "Android build-tools/platform android.jar not found under $sdk_dir" >&2
    exit 2
}

d8="$build_tools_dir/d8"
[[ -x "$d8" ]] || { echo "Missing executable: $d8" >&2; exit 2; }
command -v javac >/dev/null 2>&1 || { echo "javac is required" >&2; exit 2; }
command -v zip >/dev/null 2>&1 || { echo "zip is required" >&2; exit 2; }

mkdir -p "$(dirname "$output_path")"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-display-watcher.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT

classes_dir="$work_dir/classes"
dex_dir="$work_dir/dex"
mkdir -p "$classes_dir" "$dex_dir"

source_files=()
while IFS= read -r source_file; do
    source_files+=("$source_file")
done < <(find "$script_dir/src" -type f -name '*.java' -print | sort)
[[ "${#source_files[@]}" -gt 0 ]] || { echo "No Java sources found" >&2; exit 1; }

javac \
    -source 8 \
    -target 8 \
    -Xlint:-options \
    -classpath "$platform_jar" \
    -d "$classes_dir" \
    "${source_files[@]}"

class_files=()
while IFS= read -r class_file; do
    class_files+=("$class_file")
done < <(find "$classes_dir" -type f -name '*.class' -print | sort)
[[ "${#class_files[@]}" -gt 0 ]] || { echo "javac produced no class files" >&2; exit 1; }

"$d8" \
    --lib "$platform_jar" \
    --min-api 31 \
    --output "$dex_dir" \
    "${class_files[@]}"

rm -f "$output_path"
(cd "$dex_dir" && zip -q -j "$output_path" classes.dex)

echo "$output_path"
