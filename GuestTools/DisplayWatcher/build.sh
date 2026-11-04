#!/usr/bin/env bash
set -euo pipefail

# Build the dependency-free app_process DEX/JAR helper. The output is a raw
# JAR containing classes.dex; it is deliberately not an APK and needs no
# signing. This script never installs the helper, launches a guest, or starts
# ADB.
#
# Example:
#   GuestTools/DisplayWatcher/build.sh \
#       --output /tmp/MeoMeoDisplayWatcher.jar \
#       --receipt /tmp/MeoMeoDisplayWatcherBuild.json

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/../.." && pwd)"
sdk_dir="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
output_path=""
receipt_path=""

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
        --receipt)
            [[ $# -ge 2 ]] || { echo "--receipt requires a path" >&2; exit 2; }
            receipt_path="$2"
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

if [[ -n "$receipt_path" ]]; then
    receipt_path="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$receipt_path")"
    case "$receipt_path" in
        "$repo_dir"|"$repo_dir"/*)
            echo "Refusing to write a build receipt inside the repository: $receipt_path" >&2
            exit 2
            ;;
    esac
fi

build_tools_dir="$(find "$sdk_dir/build-tools" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort -V | tail -n 1)"
platform_jar="$(find "$sdk_dir/platforms" -mindepth 2 -maxdepth 2 -type f -name android.jar -print 2>/dev/null | sort -V | tail -n 1)"
[[ -n "$build_tools_dir" && -n "$platform_jar" ]] || {
    echo "Android build-tools/platform android.jar not found under $sdk_dir" >&2
    exit 2
}

d8="$build_tools_dir/d8"
[[ -x "$d8" ]] || { echo "Missing executable: $d8" >&2; exit 2; }
javac_path="$(command -v javac || true)"
[[ -x "$javac_path" ]] || { echo "A JDK with an executable javac is required to build DisplayWatcher" >&2; exit 2; }
command -v zip >/dev/null 2>&1 || { echo "zip is required" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "python3 is required to produce DisplayWatcher build metadata" >&2; exit 2; }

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

if [[ -n "$receipt_path" ]]; then
    mkdir -p "$(dirname "$receipt_path")"
    python3 - "$script_dir/src" "$output_path" "$receipt_path" "$repo_dir" "$sdk_dir" "$build_tools_dir" "$platform_jar" "$d8" "$javac_path" <<'PY'
import hashlib
import json
from datetime import datetime, timezone
from pathlib import Path
import subprocess
import sys

source_root = Path(sys.argv[1]).resolve()
jar_path = Path(sys.argv[2]).resolve()
receipt_path = Path(sys.argv[3]).resolve()
repo_root = Path(sys.argv[4]).resolve()
sdk_root = Path(sys.argv[5]).resolve()
build_tools_dir = Path(sys.argv[6]).resolve()
platform_jar = Path(sys.argv[7]).resolve()
d8_path = Path(sys.argv[8]).resolve()
javac_path = Path(sys.argv[9]).resolve()

def digest(path: Path) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()

def tool_version(path: Path) -> str | None:
    try:
        result = subprocess.run(
            [str(path), "--version"],
            text=True,
            capture_output=True,
            check=False,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    output = (result.stdout + result.stderr).strip()
    return output or None

records = []
for path in sorted(source_root.rglob("*.java")):
    if not path.is_file() or path.is_symlink():
        continue
    records.append({
        "path": path.relative_to(source_root).as_posix(),
        "bytes": path.stat().st_size,
        "sha256": digest(path),
    })
if not records:
    raise SystemExit("DisplayWatcher source inventory is empty")

inventory_bytes = json.dumps(records, sort_keys=True, separators=(",", ":")).encode("utf-8")
receipt = {
    "schema": "meomeoplayer.display-watcher-build.v1",
    "source_root": source_root.relative_to(repo_root).as_posix(),
    "source_files": records,
    "source_file_inventory_sha256": hashlib.sha256(inventory_bytes).hexdigest(),
    "jar_name": jar_path.name,
    "jar_sha256": digest(jar_path),
    "jar_bytes": jar_path.stat().st_size,
    "build": {
        "language": "java",
        "source_target": 8,
        "d8_min_api": 31,
        "format": "raw-jar-with-classes.dex",
        "script": "GuestTools/DisplayWatcher/build.sh",
    },
    "build_tools": {
        "sdk_root": str(sdk_root),
        "build_tools_dir": str(build_tools_dir),
        "build_tools_version": build_tools_dir.name,
        "platform_jar": str(platform_jar),
        "d8": str(d8_path),
        "d8_version": tool_version(d8_path),
        "javac": str(javac_path),
        "javac_version": tool_version(javac_path),
    },
    "generated_at_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
source_relative = source_root.relative_to(repo_root).as_posix()
source_clean = False
try:
    tracked_changes = subprocess.run(
        ["git", "-C", str(repo_root), "diff", "--quiet", "HEAD", "--", source_relative],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
        timeout=10,
    )
    untracked = subprocess.run(
        ["git", "-C", str(repo_root), "ls-files", "--others", "--exclude-standard", "--", source_relative],
        text=True,
        capture_output=True,
        check=False,
        timeout=10,
    )
    source_clean = tracked_changes.returncode == 0 and not untracked.stdout.strip()
except (OSError, subprocess.TimeoutExpired):
    source_clean = False
if source_clean:
    try:
        commit = subprocess.check_output(
            ["git", "-C", str(repo_root), "rev-parse", "HEAD"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=10,
        ).strip()
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        commit = ""
    if commit:
        receipt["source_commit"] = commit
receipt_path.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY
    echo "$receipt_path" >&2
fi

echo "$output_path"
