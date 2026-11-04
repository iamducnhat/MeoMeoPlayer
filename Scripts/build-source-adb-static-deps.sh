#!/bin/zsh

# Reproducible macOS 27 arm64 source ADB build with a reduced startup
# dependency closure. The input release is immutable evidence. This recipe
# makes an ordinary source copy, verifies local pinned archives, builds static
# Abseil/Protobuf/Brotli/LZ4/zstd, and keeps LGPL libusb dynamic and
# replaceable. It never downloads, patches, resets, or hardlinks the input.
set -euo pipefail

readonly NAME="build-source-adb-static-deps"
readonly TAG="37.0.0p1"
readonly COMMIT="fc6d1ecca7fb40746f58699c566b25dac902f44c"
readonly LIBUSB_VERSION="1.0.30"
readonly PCRE2_VERSION="10.49"
# This recipe is tied to the published corresponding-source release. A
# .git-less tree is accepted only through --input-source-archive after the
# complete archive and its published hash inventory have been checked.
readonly SOURCE_ARCHIVE_SHA256="edb5428d4385b4dee592073125615bd392cc286776ef4df5abd6b9782585a927"
readonly SOURCE_INVENTORY_SHA256="bd68d3045e36243f83acf9b7b0447ba5d324565c66d3fb4eaae3becc04e9e6fe"
readonly SOURCE_MANIFEST_SHA256="1d463789758919213be618f2cc913c29067593f45413b3d44b31a5c5d4280529"
readonly DEFAULT_DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer"
INPUT=""
SOURCE_ARCHIVE=""
OUTPUT=""
JOBS="${ADB_STATIC_JOBS:-2}"
DEVELOPER_DIR_VALUE="${DEVELOPER_DIR:-$DEFAULT_DEVELOPER_DIR}"
INPUT_MODE="git_checkout"
ARCHIVE_TEMP=""
SOURCE_ARCHIVE_DIGEST=""
ARCHIVE_ROOT_NAME=""

die() { print -u2 -- "$NAME: $*"; exit 1; }
usage() {
  cat <<'USAGE'
Usage:
  build-source-adb-static-deps.sh --input-release-root ABS \
    --output-root ABS [--jobs 1|2] [--developer-dir ABS]
  build-source-adb-static-deps.sh --input-source-archive ABS \
    --output-root ABS [--jobs 1|2] [--developer-dir ABS]

The release-root input must contain a pinned git source checkout,
deps/sources/, dependency-sources.json, source-submodule-pins.json, the
Homebrew formula snapshot used by the candidate, and the bound
source-notices-stage/source-files.sha256 inventory. The source HEAD, every
recorded submodule checkout, the published inventory, and the libusb/PCRE2
formula versions are verified before copying. The published-source-archive input is the one
supported .git-less path: its exact release SHA, safe archive member layout,
deliverable manifest, source pin manifest, and complete source-files.sha256
inventory are verified before copying. Arbitrary extracted or partial source
trees fail closed. All archives are verified locally; no network is used. The
output must not exist and contains an unpackaged adb build, logs, provenance,
and a package recipe. macOS arm64 and a maximum of two CMake jobs are enforced.
USAGE
}
while (( $# > 0 )); do
  case "$1" in
    --input-release-root|--source-release-root) (( $# > 1 )) || die "$1 needs a path"; INPUT="$2"; shift 2 ;;
    --input-source-archive|--source-release-archive) (( $# > 1 )) || die "$1 needs a path"; SOURCE_ARCHIVE="$2"; shift 2 ;;
    --output-root) (( $# > 1 )) || die "$1 needs a path"; OUTPUT="$2"; shift 2 ;;
    --jobs) (( $# > 1 )) || die "$1 needs an integer"; JOBS="$2"; shift 2 ;;
    --developer-dir) (( $# > 1 )) || die "$1 needs a path"; DEVELOPER_DIR_VALUE="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done
[[ -n "$OUTPUT" ]] || die "output is required"
[[ -n "$INPUT" || -n "$SOURCE_ARCHIVE" ]] || die "one input release root or source archive is required"
[[ -z "$INPUT" || -z "$SOURCE_ARCHIVE" ]] || die "choose one input release root or source archive"
[[ "$OUTPUT" = /* ]] || die "output must be an absolute path"
if [[ -n "$INPUT" ]]; then
  [[ "$INPUT" = /* ]] || die "input release root must be an absolute path"
else
  [[ "$SOURCE_ARCHIVE" = /* ]] || die "input source archive must be an absolute path"
  [[ "$SOURCE_ARCHIVE" == *.tar.gz ]] || die "input source archive must be a .tar.gz file"
fi
[[ "$JOBS" == <-> ]] || die "--jobs must be an integer"
(( JOBS >= 1 && JOBS <= 2 )) || die "--jobs must be 1 or 2"
if [[ -n "$INPUT" ]]; then
  [[ -d "$INPUT" ]] || die "input release does not exist: $INPUT"
else
  [[ -f "$SOURCE_ARCHIVE" ]] || die "input source archive does not exist: $SOURCE_ARCHIVE"
fi
[[ ! -e "$OUTPUT" && ! -L "$OUTPUT" ]] || die "output already exists: $OUTPUT"
[[ -d "$(/usr/bin/dirname "$OUTPUT")" ]] || die "output parent does not exist"
[[ -d "$DEVELOPER_DIR_VALUE" ]] || die "developer directory does not exist: $DEVELOPER_DIR_VALUE"
for command_name in cmake ninja rsync shasum otool file python3 brew tar pkg-config mktemp; do
  command -v "$command_name" >/dev/null 2>&1 || die "missing command: $command_name"
done
[[ -z "$INPUT" ]] || command -v git >/dev/null 2>&1 || die "missing command: git"
[[ "$(/usr/bin/uname -s)" == "Darwin" ]] || die "this recipe requires Darwin"
[[ "$(/usr/bin/uname -m)" == "arm64" ]] || die "this recipe is arm64-only"

cleanup_archive_temp() {
  [[ -z "$ARCHIVE_TEMP" ]] || /bin/rm -rf "$ARCHIVE_TEMP"
}
trap cleanup_archive_temp EXIT

if [[ -n "$SOURCE_ARCHIVE" ]]; then
  INPUT_MODE="published_source_archive"
  SOURCE_ARCHIVE_DIGEST="$(shasum -a 256 "$SOURCE_ARCHIVE" | /usr/bin/awk '{print $1}')"
  [[ "$SOURCE_ARCHIVE_DIGEST" == "$SOURCE_ARCHIVE_SHA256" ]] || \
    die "published source archive SHA-256 is $SOURCE_ARCHIVE_DIGEST; expected $SOURCE_ARCHIVE_SHA256"
  ARCHIVE_TEMP="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-adb-source-archive.XXXXXX")"
  ARCHIVE_ROOT_NAME="$(python3 - "$SOURCE_ARCHIVE" <<'PY'
import pathlib, posixpath, sys, tarfile

archive = pathlib.Path(sys.argv[1])
roots = set()
seen = set()
root_dirs = set()
with tarfile.open(archive, "r:gz") as tf:
    for member in tf:
        name = member.name
        if not name or name.startswith("/") or "\x00" in name:
            raise SystemExit(f"unsafe archive member name: {name!r}")
        parts = pathlib.PurePosixPath(name).parts
        if not parts or parts[0] in ("", ".", "..") or ".." in parts:
            raise SystemExit(f"archive member escapes its root: {name!r}")
        root = parts[0]
        roots.add(root)
        if name in seen:
            raise SystemExit(f"duplicate archive member: {name}")
        seen.add(name)
        if member.isdir():
            root_dirs.add(name.rstrip("/"))
        elif member.issym():
            link = member.linkname
            if not link or link.startswith("/") or "\x00" in link:
                raise SystemExit(f"unsafe archive symlink target: {name} -> {link!r}")
            target = posixpath.normpath(posixpath.join(posixpath.dirname(name), link))
            if target != root and not target.startswith(root + "/"):
                raise SystemExit(f"archive symlink escapes its root: {name} -> {link}")
        elif member.isreg():
            pass
        else:
            raise SystemExit(f"unsupported archive member type: {name}")
if len(roots) != 1:
    raise SystemExit(f"archive must have one top-level root, found {sorted(roots)}")
root = next(iter(roots))
if root not in root_dirs:
    raise SystemExit(f"archive top-level root directory is missing: {root}")
print(root)
PY
)" || die "published source archive member validation failed"
  /usr/bin/tar -xzf "$SOURCE_ARCHIVE" -C "$ARCHIVE_TEMP"
  [[ "$(shasum -a 256 "$SOURCE_ARCHIVE" | /usr/bin/awk '{print $1}')" == "$SOURCE_ARCHIVE_DIGEST" ]] || \
    die "published source archive changed during extraction"
  INPUT="$ARCHIVE_TEMP/$ARCHIVE_ROOT_NAME"
  [[ -d "$INPUT" ]] || die "published source archive root is missing: $ARCHIVE_ROOT_NAME"
  python3 - "$ARCHIVE_TEMP" "$ARCHIVE_ROOT_NAME" <<'PY'
import pathlib, sys
parent, root_name = pathlib.Path(sys.argv[1]), sys.argv[2]
entries = list(parent.iterdir())
if entries != [parent / root_name]:
    raise SystemExit(f"archive extracted unexpected top-level entries: {[x.name for x in entries]}")
PY
else
  INPUT="$(cd -P -- "$INPUT" && pwd -P)"
fi

SOURCE="$INPUT/source"
ARCHIVES="$INPUT/deps/sources"
[[ -d "$SOURCE" && -d "$ARCHIVES" ]] || die "input source or archive directory is missing"
[[ -f "$INPUT/dependency-sources.json" && -f "$INPUT/source-submodule-pins.json" && \
   -f "$INPUT/homebrew-formulae.json" ]] || die "input provenance manifest is missing"

if [[ "$INPUT_MODE" == "published_source_archive" ]]; then
  [[ -f "$INPUT/deliverable-manifest.json" && -f "$INPUT/source-files.sha256" && \
     -f "$INPUT/source-submodule-diffs/manifest.json" ]] || \
    die "published source archive is missing its deliverable manifest, hash inventory, or submodule diff manifest"
  python3 - "$INPUT" "$COMMIT" "$TAG" "$SOURCE_INVENTORY_SHA256" "$SOURCE_MANIFEST_SHA256" <<'PY'
import hashlib
import json
import pathlib
import sys

root, expected_commit, expected_tag = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
expected_inventory_sha256, expected_manifest_sha256 = sys.argv[4], sys.argv[5]
manifest = json.loads((root / "deliverable-manifest.json").read_text())
if manifest.get("schema") != "meomeoplayer.source-adb-corresponding-source.v1":
    raise SystemExit("unexpected corresponding-source manifest schema")
if manifest.get("archive_root") != root.name:
    raise SystemExit("archive root does not match deliverable manifest")
if manifest.get("hash_manifest") != "source-files.sha256":
    raise SystemExit("deliverable manifest does not bind source-files.sha256")
source = manifest.get("source")
if not isinstance(source, dict) or source.get("commit") != expected_commit or source.get("tag") != expected_tag:
    raise SystemExit("deliverable manifest source pin does not match the recipe")

inventory_path = root / "source-files.sha256"
def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1048576), b""):
            digest.update(chunk)
    return digest.hexdigest()
if sha256(inventory_path) != expected_inventory_sha256:
    raise SystemExit("published source inventory SHA-256 does not match the recipe")
if sha256(root / "deliverable-manifest.json") != expected_manifest_sha256:
    raise SystemExit("published deliverable manifest SHA-256 does not match the recipe")
rows = {}
for line_number, raw in enumerate(inventory_path.read_text().splitlines(), 1):
    if not raw.strip():
        continue
    fields = raw.split(None, 1)
    if len(fields) != 2 or len(fields[0]) != 64:
        raise SystemExit(f"invalid source inventory row {line_number}")
    digest, relative = fields
    try:
        int(digest, 16)
    except ValueError:
        raise SystemExit(f"invalid source inventory digest at row {line_number}")
    parsed = pathlib.PurePosixPath(relative)
    if parsed.is_absolute() or not parsed.parts or "." in parsed.parts or ".." in parsed.parts:
        raise SystemExit(f"unsafe source inventory path at row {line_number}: {relative}")
    normalized = parsed.as_posix()
    if normalized != relative or relative in rows:
        raise SystemExit(f"duplicate or non-canonical source inventory path: {relative}")
    path = root.joinpath(*parsed.parts)
    if not path.is_file():
        raise SystemExit(f"source inventory path is missing or not a regular file: {relative}")
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != digest:
        raise SystemExit(f"source inventory hash mismatch: {relative}")
    rows[relative] = digest

# The published inventory intentionally omits itself and the deliverable
# manifest. Every other regular file, including symlinks whose targets are
# regular files, must be represented. Dangling and directory symlinks remain
# source-tree structure and are allowed only because the archive SHA binds
# their exact entries.
actual_files = {
    path.relative_to(root).as_posix()
    for path in root.rglob("*")
    if path.is_file()
}
expected_files = set(rows) | {"source-files.sha256", "deliverable-manifest.json"}
if actual_files != expected_files:
    raise SystemExit(
        "source inventory file set mismatch: "
        f"extra={sorted(actual_files - expected_files)[:5]} "
        f"missing={sorted(expected_files - actual_files)[:5]}"
    )

included = manifest.get("included", {})
if len(rows) != included.get("total_files"):
    raise SystemExit("source inventory total does not match deliverable manifest")
for prefix, field in (("source/", "source_files"), ("deps/sources/", "dependency_archives"),
                      ("notices/", "notice_files"), ("source-submodule-diffs/", "submodule_patch_files")):
    if sum(path.startswith(prefix) for path in rows) != included.get(field):
        raise SystemExit(f"source inventory count does not match manifest field: {field}")

pins = json.loads((root / "source-submodule-pins.json").read_text())
superproject = pins.get("superproject")
if not isinstance(superproject, dict) or superproject.get("commit") != expected_commit or superproject.get("tag") != expected_tag:
    raise SystemExit("source-submodule-pins.json superproject pin does not match the recipe")
submodules = pins.get("submodules")
if not isinstance(submodules, dict) or not submodules:
    raise SystemExit("source-submodule-pins.json has no submodules")
for path, row in submodules.items():
    if not isinstance(row, dict):
        raise SystemExit(f"invalid submodule pin row: {path}")
    checked = row.get("checked_out_sha")
    pristine = row.get("pristine_gitlink_sha")
    prefix = row.get("status_prefix")
    if (not isinstance(checked, str) or len(checked) != 40 or
            not isinstance(pristine, str) or len(pristine) != 40 or
            prefix not in ("", "+")):
        raise SystemExit(f"invalid submodule pin values: {path}")
    if any(character not in "0123456789abcdefABCDEF" for character in checked + pristine):
        raise SystemExit(f"submodule pins are not hexadecimal: {path}")
    parsed_path = pathlib.PurePosixPath(path)
    if parsed_path.is_absolute() or not parsed_path.parts or "." in parsed_path.parts or ".." in parsed_path.parts:
        raise SystemExit(f"unsafe submodule path: {path}")
    if (checked != pristine) != (prefix == "+"):
        raise SystemExit(f"submodule status prefix is inconsistent with its pins: {path}")
    if not (root / "source" / path).is_dir():
        raise SystemExit(f"submodule source directory is missing: {path}")

diff_manifest_path = root / "source-submodule-diffs/manifest.json"
diff_manifest = json.loads(diff_manifest_path.read_text())
if not isinstance(diff_manifest, list):
    raise SystemExit("source-submodule-diffs/manifest.json is not a list")
seen_diffs = set()
for row in diff_manifest:
    if not isinstance(row, dict):
        raise SystemExit("invalid source-submodule-diffs manifest row")
    path = row.get("path")
    if path in seen_diffs or path not in submodules:
        raise SystemExit(f"unexpected or duplicate submodule diff: {path}")
    seen_diffs.add(path)
    pin = submodules[path]
    if row.get("base") != pin.get("pristine_gitlink_sha") or row.get("head") != pin.get("checked_out_sha"):
        raise SystemExit(f"submodule diff does not match source pin: {path}")
    for key in ("log", "patch"):
        if not isinstance(row.get(key), str) or row[key] not in rows:
            raise SystemExit(f"submodule diff file is not in the hash inventory: {path}/{key}")
    if not isinstance(row.get("patch_bytes"), int) or row["patch_bytes"] < 0:
        raise SystemExit(f"invalid patch byte count: {path}")
    if (root / row["patch"]).stat().st_size != row["patch_bytes"]:
        raise SystemExit(f"submodule patch byte count does not match the archive: {path}")

expected_diffs = {path for path, row in submodules.items()
                  if row.get("checked_out_sha") != row.get("pristine_gitlink_sha")}
if seen_diffs != expected_diffs:
    raise SystemExit(
        "submodule diff coverage does not match changed pins: "
        f"missing={sorted(expected_diffs - seen_diffs)} extra={sorted(seen_diffs - expected_diffs)}"
    )

for path in root.rglob("*"):
    if ".git" in path.relative_to(root).parts:
        raise SystemExit(f"published source archive unexpectedly contains Git metadata: {path}")
PY
else
  # COMMIT is a build input, not a label. Verify the actual checkout and every
  # materialized submodule before the ordinary copy drops the source .git data.
  [[ -d "$SOURCE/.git" ]] || die "source checkout metadata is missing: $SOURCE/.git"
  SOURCE_HEAD="$(git -C "$SOURCE" rev-parse --verify HEAD 2>/dev/null)" || die "cannot resolve source HEAD"
  [[ "$SOURCE_HEAD" == "$COMMIT" ]] || die "source HEAD is $SOURCE_HEAD; expected $COMMIT"
  SOURCE_TAG="$(git -C "$SOURCE" describe --tags --exact-match "$SOURCE_HEAD" 2>/dev/null || true)"
  [[ "$SOURCE_TAG" == "$TAG" ]] || die "source HEAD is not the exact $TAG tag (found ${SOURCE_TAG:-none})"
  python3 - "$SOURCE" "$INPUT/source-submodule-pins.json" <<'PY'
import json
import pathlib
import subprocess
import sys

source = pathlib.Path(sys.argv[1])
manifest = json.loads(pathlib.Path(sys.argv[2]).read_text())
expected = manifest.get("submodules")
if not isinstance(expected, dict) or not expected:
    raise SystemExit("source-submodule-pins.json has no submodules")

def run(*args):
    return subprocess.check_output(args, cwd=source, text=True, stderr=subprocess.STDOUT).strip()

actual = {}
for raw in run("git", "submodule", "status", "--recursive").splitlines():
    if len(raw) < 2:
        raise SystemExit(f"invalid submodule status line: {raw!r}")
    prefix = "" if raw[0] == " " else raw[0]
    fields = raw[1:].strip().split()
    if len(fields) < 2:
        raise SystemExit(f"invalid submodule status line: {raw!r}")
    actual[fields[1]] = {"status_prefix": prefix, "checked_out_sha": fields[0]}

if set(actual) != set(expected):
    raise SystemExit(
        "submodule manifest paths differ: "
        f"missing={sorted(set(expected) - set(actual))} "
        f"extra={sorted(set(actual) - set(expected))}"
    )

for path, row in expected.items():
    if not isinstance(row, dict):
        raise SystemExit(f"invalid manifest row for {path}")
    checkout = source / path
    if not checkout.is_dir():
        raise SystemExit(f"submodule checkout is missing: {path}")
    head = subprocess.check_output(
        ["git", "-C", str(checkout), "rev-parse", "--verify", "HEAD"],
        text=True,
        stderr=subprocess.STDOUT,
    ).strip()
    expected_head = row.get("checked_out_sha")
    if head != expected_head:
        raise SystemExit(f"{path}: HEAD {head} != {expected_head}")
    expected_prefix = row.get("status_prefix", "")
    if actual[path]["status_prefix"] != expected_prefix:
        raise SystemExit(
            f"{path}: status prefix {actual[path]['status_prefix']!r} != {expected_prefix!r}"
        )
    dirty = subprocess.check_output(
        ["git", "-C", str(checkout), "status", "--porcelain", "--untracked-files=all"],
        text=True,
        stderr=subprocess.STDOUT,
    ).strip()
    if dirty:
        raise SystemExit(f"{path}: submodule worktree is dirty")

status = subprocess.check_output(
    ["git", "status", "--short", "--untracked-files=all"],
    cwd=source,
    text=True,
    stderr=subprocess.STDOUT,
)
for raw in status.splitlines():
    path = raw[3:] if len(raw) >= 4 else ""
    if path and path not in expected:
        raise SystemExit(f"unexpected source worktree change: {raw}")
PY
fi

# Match the source archive pins to the Homebrew snapshot used by the completed
# candidate. This prevents a newer formula from being silently accepted just
# because the active `brew --prefix` happens to resolve to it.
python3 - "$INPUT/dependency-sources.json" "$INPUT/homebrew-formulae.json" "$LIBUSB_VERSION" "$PCRE2_VERSION" <<'PY'
import json
import pathlib
import sys

dependencies = {
    row["name"]: row
    for row in json.loads(pathlib.Path(sys.argv[1]).read_text())
}
formulae = {
    row["name"]: row
    for row in json.loads(pathlib.Path(sys.argv[2]).read_text()).get("formulae", [])
}
for name, expected_version in (("libusb", sys.argv[3]), ("pcre2", sys.argv[4])):
    dependency = dependencies.get(name)
    formula = formulae.get(name)
    if not dependency or not formula:
        raise SystemExit(f"{name}: missing dependency or Homebrew formula record")
    stable = formula.get("versions", {}).get("stable")
    checksum = formula.get("urls", {}).get("stable", {}).get("checksum")
    if stable != expected_version:
        raise SystemExit(f"{name}: formula snapshot is {stable}; expected {expected_version}")
    if checksum != dependency.get("sha256"):
        raise SystemExit(f"{name}: formula source checksum does not match dependency pin")
    installed = {row.get("version") for row in formula.get("installed", [])}
    if expected_version not in installed:
        raise SystemExit(f"{name}: pinned version {expected_version} is not recorded as installed")
    if formula.get("linked_keg") != expected_version:
        raise SystemExit(f"{name}: linked keg is {formula.get('linked_keg')}; expected {expected_version}")
PY

# The source contains public cryptographic test fixtures, including files
# named *.key and PEM/PKCS#12 fixtures containing private-key markers. Accept
# those only when the path and bytes match the published corresponding-source
# inventory. A user-added or edited candidate therefore remains rejected.
if [[ "$INPUT_MODE" == "published_source_archive" ]]; then
  PUBLISHED_INVENTORY="$INPUT/source-files.sha256"
  PUBLISHED_MANIFEST="$INPUT/deliverable-manifest.json"
else
  PUBLISHED_INVENTORY="$INPUT/source-notices-stage/source-files.sha256"
  PUBLISHED_MANIFEST="$INPUT/source-notices-stage/deliverable-manifest.json"
fi
[[ -f "$PUBLISHED_INVENTORY" && -f "$PUBLISHED_MANIFEST" ]] || \
  die "bound published source inventory is missing"
python3 - "$INPUT" "$SOURCE" "$INPUT/deps" "$PUBLISHED_INVENTORY" "$PUBLISHED_MANIFEST" \
  "$SOURCE_INVENTORY_SHA256" "$SOURCE_MANIFEST_SHA256" "$COMMIT" "$TAG" <<'PY'
import hashlib
import json
import os
import pathlib
import re
import sys

input_root, source_root, deps_root = (pathlib.Path(x) for x in sys.argv[1:4])
inventory_path, manifest_path = pathlib.Path(sys.argv[4]), pathlib.Path(sys.argv[5])
expected_inventory_sha256, expected_manifest_sha256 = sys.argv[6:8]
expected_commit, expected_tag = sys.argv[8:10]

def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1048576), b""):
            digest.update(chunk)
    return digest.hexdigest()

if sha256(inventory_path) != expected_inventory_sha256:
    raise SystemExit("published source inventory SHA-256 does not match the recipe")
if sha256(manifest_path) != expected_manifest_sha256:
    raise SystemExit("published deliverable manifest SHA-256 does not match the recipe")
manifest = json.loads(manifest_path.read_text())
if manifest.get("schema") != "meomeoplayer.source-adb-corresponding-source.v1":
    raise SystemExit("unexpected published source manifest schema")
source_pin = manifest.get("source")
if not isinstance(source_pin, dict) or source_pin.get("commit") != expected_commit or source_pin.get("tag") != expected_tag:
    raise SystemExit("published source manifest pin does not match the recipe")
if manifest.get("hash_manifest") != "source-files.sha256":
    raise SystemExit("published source manifest does not bind source-files.sha256")

rows = {}
for line_number, raw in enumerate(inventory_path.read_text().splitlines(), 1):
    if not raw.strip():
        continue
    fields = raw.split(None, 1)
    if len(fields) != 2 or len(fields[0]) != 64 or fields[1] in rows:
        raise SystemExit(f"invalid published source inventory row {line_number}")
    rows[fields[1]] = fields[0]
if len(rows) != manifest.get("included", {}).get("total_files"):
    raise SystemExit("published source inventory total does not match its manifest")

candidate_suffixes = {".p12", ".pfx", ".key"}
candidate_names = {"id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"}
private_marker = re.compile(rb"BEGIN [A-Z0-9 _-]*PRIVATE KEY")
for root in (source_root, deps_root):
    for directory, dirnames, filenames in os.walk(root, topdown=True, followlinks=False):
        dirnames[:] = [name for name in dirnames if name != ".git"]
        for name in filenames:
            path = pathlib.Path(directory) / name
            if not path.is_file():
                continue
            filename_candidate = path.name in candidate_names or path.suffix in candidate_suffixes
            size = path.stat().st_size
            data = path.read_bytes() if filename_candidate or size < 16 * 1024 * 1024 else None
            marker_candidate = data is not None and private_marker.search(data) is not None
            if not filename_candidate and not marker_candidate:
                continue
            relative = path.relative_to(input_root).as_posix()
            expected = rows.get(relative)
            actual = hashlib.sha256(data).hexdigest() if data is not None else sha256(path)
            if expected is None or actual != expected:
                raise SystemExit(f"refusing unbound private-key candidate: {relative}")
PY

OUTPUT="$(/usr/bin/python3 - "$OUTPUT" <<'PY'
import os, sys
print(os.path.abspath(sys.argv[1]))
PY
)"
[[ ! -e "$OUTPUT" && ! -L "$OUTPUT" ]] || die "output appeared during validation"
mkdir -p "$OUTPUT"/{logs,provenance/source-release,deps/sources,deps/extracted,build-deps,prefix,prefix/include,build-adb,stage}
COMMANDS="$OUTPUT/provenance/completed-commands.txt"
: > "$COMMANDS"
print -r -- "# input=$INPUT" >> "$COMMANDS"
print -r -- "# input_mode=$INPUT_MODE" >> "$COMMANDS"
[[ -z "$SOURCE_ARCHIVE_DIGEST" ]] || print -r -- "# source_archive_sha256=$SOURCE_ARCHIVE_DIGEST" >> "$COMMANDS"
print -r -- "# output=$OUTPUT" >> "$COMMANDS"

record() { printf '%q ' "$@" >> "$COMMANDS"; print >> "$COMMANDS"; }
run() {
  local log="$1"
  shift
  record "$@"
  print -r -- "[$NAME] $*"
  "$@" > "$log" 2>&1 || { local rc=$?; /bin/cat "$log"; die "exit $rc; see $log"; }
  /bin/cat "$log"
}

# Use a regular rsync copy: no --link-dest and no hardlinks into the protected
# release. Existing reviewed post-CMake vendor heads are consumed as-is.
record /usr/bin/rsync -a --exclude=.git "$SOURCE/" "$OUTPUT/source/"
/usr/bin/rsync -a --exclude=.git "$SOURCE/" "$OUTPUT/source/"
/bin/cp -p "$INPUT/dependency-sources.json" "$INPUT/source-submodule-pins.json" "$OUTPUT/provenance/source-release/"
/bin/cp -p "$INPUT/homebrew-formulae.json" "$OUTPUT/provenance/source-release/"
/bin/cp -p "$PUBLISHED_INVENTORY" "$PUBLISHED_MANIFEST" "$OUTPUT/provenance/source-release/"
[[ ! -f "$INPUT/provenance.json" ]] || /bin/cp -p "$INPUT/provenance.json" "$OUTPUT/provenance/source-release/"
if [[ "$INPUT_MODE" == "published_source_archive" ]]; then
  /bin/cp -p "$INPUT/source-submodule-provenance.txt" "$INPUT/RECREATE.md" "$INPUT/SOURCE-REVIEW.md" \
    "$OUTPUT/provenance/source-release/"
  /usr/bin/rsync -a "$INPUT/source-submodule-diffs/" \
    "$OUTPUT/provenance/source-release/source-submodule-diffs/"
fi

# Verify every archive against both the release manifest and the reviewed pin,
# then copy it into output before extracting.
python3 - "$INPUT/dependency-sources.json" "$ARCHIVES" "$OUTPUT/deps/sources" "$OUTPUT/provenance/archive-verification.json" <<'PY'
import hashlib, json, pathlib, shutil, sys
manifest, source, dest, receipt = map(pathlib.Path, sys.argv[1:])
expected = {
 "abseil":("abseil-20260107.1.tar.gz","4314e2a7cbac89cac25a2f2322870f343d81579756ceff7f431803c2c9090195"),
 "protobuf":("protobuf-34.1.tar.gz","e4e6ff10760cf747a2decd1867741f561b216bd60cc4038c87564713a6da1848"),
 "brotli":("brotli-1.2.0.tar.gz","816c96e8e8f193b40151dad7e8ff37b1221d019dbcb9c35cd3fadbfe6477dfec"),
 "lz4":("lz4-1.10.0.tar.gz","537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b"),
 "zstd":("zstd-1.5.7.tar.gz","37d7284556b20954e56e1ca85b80226768902e2edabd3b649e9e72c0c9012ee3"),
 "libusb":("libusb-1.0.30.tar.bz2","fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf"),
 "googletest":("googletest-1.18.0.tar.gz","6e3191c1455468b3fc35a417fb565c1c5071aee1b7e7f85e30cf48a98d37d8b5"),
 "pcre2":("pcre2-10.49.tar.bz2","53c156e1ba416a20da8e65395daa132da0d80e76910424caca3fcdae7831d384"),
}
items = {x["name"]: x for x in json.loads(manifest.read_text())}
rows = []
for name, (filename, expected_hash) in expected.items():
    item = items.get(name)
    if not item or pathlib.PurePosixPath(item.get("archive","")).name != filename:
        raise SystemExit(f"{name}: archive manifest mismatch")
    if item.get("sha256") != expected_hash:
        raise SystemExit(f"{name}: manifest pin mismatch")
    path = source / filename
    if not path.is_file():
        raise SystemExit(f"{name}: missing archive {path}")
    h = hashlib.sha256(path.read_bytes()).hexdigest()
    if h != expected_hash:
        raise SystemExit(f"{name}: {h} != {expected_hash}")
    shutil.copy2(path, dest / filename)
    rows.append({"name": name, "archive": filename, "version": item.get("version"),
                 "license": item.get("license"), "sha256": h, "url": item.get("url")})
receipt.write_text(json.dumps({"schema":1,"verified":True,"dependencies":rows},
                             indent=2, sort_keys=True)+"\n")
PY

extract() {
  local archive="$1"
  local expected="$2"
  [[ ! -e "$OUTPUT/deps/extracted/$expected" ]] || die "extraction target exists: $expected"
  if [[ "$archive" == *.tar.gz ]]; then
    record /usr/bin/tar -xzf "$OUTPUT/deps/sources/$archive" -C "$OUTPUT/deps/extracted"
    /usr/bin/tar -xzf "$OUTPUT/deps/sources/$archive" -C "$OUTPUT/deps/extracted"
  else
    record /usr/bin/tar -xjf "$OUTPUT/deps/sources/$archive" -C "$OUTPUT/deps/extracted"
    /usr/bin/tar -xjf "$OUTPUT/deps/sources/$archive" -C "$OUTPUT/deps/extracted"
  fi
  [[ -d "$OUTPUT/deps/extracted/$expected" ]] || die "archive did not produce $expected"
}
extract abseil-20260107.1.tar.gz abseil-cpp-20260107.1
extract protobuf-34.1.tar.gz protobuf-34.1
extract brotli-1.2.0.tar.gz brotli-1.2.0
extract lz4-1.10.0.tar.gz lz4-1.10.0
extract zstd-1.5.7.tar.gz zstd-1.5.7
extract libusb-1.0.30.tar.bz2 libusb-1.0.30
extract googletest-1.18.0.tar.gz googletest-1.18.0
extract pcre2-10.49.tar.bz2 pcre2-10.49

# The completed candidate used Homebrew's dynamic libusb and configure-only
# PCRE2 inputs. Keep that boundary reproducible by resolving the active opt
# links to exact Cellar versions; the verified source archives remain
# provenance evidence and are not silently treated as the built libraries.
LIBUSB_OPT_PREFIX="$(brew --prefix libusb)"
PCRE2_OPT_PREFIX="$(brew --prefix pcre2)"
LIBUSB_PREFIX="$(cd -P -- "$LIBUSB_OPT_PREFIX" && pwd -P)"
PCRE2_PREFIX="$(cd -P -- "$PCRE2_OPT_PREFIX" && pwd -P)"
[[ "$LIBUSB_PREFIX" == */Cellar/libusb/$LIBUSB_VERSION ]] || die "active libusb is not pinned to $LIBUSB_VERSION: $LIBUSB_PREFIX"
[[ "$PCRE2_PREFIX" == */Cellar/pcre2/$PCRE2_VERSION ]] || die "active pcre2 is not pinned to $PCRE2_VERSION: $PCRE2_PREFIX"
[[ -f "$LIBUSB_PREFIX/include/libusb-1.0/libusb.h" ]] || die "libusb header is missing"
[[ -f "$LIBUSB_PREFIX/lib/libusb-1.0.0.dylib" ]] || die "libusb dylib is missing"
[[ -f "$PCRE2_PREFIX/include/pcre2.h" ]] || die "pcre2 header is missing"
BREW_PKG_CONFIG_PATH="$LIBUSB_PREFIX/lib/pkgconfig:$PCRE2_PREFIX/lib/pkgconfig"
[[ "$(PKG_CONFIG_PATH="$BREW_PKG_CONFIG_PATH" pkg-config --modversion libusb-1.0)" == "$LIBUSB_VERSION" ]] || die "pkg-config libusb version is not $LIBUSB_VERSION"
[[ "$(PKG_CONFIG_PATH="$BREW_PKG_CONFIG_PATH" pkg-config --modversion libpcre2-8)" == "$PCRE2_VERSION" ]] || die "pkg-config pcre2 version is not $PCRE2_VERSION"
LIBUSB_DYLIB="$LIBUSB_PREFIX/lib/libusb-1.0.0.dylib"
PCRE2_DYLIB="$PCRE2_PREFIX/lib/libpcre2-8.0.dylib"
[[ -f "$PCRE2_DYLIB" ]] || die "pcre2 dylib is missing"
ln -s "$LIBUSB_PREFIX/include/libusb-1.0" "$OUTPUT/prefix/include/libusb-1.0"
# This is the only Homebrew header boundary: no generic Homebrew include.
export DEVELOPER_DIR="$DEVELOPER_DIR_VALUE"
export CC=/usr/bin/clang
export CXX=/usr/bin/clang++
export PKG_CONFIG_PATH="$OUTPUT/prefix/lib/pkgconfig:$BREW_PKG_CONFIG_PATH"

COMMON=(
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$OUTPUT/prefix"
  -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_OSX_ARCHITECTURES=arm64
  -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0 -DCMAKE_POSITION_INDEPENDENT_CODE=ON
)

ABSEIL=("$COMMON[@]" -DCMAKE_CXX_STANDARD=20 -DCMAKE_CXX_STANDARD_REQUIRED=ON
  -DBUILD_SHARED_LIBS=OFF -DABSL_BUILD_TESTING=OFF
  -DABSL_BUILD_TEST_HELPERS=OFF -DABSL_PROPAGATE_CXX_STD=ON)
run "$OUTPUT/logs/configure-abseil.log" cmake --fresh -S "$OUTPUT/deps/extracted/abseil-cpp-20260107.1" \
  -B "$OUTPUT/build-deps/abseil" -G Ninja "$ABSEIL[@]"
run "$OUTPUT/logs/build-abseil.log" cmake --build "$OUTPUT/build-deps/abseil" --target install --parallel "$JOBS"

PROTOBUF=("$COMMON[@]" -DCMAKE_CXX_STANDARD=20 -DCMAKE_CXX_STANDARD_REQUIRED=ON
  -DBUILD_SHARED_LIBS=OFF -Dprotobuf_BUILD_SHARED_LIBS=OFF
  -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_CONFORMANCE=OFF
  -Dprotobuf_BUILD_EXAMPLES=OFF -Dprotobuf_BUILD_PROTOBUF_BINARIES=ON
  -Dprotobuf_BUILD_PROTOC_BINARIES=ON -Dprotobuf_BUILD_LIBPROTOC=ON
  -Dprotobuf_BUILD_LIBUPB=ON -Dprotobuf_WITH_ZLIB=ON
  -Dprotobuf_LOCAL_DEPENDENCIES_ONLY=ON -Dprotobuf_FORCE_FETCH_DEPENDENCIES=OFF
  -DCMAKE_PREFIX_PATH="$OUTPUT/prefix")
run "$OUTPUT/logs/configure-protobuf.log" cmake --fresh -S "$OUTPUT/deps/extracted/protobuf-34.1" \
  -B "$OUTPUT/build-deps/protobuf" -G Ninja "$PROTOBUF[@]"
run "$OUTPUT/logs/build-protobuf.log" cmake --build "$OUTPUT/build-deps/protobuf" --target install --parallel "$JOBS"

BROTLI=("$COMMON[@]" -DBUILD_SHARED_LIBS=OFF -DBROTLI_BUILD_TOOLS=OFF
  -DBROTLI_BUILD_FOR_PACKAGE=OFF -DBROTLI_DISABLE_TESTS=ON)
run "$OUTPUT/logs/configure-brotli.log" cmake --fresh -S "$OUTPUT/deps/extracted/brotli-1.2.0" \
  -B "$OUTPUT/build-deps/brotli" -G Ninja "$BROTLI[@]"
run "$OUTPUT/logs/build-brotli.log" cmake --build "$OUTPUT/build-deps/brotli" --target install --parallel "$JOBS"

LZ4=("$COMMON[@]" -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON
  -DLZ4_BUILD_CLI=OFF -DLZ4_POSITION_INDEPENDENT_LIB=ON)
run "$OUTPUT/logs/configure-lz4.log" cmake --fresh -S "$OUTPUT/deps/extracted/lz4-1.10.0/build/cmake" \
  -B "$OUTPUT/build-deps/lz4" -G Ninja "$LZ4[@]"
run "$OUTPUT/logs/build-lz4.log" cmake --build "$OUTPUT/build-deps/lz4" --target install --parallel "$JOBS"

ZSTD=("$COMMON[@]" -DBUILD_SHARED_LIBS=OFF -DZSTD_BUILD_STATIC=ON
  -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_CONTRIB=OFF
  -DZSTD_BUILD_TESTS=OFF)
run "$OUTPUT/logs/configure-zstd.log" cmake --fresh -S "$OUTPUT/deps/extracted/zstd-1.5.7/build/cmake" \
  -B "$OUTPUT/build-deps/zstd" -G Ninja "$ZSTD[@]"
run "$OUTPUT/logs/build-zstd.log" cmake --build "$OUTPUT/build-deps/zstd" --target install --parallel "$JOBS"

GTEST="$OUTPUT/deps/extracted/googletest-1.18.0/googletest/include"
[[ -f "$GTEST/gtest/gtest_prod.h" ]] || die "GoogleTest header is incomplete"
ADB=(
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$OUTPUT/stage"
  -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_PREFIX_PATH="$OUTPUT/prefix"
  -DProtobuf_DIR="$OUTPUT/prefix/lib/cmake/protobuf"
  -Dabsl_DIR="$OUTPUT/prefix/lib/cmake/absl" -DProtobuf_USE_STATIC_LIBS=ON
  -DProtobuf_INCLUDE_DIR="$OUTPUT/prefix/include" -DProtobuf_INCLUDE_DIRS="$OUTPUT/prefix/include"
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0
  -DCMAKE_CXX_STANDARD=20 -DCMAKE_CXX_STANDARD_REQUIRED=ON
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DANDROID_TOOLS_PATCH_VENDOR=OFF
  -DANDROID_TOOLS_USE_BUNDLED_FMT=ON -DANDROID_TOOLS_ADB_ENABLE_MDNS=OFF
  -DANDROID_TOOLS_USE_BUNDLED_LIBUSB=OFF -DANDROID_TOOLS_LIBUSB_ENABLE_UDEV=OFF
  -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF
  "-DCMAKE_C_FLAGS=-I$GTEST" "-DCMAKE_CXX_FLAGS=-I$GTEST")
run "$OUTPUT/logs/configure-adb.log" cmake --fresh -S "$OUTPUT/source" -B "$OUTPUT/build-adb" -G Ninja "$ADB[@]"
run "$OUTPUT/logs/build-adb.log" cmake --build "$OUTPUT/build-adb" --target adb --parallel "$JOBS"

ARTIFACT="$OUTPUT/build-adb/vendor/adb"
[[ -x "$ARTIFACT" ]] || die "adb is missing or not executable"
file "$ARTIFACT" > "$OUTPUT/provenance/adb-file.txt"
otool -L "$ARTIFACT" > "$OUTPUT/provenance/adb-otool-L.txt"
otool -l "$ARTIFACT" > "$OUTPUT/provenance/adb-otool-load-commands.txt"

# Audit the final closure: only the explicitly dynamic LGPL libusb may be a
# non-system Homebrew dependency; the five static libraries must not appear.
python3 - "$ARTIFACT" "$OUTPUT/provenance/adb-closure.json" <<'PY'
import hashlib, json, pathlib, subprocess, sys
binary, receipt = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
lines = subprocess.check_output(["otool","-L",str(binary)], text=True).splitlines()
deps = [x.strip().split(" (",1)[0] for x in lines[1:] if x.strip()]
bad = [x for x in deps if any(y in x.lower() for y in ("absl","protobuf","brotli","lz4","zstd"))]
if bad: raise SystemExit("static dependency leaked into closure: "+repr(bad))
hb = [x for x in deps if x.startswith("/opt/homebrew/")]
if [x for x in hb if "libusb" not in pathlib.Path(x).name.lower()]:
    raise SystemExit("unexpected Homebrew runtime dependency")
if not any("libusb" in x.lower() for x in deps):
    raise SystemExit("dynamic libusb dependency is absent")
load = subprocess.check_output(["otool","-l",str(binary)], text=True)
if "minos 27.0" not in load: raise SystemExit("deployment target is not macOS 27")
receipt.write_text(json.dumps({
 "schema":1, "artifact":str(binary), "sha256":hashlib.sha256(binary.read_bytes()).hexdigest(),
 "architecture":"arm64", "deployment_target":"27.0",
 "static_dependencies":["abseil","protobuf","brotli","lz4","zstd"],
 "dynamic_dependencies":[x for x in deps if "libusb" in x.lower()],
 "all_dependencies":deps,
}, indent=2, sort_keys=True)+"\n")
PY

# Documentation only. Parent-owned package-platform-tools.py is not run here.
/usr/bin/python3 - "$OUTPUT/provenance/package-recipe.json" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
path.write_text(json.dumps({
 "schema":1, "status":"recipe_only_unpacked_build",
 "input_binary":"build-adb/vendor/adb",
 "package_layout":{"binary":"bin/adb","dynamic_libraries":"lib/"},
 "steps":["copy adb","copy only non-system dynamic closure","rewrite libusb to @executable_path/../lib/libusb-1.0.0.dylib",
         "rewrite dylib IDs to @loader_path","delete /opt/homebrew/lib LC_RPATH","ad-hoc sign and audit"],
 "expected_dynamic_boundary":["libusb-1.0.0.dylib"],
 "forbidden_dynamic_names":["absl","protobuf","brotli","lz4","zstd"],
 "license_boundary":"Keep LGPL libusb dynamic and replaceable; static archives are embedded in adb.",
 "packaging_script":"Scripts/package-platform-tools.py --expected-dylibs=1 (parent-owned; not run here)"
}, indent=2, sort_keys=True)+"\n")
PY

# Stable source inventory proves what the ordinary source copy contained.
/usr/bin/python3 - "$OUTPUT/source" "$OUTPUT/provenance/source-tree.sha256" <<'PY'
import hashlib, pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
rows=[]
for path in sorted(root.rglob("*")):
    if path.is_file() and not path.is_symlink():
        rows.append(hashlib.sha256(path.read_bytes()).hexdigest()+"  "+path.relative_to(root).as_posix()+"\n")
out.write_text("".join(rows))
PY

python3 - "$OUTPUT" "$INPUT" "$OUTPUT/provenance/static-deps-provenance.json" \
  "$JOBS" "$COMMIT" "$TAG" "$LIBUSB_VERSION" "$PCRE2_VERSION" \
  "$LIBUSB_PREFIX" "$PCRE2_PREFIX" "$LIBUSB_DYLIB" "$PCRE2_DYLIB" \
  "$DEVELOPER_DIR_VALUE" "$INPUT_MODE" "$SOURCE_ARCHIVE_DIGEST" "$ARCHIVE_ROOT_NAME" \
  "$PUBLISHED_INVENTORY" "$PUBLISHED_MANIFEST" <<'PY'
import datetime, hashlib, json, pathlib, sys
out, source, receipt = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
jobs, commit, tag, libusb_version, pcre2_version = int(sys.argv[4]), sys.argv[5], sys.argv[6], sys.argv[7], sys.argv[8]
libusb, pcre2, libusb_dylib, pcre2_dylib, developer = sys.argv[9], sys.argv[10], pathlib.Path(sys.argv[11]), pathlib.Path(sys.argv[12]), sys.argv[13]
input_mode, source_archive_sha256, archive_root = sys.argv[14], sys.argv[15], sys.argv[16]
published_inventory, published_manifest = pathlib.Path(sys.argv[17]), pathlib.Path(sys.argv[18])
def sha(path):
    h=hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda:f.read(1048576),b""): h.update(chunk)
    return h.hexdigest()
submodules = json.loads((source/"source-submodule-pins.json").read_text())["submodules"]
source_record = {
 "release_root":str(source), "tag":tag, "commit":commit, "verified":True,
 "input_mode":input_mode,
 "git_metadata_verified":input_mode == "git_checkout",
 "identity_verification":("git_rev_parse_and_exact_tag" if input_mode == "git_checkout"
                           else "published_archive_manifest_and_hash_inventory"),
 "source_tree_inventory_verified":input_mode == "published_source_archive",
 "secret_filter":"published_inventory_path_and_sha256",
 "submodules":submodules,
 "metadata_sha256":{x:sha(source/x) for x in ("dependency-sources.json","source-submodule-pins.json","homebrew-formulae.json")},
}
source_record["metadata_sha256"].update({
 "source-files.sha256":sha(published_inventory),
 "deliverable-manifest.json":sha(published_manifest),
})
if input_mode == "published_source_archive":
    source_record["published_archive"] = {
        "archive_root":archive_root,
        "sha256":source_archive_sha256,
        "hash_manifest":"source-files.sha256",
        "deliverable_manifest_sha256":sha(source/"deliverable-manifest.json"),
        "source_files_sha256":sha(source/"source-files.sha256"),
    }
receipt.write_text(json.dumps({
 "schema":1, "status":"BUILD_COMPLETE_UNPACKAGED",
 "generated_at_utc":datetime.datetime.now(datetime.timezone.utc).isoformat(),
 "platform":{"os":"macOS","architecture":"arm64","deployment_target":"27.0","developer_dir":developer,"jobs":jobs},
 "source":source_record,
 "dependencies":{"static":["abseil","protobuf","brotli","lz4","zstd"],
                 "dynamic":{"libusb":{"license":"LGPL-2.1-or-later","version":libusb_version,
                                         "prefix":libusb,
                                         "source_archive":"deps/sources/libusb-1.0.30.tar.bz2",
                                         "source_archive_sha256":sha(out/"deps/sources/libusb-1.0.30.tar.bz2"),
                                         "source_archive_is_provenance_only":True,
                                         "formula_snapshot":"homebrew-formulae.json",
                                         "formula_snapshot_sha256":sha(source/"homebrew-formulae.json"),
                                         "dylib":str(libusb_dylib),
                                         "dylib_sha256":sha(libusb_dylib)}},
                 "configure_only_host":{"pcre2":{"license":"BSD-3-Clause","version":pcre2_version,
                                                    "prefix":pcre2,
                                                    "source_archive":"deps/sources/pcre2-10.49.tar.bz2",
                                                    "source_archive_sha256":sha(out/"deps/sources/pcre2-10.49.tar.bz2"),
                                                    "source_archive_is_provenance_only":True,
                                                    "formula_snapshot":"homebrew-formulae.json",
                                                    "formula_snapshot_sha256":sha(source/"homebrew-formulae.json"),
                                                    "direct_runtime_dependency":False,
                                                    "dylib":str(pcre2_dylib),
                                                    "dylib_sha256":sha(pcre2_dylib)}},
                 "header_only":["googletest"]},
 "artifact":{"path":"build-adb/vendor/adb","sha256":sha(out/"build-adb/vendor/adb")},
 "logs":sorted(str(x.relative_to(out)) for x in (out/"logs").glob("*.log")),
 "package_recipe":"provenance/package-recipe.json","network_used":False,"private_key_copy":False
}, indent=2, sort_keys=True)+"\n")
PY
print -r -- "[$NAME] complete: $OUTPUT"
print -r -- "[$NAME] unpackaged adb: $OUTPUT/build-adb/vendor/adb"
print -r -- "[$NAME] provenance: $OUTPUT/provenance/static-deps-provenance.json"
