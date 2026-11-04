#!/bin/zsh

# Build the official AOSP Android Emulator host engine for MeoMeoPlayer on
# macOS Apple Silicon. This owns only the host checkout and its output.

set -euo pipefail

SCRIPT_DIR="$(/usr/bin/dirname "$0")"
REPO_ROOT="$(/usr/bin/cd "$SCRIPT_DIR/.." && /bin/pwd)"
MANIFEST_URL="https://android.googlesource.com/platform/manifest"
MANIFEST_BRANCH="emu-main-dev"
REPO_LAUNCHER_URL="https://storage.googleapis.com/git-repo-downloads/repo"
REPO_LAUNCHER_SHA256="1211b57b57e4122a9c546295a59b37d24068f1164d0e87bef096d5323c413e4f"

ENGINE_ROOT="$HOME/Library/Developer/MeoMeoPlayer/AndroidEngine"
SOURCE_CACHE="$HOME/Library/Caches/MeoMeoPlayer/AndroidEngineSource"
LOG_ROOT="$HOME/Library/Logs/MeoMeoPlayer/AndroidEngine"
SOURCE_ROOT="$ENGINE_ROOT/source"
REPO_CACHE="$SOURCE_CACHE/repo"
PREBUILT_MANIFEST="$SOURCE_CACHE/manifest-$MANIFEST_BRANCH.xml"
PROVENANCE_DIR="$ENGINE_ROOT/provenance"
PINNED_MANIFEST_PATH="$PROVENANCE_DIR/pinned-manifest.xml"
ARTIFACT_DIR="$ENGINE_ROOT/artifacts"
BUILD_ROOT="$ENGINE_ROOT/build"
DIST_ROOT="$ARTIFACT_DIR/distribution"
STATUS_PATH="$ENGINE_ROOT/status.json"
PROVENANCE_PATH="$PROVENANCE_DIR/source-provenance.json"
REPO_PATH="$REPO_CACHE/repo"
PATCH_ROOT="$REPO_ROOT/NativeRuntime/AndroidEngine/patches"
HOST_SDK_PATCH="$PATCH_ROOT/0001-allow-macos-sdk-26.5.patch"
HOST_PREBUILT_PATCH="$PATCH_ROOT/0002-reuse-prebuilts-distribution-directory.patch"
HOST_TEST_TARGETS_PATCH="$PATCH_ROOT/0003-optional-upstream-unit-targets.patch"
CANONICAL_QEMU_PATCHES=(
  "$HOST_SDK_PATCH"
  "$HOST_PREBUILT_PATCH"
  "$HOST_TEST_TARGETS_PATCH"
)
CALLBACK_GRPC_PATCH="$PATCH_ROOT/0004-grpc-callback-null-function.patch"
CALLBACK_QEMU_PATCH="$PATCH_ROOT/0005-netsim-callback-null-factory.patch"
CALLBACK_PATCH_SET_SHA256="0307b9322d7aeec72a19630e822e0a80a567c10250a9b6db7dfb4854740f5e70"
CALLBACK_GRPC_PATCH_SHA256="94ed3e7ba02b88915e143e7b5f551fd12724a363e39b5e84e0e6f7368fd693e5"
CALLBACK_QEMU_PATCH_SHA256="248d5b311189acf6808e63dd2433e3f21dd44587e54daae5479f2c05b6421eb1"
CALLBACK_GRPC_BASELINE_COMMIT="fea7de5acfa2da17203f8eea78f974b41bcb6807"
CALLBACK_GRPC_BASELINE_BLOB="6227e7942507fa4838b499ded55045e4378872b0"
CALLBACK_GRPC_BASELINE_FILE="include/grpcpp/support/callback_common.h"
CALLBACK_QEMU_BASELINE_COMMIT="f0c183f1cc7456ecd6f3607f2f47893768ae4334"
CALLBACK_QEMU_BASELINE_BLOB="b1bda8b22c1a2319ab3427728f0135640df27c48"
CALLBACK_QEMU_BASELINE_FILE="android-qemu2-glue/netsim/PacketStreamTransport.cpp"
CALLBACK_INVALIDATION_MARKER="$BUILD_ROOT/.meomeoplayer-netsim-callback-consumers.json"
CALLBACK_HOLDS_PATCH="$PATCH_ROOT/0006-netsim-callback-holds.patch"
CALLBACK_HOLDS_PATCH_SHA256="7b3228117ac531b496a0cea153ef5e0a430823662af2094b541a49a0d6cca2e7"
CALLBACK_HOLDS_PROVENANCE="$PATCH_ROOT/0006-netsim-callback-holds.provenance.json"
CALLBACK_HOLDS_INVALIDATION_MARKER="$BUILD_ROOT/.meomeoplayer-netsim-callback-holds-consumers.json"
CALLBACK_HOLDS_BASELINE_COMMIT="f0c183f1cc7456ecd6f3607f2f47893768ae4334"
CALLBACK_HOLDS_BASELINES=()
GFXSTREAM_PROJECT="hardware/google/gfxstream"
GFXSTREAM_BASELINE_COMMIT="04d0287b04f72d908c621a919fa2ea5c563b1a66"
GFXSTREAM_ANGLE_PATCH="$PATCH_ROOT/new0004-explicit-angle-libraries.patch"
GFXSTREAM_ANGLE_PATCH_SHA256="4c17d00c12093427c90292dff00723a0458946754e2b36342dc50e4eeebfc405"
GFXSTREAM_ANGLE_BASELINES=(
  "host/gl/glestranslator/egl/egl_os_api_egl.cpp|9a9038dae7658b35ed98b738ec1b3bb4b2f0763a"
)
GFXSTREAM_EGL_PROFILE_PATCH="$PATCH_ROOT/new0005-egl-on-egl-es-profile.patch"
GFXSTREAM_EGL_PROFILE_PATCH_SHA256="ed61791680a730e9777ab7b1b25f2d6d84d81b322546a77820b002428e63cff2"
GFXSTREAM_EGL_PROFILE_BASELINES=(
  "host/gl/gles_version_detector.cpp|34415eb02cae7dbd620e82d9f60ae16e2edcf3ea"
)
GFXSTREAM_COLORBUFFER_PATCH="$PATCH_ROOT/new0006-colorbuffer-lifetime.patch"
GFXSTREAM_COLORBUFFER_PATCH_SHA256="b0a799ae187f93666c8e44c6e537f6cb2b76c0034dfcd33abfbfd3d438be785b"
GFXSTREAM_COLORBUFFER_BASELINES=(
  "host/common/include/gfxstream/host/global_state.h|81f87bd2d65528de42b7ce104e50d31320bde30b"
  "host/frame_buffer.cpp|be726e60e5ab31e555cec58bbb4f9c0a73a211a1"
  "host/frame_buffer_unittest.cpp|1429d6a64636a17e8056a9b6354df256291ca07c"
  "host/vulkan/vk_decoder_global_state.cpp|d7bd6c630e70776870abcf4590459a9c58fd6b6c"
  "host/vulkan/vk_decoder_internal_structs.h|ed166d7289351ebfc053d28bd68bb0e1c265031a"
)
GFXSTREAM_IOSURFACE_FENCE_PATCH="$PATCH_ROOT/new0017-iosurface-fence-poll-lock-scope.patch"
GFXSTREAM_IOSURFACE_FENCE_PROVENANCE="$PATCH_ROOT/new0017-iosurface-fence-poll-lock-scope.provenance.json"
GFXSTREAM_IOSURFACE_FENCE_PATCH_SHA256="f681ba4852276ef95c724aebf98f9da195a73e708a0b560468fc7ef98e698909"
GFXSTREAM_IOSURFACE_CANDIDATE_ROOT="$ENGINE_ROOT/candidates/new0017-iosurface-fence-poll-lock-scope-f681ba48"
GFXSTREAM_IOSURFACE_CANDIDATE_RECEIPT="$PATCH_ROOT/new0017-iosurface-fence-poll-lock-scope-build-receipt.json"
GFXSTREAM_IOSURFACE_PRODUCER_PATCH="$PATCH_ROOT/new0018-iosurface-producer-lifetime.patch"
GFXSTREAM_IOSURFACE_PRODUCER_PROVENANCE="$PATCH_ROOT/new0018-iosurface-producer-lifetime.provenance.json"
GFXSTREAM_IOSURFACE_PRODUCER_PATCH_SHA256="befffe42d9a71169ac7ea8171a497f93e668891955eb50b3b48c5ae27d2a7a82"
GFXSTREAM_IOSURFACE_PRODUCER_CANDIDATE_ROOT="$ENGINE_ROOT/candidates/new0018-iosurface-producer-lifetime-befffe42"
GFXSTREAM_IOSURFACE_PRODUCER_CANDIDATE_RECEIPT="$PATCH_ROOT/new0018-iosurface-producer-lifetime-build-receipt.json"
GFXSTREAM_IOSURFACE_QUARANTINE_PATCH="$PATCH_ROOT/new0018r1-iosurface-quarantine-attach-gate.patch"
GFXSTREAM_IOSURFACE_QUARANTINE_PROVENANCE="$PATCH_ROOT/new0018r1-iosurface-quarantine-attach-gate.provenance.json"
GFXSTREAM_IOSURFACE_QUARANTINE_PATCH_SHA256="1de6e805c6c54a7cabfead6952e24f166fb37cba68954e7afd011ed807ddbedf"
GFXSTREAM_IOSURFACE_QUARANTINE_CANDIDATE_ROOT="$ENGINE_ROOT/candidates/new0018r1-iosurface-quarantine-attach-gate-1de6e805-v2"
GFXSTREAM_IOSURFACE_QUARANTINE_CANDIDATE_RECEIPT="$PATCH_ROOT/new0018r1-iosurface-quarantine-attach-gate-build-receipt-v2.json"

MIN_FREE_GIB=60
JOBS=2
ACTION="all"
LOG_FILE=""
STATUS="starting"
SPACE_GUARD_PID=""
SYNC_SKIP=(
  external/adt-infra
  external/deqp
  external/mobly-bundled-snippets
  prebuilts/android-emulator-build/system-images
)

die() {
  print -u2 -- "build-android-engine: $*"
  exit 1
}

usage() {
  cat <<'EOF'
Usage: Scripts/build-android-engine.sh [options]

Actions:
  --preflight-only  Fetch and parse the official Darwin manifest, then stop.
  --sync-only       Preflight, initialize repo, and sync the Darwin checkout.
  --build-only      Build an already synced checkout; never runs repo sync.
  --self-test       Exercise header-consumer discovery and invalidation in a temporary fixture.
  --iosurface-candidate
                    Build an external incremental gfxstream candidate for the
                    reviewed new0017 fence-poll patch; never installs or launches it.
  --iosurface-producer-lifetime-candidate
                    Build the reviewed new0017 -> new0018 IOSurface candidate
                    stack; never installs or launches it.
  --iosurface-quarantine-candidate
                    Build the reviewed new0017 -> new0018 -> new0018r1
                    quarantine attach-gate candidate stack; never installs
                    or launches it.
  --all             Preflight, sync, and build (the default).

Options:
  --jobs N          Build/sync parallelism, from 1 to 4 (default: 2).
  --help            Show this help.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --preflight-only) ACTION="preflight"; shift ;;
    --sync-only) ACTION="sync"; shift ;;
    --build-only) ACTION="build"; shift ;;
    --self-test) ACTION="self-test"; shift ;;
    --iosurface-candidate) ACTION="iosurface-candidate"; shift ;;
    --iosurface-producer-lifetime-candidate) ACTION="iosurface-producer-lifetime-candidate"; shift ;;
    --iosurface-quarantine-candidate) ACTION="iosurface-quarantine-candidate"; shift ;;
    --all) ACTION="all"; shift ;;
    --jobs)
      (( $# >= 2 )) || die "--jobs requires an integer from 1 to 4"
      JOBS="$2"
      shift 2
      ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown option: $1 (use --help)" ;;
  esac
done

[[ "$JOBS" == <-> ]] || die "--jobs must be an integer"
(( JOBS >= 1 && JOBS <= 4 )) || die "--jobs is capped at 4"

mkdir -p "$ENGINE_ROOT" "$SOURCE_CACHE" "$LOG_ROOT" "$PROVENANCE_DIR" "$ARTIFACT_DIR"
LOG_FILE="$LOG_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-$ACTION.log"
exec > >(/usr/bin/tee -a "$LOG_FILE") 2>&1

write_status() {
  local state="$1"
  local detail="$2"
  STATUS="$state"
  /usr/bin/python3 - "$STATUS_PATH" "$state" "$detail" "$ACTION" "$LOG_FILE" "$ENGINE_ROOT" "$SOURCE_ROOT" "$MANIFEST_BRANCH" "$JOBS" <<'PY'
import json
import os
import platform
import subprocess
import sys
from datetime import datetime, timezone

path, status, detail, action, log_file, engine_root, source_root, branch, jobs = sys.argv[1:]

def output(argv):
    try:
        return subprocess.check_output(argv, text=True, stderr=subprocess.STDOUT).strip()
    except Exception as exc:
        return f"unavailable: {exc}"

record = {
    "schema": "meomeoplayer.android-engine-status.v1",
    "product": "MeoMeoPlayer",
    "component": "aosp-android-emulator-host-engine",
    "status": status,
    "detail": detail,
    "action": action,
    "manifest_branch": branch,
    "jobs": int(jobs),
    "engine_root": engine_root,
    "source_root": source_root,
    "log_file": log_file,
    "recorded_at_utc": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "host": {
        "system": platform.system(),
        "machine": platform.machine(),
        "release": platform.release(),
        "uname": output(["/usr/bin/uname", "-a"]),
        "rosetta_translation": output(["/usr/sbin/sysctl", "-in", "sysctl.proc_translated"]),
    },
}
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(record, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

write_status "starting" "starting $ACTION"
finish() {
  local command_status=$?
  trap - EXIT ZERR INT TERM
  stop_space_guard
  if [[ "$STATUS" == "starting" || "$STATUS" == "running" ]]; then
    write_status "failed" "command exited before completion (exit $command_status)"
  fi
  return "$command_status"
}
# zsh does not invoke EXIT on every errexit originating inside a function.
# ZERR covers that path so nested build failures cannot leave status=running.
trap 'finish' ZERR EXIT

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

require_command /usr/bin/curl
require_command /usr/bin/git
require_command /usr/bin/python3
require_command /usr/bin/shasum
require_command /usr/bin/awk
require_command /bin/df
require_command /usr/bin/uname
require_command xcrun

sha256_file() {
  local path="$1"
  [[ -f "$path" && ! -L "$path" ]] || die "expected a regular file for SHA-256: $path"
  /usr/bin/shasum -a 256 "$path" | /usr/bin/awk '{print $1}'
}

load_callback_holds_baselines() {
  [[ -f "$CALLBACK_HOLDS_PROVENANCE" && ! -L "$CALLBACK_HOLDS_PROVENANCE" ]] || die "pinned callback follow-up provenance is missing: $CALLBACK_HOLDS_PROVENANCE"
  local baseline_lines
  baseline_lines="$(/usr/bin/python3 - "$CALLBACK_HOLDS_PROVENANCE" "$CALLBACK_HOLDS_PATCH" "$CALLBACK_HOLDS_BASELINE_COMMIT" <<'PY'
import json
import re
import sys
from pathlib import Path

provenance_path, patch_path, expected_commit = map(Path, sys.argv[1:])
data = json.loads(provenance_path.read_text(encoding="utf-8"))
source = data.get("source")
if not isinstance(source, dict):
    raise SystemExit("callback follow-up provenance has no source record")
if source.get("baseline_commit") != str(expected_commit):
    raise SystemExit(
        "callback follow-up provenance baseline commit does not match the pinned build contract: "
        f"expected {expected_commit}, got {source.get('baseline_commit')}"
    )
affected = source.get("affected_files")
if not isinstance(affected, list) or not affected:
    raise SystemExit("callback follow-up provenance has no affected file list")
entries = {}
for item in affected:
    if not isinstance(item, dict):
        raise SystemExit("callback follow-up provenance contains a malformed affected file")
    path = item.get("path")
    blob = item.get("baseline_blob")
    if not isinstance(path, str) or not path or not isinstance(blob, str) or not re.fullmatch(r"[0-9a-f]{40}", blob):
        raise SystemExit("callback follow-up provenance contains an invalid baseline path/blob")
    if path in entries:
        raise SystemExit(f"callback follow-up provenance repeats affected file: {path}")
    entries[path] = blob

patch_text = patch_path.read_text(encoding="utf-8")
patch_paths = set()
for line in patch_text.splitlines():
    if line.startswith("diff --git a/"):
        fields = line.split()
        if len(fields) != 4 or not fields[2].startswith("a/") or not fields[3].startswith("b/"):
            raise SystemExit("callback follow-up patch has a malformed diff header")
        old_path = fields[2][2:]
        new_path = fields[3][2:]
        if old_path != new_path:
            raise SystemExit("callback follow-up patch changes a path; the pinned source contract requires in-place files")
        patch_paths.add(old_path)
if patch_paths != set(entries):
    missing = sorted(patch_paths - set(entries))
    extra = sorted(set(entries) - patch_paths)
    raise SystemExit(f"callback follow-up provenance/file list mismatch (missing={missing}, extra={extra})")

for path in sorted(entries):
    print(f"{path}|{entries[path]}")
PY
)" || die "could not load pinned callback follow-up baselines"
  CALLBACK_HOLDS_BASELINES=()
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && CALLBACK_HOLDS_BASELINES+=("$line")
  done <<< "$baseline_lines"
  (( ${#CALLBACK_HOLDS_BASELINES[@]} > 0 )) || die "callback follow-up provenance produced no baseline files"
}

free_gib() {
  local path="$1"
  local blocks
  blocks="$(/bin/df -kP "$path" | /usr/bin/awk 'NR == 2 {print $4}')"
  [[ "$blocks" == <-> ]] || die "could not read free space for $path"
  /usr/bin/awk -v blocks="$blocks" 'BEGIN {printf "%.2f", blocks / 1024 / 1024}'
}

apply_pinned_source_patch() {
  local project="$1"
  local strip_level="$2"
  local patch="$3"
  local expected_patch_sha="$4"
  local expected_commit="$5"
  shift 5
  local project_root="$SOURCE_ROOT/$project"
  local actual_patch_sha
  local actual_commit
  local baseline_spec
  local file
  local expected_blob
  local actual_head_blob
  local actual_blob
  local all_baselines=1
  local -a apply_args

  actual_patch_sha="$(sha256_file "$patch")"
  [[ "$actual_patch_sha" == "$expected_patch_sha" ]] || die "pinned source patch hash is unknown: $patch (expected $expected_patch_sha, got $actual_patch_sha)"
  [[ -d "$project_root/.git" || -f "$project_root/.git" ]] || die "pinned source patch project is not a Git worktree: $project_root"
  actual_commit="$(/usr/bin/git -C "$project_root" rev-parse HEAD)"
  [[ "$actual_commit" == "$expected_commit" ]] || die "pinned source patch baseline commit is unknown for $project: expected $expected_commit, got $actual_commit"
  apply_args=(/usr/bin/git -C "$project_root" apply)
  if (( strip_level > 0 )); then
    apply_args+=( -p "$strip_level" )
  fi
  for baseline_spec in "$@"; do
    file="${baseline_spec%%|*}"
    expected_blob="${baseline_spec##*|}"
    actual_head_blob="$(/usr/bin/git -C "$project_root" rev-parse "HEAD:$file")" || die "pinned patch baseline file is missing: $project/$file"
    [[ "$actual_head_blob" == "$expected_blob" ]] || die "pinned patch baseline blob is unknown for $project/$file: expected $expected_blob, got $actual_head_blob"
    [[ -f "$project_root/$file" && ! -L "$project_root/$file" ]] || die "pinned patch target is missing or symlinked: $project/$file"
    actual_blob="$(/usr/bin/git -C "$project_root" hash-object -- "$file")"
    if [[ "$actual_blob" != "$expected_blob" ]]; then
      all_baselines=0
    fi
  done

  if (( all_baselines )); then
    "${apply_args[@]}" --check "$patch" || die "pinned patch does not apply cleanly to the pinned $project baseline: ${patch:t}"
    "${apply_args[@]}" "$patch"
    print -- "Applied pinned source patch: ${patch:t} ($project, strip -p$strip_level)"
  elif "${apply_args[@]}" --reverse --check "$patch" >/dev/null 2>&1; then
    print -- "Pinned source patch already applied: ${patch:t} ($project, strip -p$strip_level)"
  else
    die "pinned patch target has an unknown working-tree state: $project (${patch:t})"
  fi
}

apply_pinned_callback_patch() {
  apply_pinned_source_patch \
    "$1" \
    0 \
    "$3" \
    "$4" \
    "$5" \
    "$2|$6"
}

pinned_followup_patch_is_applied() {
  local project="$1"
  local strip_level="$2"
  local patch="$3"
  local expected_patch_sha="$4"
  local expected_commit="$5"
  shift 5
  local project_root="$SOURCE_ROOT/$project"
  local actual_patch_sha
  local actual_commit
  local baseline_spec
  local file
  local expected_blob
  local actual_head_blob
  local -a apply_args

  actual_patch_sha="$(sha256_file "$patch")"
  [[ "$actual_patch_sha" == "$expected_patch_sha" ]] || die "pinned follow-up source patch hash is unknown: $patch (expected $expected_patch_sha, got $actual_patch_sha)"
  [[ -d "$project_root/.git" || -f "$project_root/.git" ]] || die "pinned follow-up source patch project is not a Git worktree: $project_root"
  actual_commit="$(/usr/bin/git -C "$project_root" rev-parse HEAD)"
  [[ "$actual_commit" == "$expected_commit" ]] || die "pinned follow-up source patch baseline commit is unknown for $project: expected $expected_commit, got $actual_commit"
  apply_args=(/usr/bin/git -C "$project_root" apply)
  if (( strip_level > 0 )); then
    apply_args+=( -p "$strip_level" )
  fi
  for baseline_spec in "$@"; do
    file="${baseline_spec%%|*}"
    expected_blob="${baseline_spec##*|}"
    actual_head_blob="$(/usr/bin/git -C "$project_root" rev-parse "HEAD:$file")" || die "pinned follow-up baseline file is missing: $project/$file"
    [[ "$actual_head_blob" == "$expected_blob" ]] || die "pinned follow-up baseline blob is unknown for $project/$file: expected $expected_blob, got $actual_head_blob"
    [[ -f "$project_root/$file" && ! -L "$project_root/$file" ]] || die "pinned follow-up target is missing or symlinked: $project/$file"
  done
  "${apply_args[@]}" --reverse --check "$patch" >/dev/null 2>&1
}

apply_pinned_followup_source_patch() {
  local project="$1"
  local strip_level="$2"
  local patch="$3"
  local expected_patch_sha="$4"
  local expected_commit="$5"
  local predecessor_patch="$6"
  local predecessor_patch_sha="$7"
  shift 7
  local project_root="$SOURCE_ROOT/$project"
  local actual_patch_sha
  local actual_commit
  local baseline_spec
  local file
  local expected_blob
  local actual_head_blob
  local -a apply_args

  actual_patch_sha="$(sha256_file "$patch")"
  [[ "$actual_patch_sha" == "$expected_patch_sha" ]] || die "pinned follow-up source patch hash is unknown: $patch (expected $expected_patch_sha, got $actual_patch_sha)"
  [[ -d "$project_root/.git" || -f "$project_root/.git" ]] || die "pinned follow-up source patch project is not a Git worktree: $project_root"
  actual_commit="$(/usr/bin/git -C "$project_root" rev-parse HEAD)"
  [[ "$actual_commit" == "$expected_commit" ]] || die "pinned follow-up source patch baseline commit is unknown for $project: expected $expected_commit, got $actual_commit"
  apply_args=(/usr/bin/git -C "$project_root" apply)
  if (( strip_level > 0 )); then
    apply_args+=( -p "$strip_level" )
  fi

  # The follow-up is generated against the worktree after its predecessor.
  # Check immutable HEAD blobs for every touched file, then let git apply
  # validate the predecessor's post-image as the follow-up's pre-image. This
  # avoids accepting an unrelated working-tree edit that merely happens to
  # share the same commit.
  for baseline_spec in "$@"; do
    file="${baseline_spec%%|*}"
    expected_blob="${baseline_spec##*|}"
    actual_head_blob="$(/usr/bin/git -C "$project_root" rev-parse "HEAD:$file")" || die "pinned follow-up baseline file is missing: $project/$file"
    [[ "$actual_head_blob" == "$expected_blob" ]] || die "pinned follow-up baseline blob is unknown for $project/$file: expected $expected_blob, got $actual_head_blob"
    [[ -f "$project_root/$file" && ! -L "$project_root/$file" ]] || die "pinned follow-up target is missing or symlinked: $project/$file"
  done

  if "${apply_args[@]}" --reverse --check "$patch" >/dev/null 2>&1; then
    print -- "Pinned follow-up source patch already applied: ${patch:t} ($project, strip -p$strip_level)"
    return 0
  fi
  local predecessor_sha
  predecessor_sha="$(sha256_file "$predecessor_patch")"
  [[ "$predecessor_sha" == "$predecessor_patch_sha" ]] || die "pinned predecessor patch hash is unknown: $predecessor_patch (expected $predecessor_patch_sha, got $predecessor_sha)"
  "${apply_args[@]}" --reverse --check "$predecessor_patch" || die "pinned follow-up requires its predecessor to be applied cleanly: ${predecessor_patch:t}"
  "${apply_args[@]}" --check "$patch" || die "pinned follow-up patch does not apply cleanly after its predecessor: ${patch:t}"
  "${apply_args[@]}" "$patch"
  print -- "Applied pinned follow-up source patch: ${patch:t} ($project, after ${predecessor_patch:t})"
}

apply_pinned_callback_patch_stack() {
  local actual_predecessor_sha
  actual_predecessor_sha="$(sha256_file "$CALLBACK_QEMU_PATCH")"
  [[ "$actual_predecessor_sha" == "$CALLBACK_QEMU_PATCH_SHA256" ]] || die "pinned predecessor patch hash is unknown: $CALLBACK_QEMU_PATCH (expected $CALLBACK_QEMU_PATCH_SHA256, got $actual_predecessor_sha)"
  if pinned_followup_patch_is_applied \
      "external/qemu" \
      0 \
      "$CALLBACK_HOLDS_PATCH" \
      "$CALLBACK_HOLDS_PATCH_SHA256" \
      "$CALLBACK_HOLDS_BASELINE_COMMIT" \
      "${CALLBACK_HOLDS_BASELINES[@]}"; then
    print -- "Pinned callback follow-up is already applied; predecessor 0005 is covered by its verified post-image"
  else
    apply_pinned_callback_patch \
      "external/qemu" \
      "$CALLBACK_QEMU_BASELINE_FILE" \
      "$CALLBACK_QEMU_PATCH" \
      "$CALLBACK_QEMU_PATCH_SHA256" \
      "$CALLBACK_QEMU_BASELINE_COMMIT" \
      "$CALLBACK_QEMU_BASELINE_BLOB"
  fi
  apply_pinned_followup_source_patch \
    "external/qemu" \
    0 \
    "$CALLBACK_HOLDS_PATCH" \
    "$CALLBACK_HOLDS_PATCH_SHA256" \
    "$CALLBACK_HOLDS_BASELINE_COMMIT" \
    "$CALLBACK_QEMU_PATCH" \
    "$CALLBACK_QEMU_PATCH_SHA256" \
    "${CALLBACK_HOLDS_BASELINES[@]}"
}

invalidate_header_consumers() {
  local marker_path="$1"
  local patch_set_sha256="$2"
  local header_token="$3"
  local header_path="$4"
  local marker_schema="$5"
  local header_label="$6"
  mkdir -p "$BUILD_ROOT"
  /usr/bin/python3 - "$BUILD_ROOT/objs" "$marker_path" "$patch_set_sha256" "$SOURCE_ROOT" "${MEOMEOPLAYER_NINJA:-$SOURCE_ROOT/prebuilts/cmake/darwin-x86/bin/ninja}" "$header_token" "$header_path" "$marker_schema" "$header_label" <<'PY'
import json
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

build_root, marker_path, patch_set_sha256, source_root = map(Path, sys.argv[1:5])
ninja_path = Path(sys.argv[5])
header_token, header_path, marker_schema, header_label = sys.argv[6:10]
ninja_deps_path = build_root / ".ninja_deps"

def path_fingerprint(path):
    if not path.is_file() or path.is_symlink():
        return {"exists": False}
    stat = path.stat()
    return {
        "exists": True,
        "path": str(path),
        "size": stat.st_size,
        "mtime_ns": stat.st_mtime_ns,
    }

def archive_fingerprint():
    entries = []
    for root, dirs, files in os.walk(build_root, followlinks=False):
        dirs[:] = sorted(name for name in dirs if not (Path(root) / name).is_symlink())
        for name in sorted(files):
            if not name.endswith(".a"):
                continue
            path = Path(root) / name
            if path.is_symlink() or not path.is_file():
                continue
            stat = path.stat()
            entries.append({
                "path": str(path.relative_to(build_root)),
                "size": stat.st_size,
                "mtime_ns": stat.st_mtime_ns,
            })
    encoded = json.dumps(entries, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return {
        "count": len(entries),
        "sha256": hashlib.sha256(encoded).hexdigest(),
    }

current_ninja_deps = path_fingerprint(ninja_deps_path)
current_archives = archive_fingerprint()
try:
    build_root_resolved = build_root.resolve(strict=True)
except OSError as exc:
    raise SystemExit(f"cannot resolve Ninja build root: {build_root}: {exc}")
previous = None
if marker_path.is_file() and not marker_path.is_symlink():
    try:
        previous = json.loads(marker_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        previous = None
    if (
        isinstance(previous, dict)
        and previous.get("patch_set_sha256") == str(patch_set_sha256)
        and previous.get("source_root") == str(source_root)
        and previous.get("ninja_deps") == current_ninja_deps
        and previous.get("archives") == current_archives
        and isinstance(previous.get("coverage"), dict)
        and previous["coverage"].get("complete") is True
    ):
        print(f"Callback consumer invalidation already recorded for unchanged Ninja deps and archives: {marker_path}")
        raise SystemExit(0)

def depfile_target_map():
    mapping = {}
    depfiles_scanned = 0
    for suffix in ("*.d", "*.daux"):
        for depfile in sorted(build_root.rglob(suffix)):
            depfiles_scanned += 1
            try:
                first = depfile.read_text(encoding="utf-8", errors="replace").splitlines()[0]
            except (OSError, IndexError):
                continue
            if ":" not in first:
                continue
            target = first.split(":", 1)[0].strip()
            if target:
                mapping.setdefault(target, depfile)
    return mapping, depfiles_scanned

target_map, depfiles_scanned = depfile_target_map()
ninja_targets = []
query_mode = "depfiles-only"
if current_ninja_deps["exists"]:
    if not ninja_path.is_file() or ninja_path.is_symlink() or not os.access(ninja_path, os.X_OK):
        raise SystemExit(f"Ninja dependency database exists but the pinned Ninja executable is unavailable: {ninja_path}")
    query_mode = "ninja-deps"
    temporary_path = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=build_root,
                                         prefix=".meomeoplayer-ninja-deps.", delete=False) as output:
            temporary_path = Path(output.name)
            result = subprocess.run(
                [str(ninja_path), "-C", str(build_root), "-t", "deps"],
                stdout=output,
                stderr=subprocess.PIPE,
                text=True,
                timeout=60,
                check=False,
            )
        if result.returncode != 0:
            stderr = (result.stderr or "").strip().replace("\n", " ")
            raise SystemExit(f"ninja -t deps failed (exit {result.returncode}): {stderr[:500]}")
        current_target = None
        with temporary_path.open(encoding="utf-8", errors="replace") as query:
            for line in query:
                if line and not line[0].isspace() and ": #deps " in line:
                    current_target = line.split(": #deps ", 1)[0]
                elif current_target is not None and header_token in line:
                    ninja_targets.append(current_target)
    except subprocess.TimeoutExpired:
        raise SystemExit("ninja -t deps exceeded the 60-second bounded query limit")
    finally:
        if temporary_path is not None:
            try:
                temporary_path.unlink()
            except OSError:
                pass

def canonical_build_path(value):
    path = Path(value)
    if not path.is_absolute():
        path = build_root / path
    # A missing object is valid after an earlier header invalidator has
    # removed it.  Resolve the Ninja graph path lexically and accept it only
    # when it remains inside the canonical build root; never require the file
    # to exist before deciding that the target is safely invalidatable.
    if path.is_symlink():
        return None
    try:
        resolved = path.resolve(strict=False)
        resolved.relative_to(build_root_resolved)
    except (OSError, ValueError):
        return None
    if path.exists() and (path.is_symlink() or not path.is_file()):
        return None
    return resolved


def target_object(target):
    depfile = target_map.get(target)
    candidate = depfile.with_suffix("") if depfile is not None and depfile.name.endswith(".o.d") else Path(target)
    path = canonical_build_path(candidate)
    return (path, depfile) if path is not None else (None, depfile)

consumers = []
unresolved = []
seen_targets = set()
resolved_targets = []
for target in ninja_targets:
    if target in seen_targets:
        continue
    seen_targets.add(target)
    object_path, depfile = target_object(target)
    if object_path is None:
        unresolved.append(target)
        continue
    resolved_targets.append((target, object_path, depfile))

if unresolved:
    sample = ", ".join(unresolved[:5])
    raise SystemExit(f"Ninja reported {len(unresolved)} {header_token} consumers whose object path could not be resolved: {sample}")

for target, object_path, depfile in resolved_targets:
    object_existed = object_path.is_file() and not object_path.is_symlink()
    if object_existed:
        object_path.unlink()
    depfile_existed = bool(depfile and depfile.is_file() and not depfile.is_symlink())
    if depfile_existed:
        depfile.unlink()
    consumers.append({
        "target": target,
        "depfile": str(depfile) if depfile else None,
        "object": str(object_path),
        "object_existed": object_existed,
        "depfile_existed": depfile_existed,
    })

if not current_ninja_deps["exists"]:
    # A fresh build may have no Ninja dependency database yet. Keep the
    # historical depfile scan as a safe fallback for partially configured
    # trees, while a populated database must always use the complete query.
    for target, depfile in sorted(target_map.items()):
        try:
            text = depfile.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if header_token not in text:
            continue
        if target in seen_targets:
            continue
        object_candidate = depfile.with_suffix("") if depfile.name.endswith(".o.d") else Path(target)
        object_path = canonical_build_path(object_candidate)
        if object_path is None:
            unresolved.append(target)
            continue
        object_existed = object_path.is_file() and not object_path.is_symlink()
        if object_existed:
            object_path.unlink()
        depfile.unlink()
        consumers.append({
            "target": target,
            "depfile": str(depfile),
            "object": str(object_path),
            "object_existed": object_existed,
            "depfile_existed": True,
        })

if unresolved:
    sample = ", ".join(unresolved[:5])
    raise SystemExit(f"Ninja reported {len(unresolved)} {header_token} consumers whose object path could not be resolved: {sample}")

record = {
    "schema": marker_schema,
    "patch_set_sha256": str(patch_set_sha256),
    "source_root": str(source_root),
    "header": header_path,
    "ninja_deps": current_ninja_deps,
    "ninja_path": str(ninja_path),
    "archives": current_archives,
    "query_mode": query_mode,
    "depfiles_scanned": depfiles_scanned,
    "ninja_targets_reported": len(ninja_targets),
    "consumers": consumers,
    "consumer_count": len(consumers),
    "coverage": {
        "complete": not unresolved and (not current_ninja_deps["exists"] or len(ninja_targets) == len(consumers)),
        "unresolved_targets": unresolved,
        "source": "ninja -t deps" if current_ninja_deps["exists"] else "depfiles",
    },
    "recorded_at_utc": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
}
temporary = marker_path.with_name(f".{marker_path.name}.{os.getpid()}.tmp")
temporary.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.replace(temporary, marker_path)
print(f"Invalidated {len(consumers)} {header_label} consumers before Ninja")
PY
}

invalidate_callback_consumers() {
  invalidate_header_consumers \
    "$CALLBACK_INVALIDATION_MARKER" \
    "$CALLBACK_PATCH_SET_SHA256" \
    "callback_common.h" \
    "external/grpc/include/grpcpp/support/callback_common.h" \
    "meomeoplayer.android-engine.callback-consumer-invalidation.v1" \
    "callback_common.h"
}

invalidate_callback_holds_consumers() {
  invalidate_header_consumers \
    "$CALLBACK_HOLDS_INVALIDATION_MARKER" \
    "$CALLBACK_HOLDS_PATCH_SHA256" \
    "SimpleAsyncGrpc.h" \
    "external/qemu/android/android-grpc/utils/include/android/grpc/utils/SimpleAsyncGrpc.h" \
    "meomeoplayer.android-engine.callback-holds-consumer-invalidation.v1" \
    "SimpleAsyncGrpc.h"
}

refresh_header_consumer_marker() {
  local marker_path="$1"
  [[ -f "$marker_path" && ! -L "$marker_path" ]] || return 0
  /usr/bin/python3 - "$BUILD_ROOT/objs" "$marker_path" <<'PY'
import hashlib
import json
import os
from datetime import datetime, timezone
from pathlib import Path
import sys

build_root, marker_path = map(Path, sys.argv[1:])
try:
    record = json.loads(marker_path.read_text(encoding="utf-8"))
except (OSError, ValueError):
    raise SystemExit(f"cannot refresh malformed callback invalidation marker: {marker_path}")
if (
    not isinstance(record, dict)
    or not isinstance(record.get("coverage"), dict)
    or record["coverage"].get("complete") is not True
):
    raise SystemExit(f"cannot refresh incomplete callback invalidation marker: {marker_path}")

def path_fingerprint(path):
    if not path.is_file() or path.is_symlink():
        return {"exists": False}
    stat = path.stat()
    return {
        "exists": True,
        "path": str(path),
        "size": stat.st_size,
        "mtime_ns": stat.st_mtime_ns,
    }

def archive_fingerprint():
    entries = []
    for root, dirs, files in os.walk(build_root, followlinks=False):
        dirs[:] = sorted(name for name in dirs if not (Path(root) / name).is_symlink())
        for name in sorted(files):
            if not name.endswith(".a"):
                continue
            path = Path(root) / name
            if path.is_symlink() or not path.is_file():
                continue
            stat = path.stat()
            entries.append({
                "path": str(path.relative_to(build_root)),
                "size": stat.st_size,
                "mtime_ns": stat.st_mtime_ns,
            })
    encoded = json.dumps(entries, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return {"count": len(entries), "sha256": hashlib.sha256(encoded).hexdigest()}

record["ninja_deps"] = path_fingerprint(build_root / ".ninja_deps")
record["archives"] = archive_fingerprint()
record["refreshed_after_successful_build"] = True
record["refreshed_at_utc"] = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
temporary = marker_path.with_name(f".{marker_path.name}.{os.getpid()}.tmp")
temporary.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.replace(temporary, marker_path)
print(f"Refreshed header consumer invalidation fingerprints after successful build: {marker_path}")
PY
}

refresh_callback_consumer_marker() {
  refresh_header_consumer_marker "$CALLBACK_INVALIDATION_MARKER"
}

refresh_callback_holds_consumer_marker() {
  refresh_header_consumer_marker "$CALLBACK_HOLDS_INVALIDATION_MARKER"
}

run_header_invalidation_self_test() {
  local test_root
  local saved_build_root="$BUILD_ROOT"
  local saved_source_root="$SOURCE_ROOT"
  local saved_callback_marker="$CALLBACK_INVALIDATION_MARKER"
  local saved_holds_marker="$CALLBACK_HOLDS_INVALIDATION_MARKER"
  test_root="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/meomeoplayer-header-invalidation.XXXXXX")"
  BUILD_ROOT="$test_root/build"
  SOURCE_ROOT="$test_root/source"
  CALLBACK_INVALIDATION_MARKER="$BUILD_ROOT/callback-common.json"
  CALLBACK_HOLDS_INVALIDATION_MARKER="$BUILD_ROOT/simple-async-grpc.json"
  mkdir -p "$BUILD_ROOT/objs/obj"
  /usr/bin/python3 - "$BUILD_ROOT/objs" <<'PY'
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
object_path = root / "obj" / "simple.o"
depfile = root / "obj" / "simple.o.d"
overlap_object_path = root / "obj" / "overlap.o"
overlap_depfile = root / "obj" / "overlap.o.d"
callback_object_path = root / "obj" / "callback.o"
callback_depfile = root / "obj" / "callback.o.d"
object_path.write_bytes(b"stale object")
depfile.write_text(
    "obj/simple.o: /checkout/external/qemu/android/android-grpc/utils/include/android/grpc/utils/SimpleAsyncGrpc.h\n",
    encoding="utf-8",
)
overlap_object_path.write_bytes(b"stale overlap object")
overlap_depfile.write_text(
    "obj/overlap.o: /checkout/external/qemu/android/android-grpc/utils/include/android/grpc/utils/SimpleAsyncGrpc.h \\\n /checkout/external/grpc/include/grpcpp/support/callback_common.h\n",
    encoding="utf-8",
)
callback_object_path.write_bytes(b"stale callback object")
callback_depfile.write_text(
    "obj/callback.o: /checkout/external/grpc/include/grpcpp/support/callback_common.h\n",
    encoding="utf-8",
)
(root / ".ninja_deps").write_bytes(b"fixture ninja deps")
ninja = root / "fixture-ninja"
ninja.write_text(
    "#!/bin/sh\n"
    "if [ \"$3\" = \"-t\" ] && [ \"$4\" = \"deps\" ]; then\n"
    "  printf '%s\\n' 'obj/simple.o: #deps 1' '    /checkout/external/qemu/android/android-grpc/utils/include/android/grpc/utils/SimpleAsyncGrpc.h' 'obj/overlap.o: #deps 2' '    /checkout/external/qemu/android/android-grpc/utils/include/android/grpc/utils/SimpleAsyncGrpc.h' '    /checkout/external/grpc/include/grpcpp/support/callback_common.h' 'obj/callback.o: #deps 1' '    /checkout/external/grpc/include/grpcpp/support/callback_common.h'\n"
    "  exit 0\n"
    "fi\n"
    "exit 2\n",
    encoding="utf-8",
)
ninja.chmod(ninja.stat().st_mode | stat.S_IXUSR)
PY
  MEOMEOPLAYER_NINJA="$BUILD_ROOT/objs/fixture-ninja" \
    invalidate_header_consumers \
      "$CALLBACK_HOLDS_INVALIDATION_MARKER" \
      "$CALLBACK_HOLDS_PATCH_SHA256" \
      "SimpleAsyncGrpc.h" \
      "external/qemu/android/android-grpc/utils/include/android/grpc/utils/SimpleAsyncGrpc.h" \
      "meomeoplayer.android-engine.callback-holds-consumer-invalidation.v1" \
      "SimpleAsyncGrpc.h"
  [[ ! -e "$BUILD_ROOT/objs/obj/simple.o" ]] || die "self-test did not invalidate the discovered object"
  [[ ! -e "$BUILD_ROOT/objs/obj/simple.o.d" ]] || die "self-test did not invalidate the discovered depfile"
  [[ ! -e "$BUILD_ROOT/objs/obj/overlap.o" ]] || die "self-test did not invalidate the overlapping object"
  [[ ! -e "$BUILD_ROOT/objs/obj/overlap.o.d" ]] || die "self-test did not invalidate the overlapping depfile"
  [[ -e "$BUILD_ROOT/objs/obj/callback.o" ]] || die "self-test invalidated an unrelated callback_common consumer"
  /usr/bin/python3 - "$CALLBACK_HOLDS_INVALIDATION_MARKER" <<'PY'
import json
import sys
from pathlib import Path

record = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert record["coverage"]["complete"] is True
assert record["query_mode"] == "ninja-deps"
assert record["consumer_count"] == 2
assert {item["target"] for item in record["consumers"]} == {"obj/simple.o", "obj/overlap.o"}
PY
  MEOMEOPLAYER_NINJA="$BUILD_ROOT/objs/fixture-ninja" \
    invalidate_header_consumers \
      "$CALLBACK_INVALIDATION_MARKER" \
      "$CALLBACK_PATCH_SET_SHA256" \
      "callback_common.h" \
      "external/grpc/include/grpcpp/support/callback_common.h" \
      "meomeoplayer.android-engine.callback-consumer-invalidation.v1" \
      "callback_common.h"
  [[ ! -e "$BUILD_ROOT/objs/obj/callback.o" ]] || die "self-test did not invalidate callback_common consumer"
  [[ ! -e "$BUILD_ROOT/objs/obj/callback.o.d" ]] || die "self-test did not remove callback_common depfile"
  /usr/bin/python3 - "$CALLBACK_INVALIDATION_MARKER" <<'PY'
import json
import sys
from pathlib import Path

record = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert record["coverage"]["complete"] is True
assert record["query_mode"] == "ninja-deps"
assert record["consumer_count"] == 2
assert {item["target"] for item in record["consumers"]} == {"obj/callback.o", "obj/overlap.o"}
overlap = next(item for item in record["consumers"] if item["target"] == "obj/overlap.o")
assert overlap["object_existed"] is False
assert overlap["depfile"] is None
PY
  MEOMEOPLAYER_NINJA="$BUILD_ROOT/objs/fixture-ninja" \
    invalidate_header_consumers \
      "$CALLBACK_INVALIDATION_MARKER" \
      "$CALLBACK_PATCH_SET_SHA256" \
      "callback_common.h" \
      "external/grpc/include/grpcpp/support/callback_common.h" \
      "meomeoplayer.android-engine.callback-consumer-invalidation.v1" \
      "callback_common.h"
  BUILD_ROOT="$saved_build_root"
  SOURCE_ROOT="$saved_source_root"
  CALLBACK_INVALIDATION_MARKER="$saved_callback_marker"
  CALLBACK_HOLDS_INVALIDATION_MARKER="$saved_holds_marker"
  rm -rf "$test_root"
  print -- "Header-consumer invalidation self-test passed (Ninja discovery, object/depfile removal, idempotence)"
}

run_callback_patch_stack_self_test() {
  local qemu_source="$SOURCE_ROOT/external/qemu"
  [[ -d "$qemu_source/.git" || -f "$qemu_source/.git" ]] || {
    print -- "Callback patch-stack self-test skipped: no synced external/qemu checkout"
    return 0
  }
  local test_root="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/meomeoplayer-callback-stack.XXXXXX")"
  (
    set -e
    mkdir -p "$test_root/source/external"
    trap '/usr/bin/git -C "$qemu_source" worktree remove --force "$test_root/source/external/qemu" >/dev/null 2>&1 || true; rm -rf "$test_root"' EXIT
    /usr/bin/git -C "$qemu_source" worktree add --detach "$test_root/source/external/qemu" "$CALLBACK_HOLDS_BASELINE_COMMIT" >/dev/null
    SOURCE_ROOT="$test_root/source"
    apply_pinned_callback_patch_stack
    apply_pinned_callback_patch_stack
    /usr/bin/git -C "$SOURCE_ROOT/external/qemu" diff --check
  )
  print -- "Callback patch-stack self-test passed (0005 -> 0006 and already-applied 0006 idempotence)"
}

assert_free_space() {
  local label="$1"
  local available
  available="$(free_gib "$ENGINE_ROOT")"
  print -- "$label: $available GiB available; floor $MIN_FREE_GIB GiB"
  /usr/bin/awk -v available="$available" -v floor="$MIN_FREE_GIB" 'BEGIN {exit !(available >= floor)}' || die "free-space floor would be violated ($available GiB < $MIN_FREE_GIB GiB)"
}

kill_owned_tree() {
  local parent="$1"
  local child
  for child in $(/usr/bin/pgrep -P "$parent" 2>/dev/null); do
    kill_owned_tree "$child"
  done
  kill -TERM "$parent" 2>/dev/null || true
}

kill_owned_descendants() {
  local parent="$1"
  local child=""
  local child_command=""
  for child in $(/usr/bin/pgrep -P "$parent" 2>/dev/null); do
    child_command="$(/bin/ps -p "$child" -o comm= 2>/dev/null || true)"
    # Keep the logger alive until the shell closes its stdout pipe, so error
    # reporting and final status cannot die with SIGPIPE during cancellation.
    [[ "${child_command:t}" == "tee" ]] || kill_owned_tree "$child"
  done
}

handle_signal() {
  write_status "failed" "termination requested; stopping owned repo/build descendants"
  print -u2 -- "Received termination signal; stopping owned repo/build descendants"
  kill_owned_descendants "$$"
  exit 130
}

trap 'handle_signal' INT TERM

verify_rosetta() {
  local translated="0 or unavailable"
  translated="$(/usr/sbin/sysctl -in sysctl.proc_translated 2>/dev/null || true)"
  [[ -n "$translated" ]] || translated="0 or unavailable"
  print -- "Host architecture: $(/usr/bin/uname -m)"
  print -- "Rosetta translation flag: $translated"
  if [[ "$(/usr/bin/uname -m)" == "arm64" ]]; then
    /usr/bin/arch -x86_64 /usr/bin/true >/dev/null 2>&1 || die "Rosetta x86_64 translation is unavailable"
    print -- "Rosetta check: arch -x86_64 /usr/bin/true succeeded"
  fi
}

download_once() {
  local url="$1"
  local destination="$2"
  local temporary="$destination.part.$$"
  if [[ -s "$destination" ]]; then
    return
  fi
  print -- "Downloading official source: $url"
  /usr/bin/curl --fail --location --silent --show-error --retry 3 --retry-all-errors --retry-delay 2 --connect-timeout 10 --max-time 60 --output "$temporary" "$url"
  [[ -s "$temporary" ]] || die "downloaded file is empty: $url"
  mv "$temporary" "$destination"
}

fetch_and_parse_manifest() {
  local encoded="$PREBUILT_MANIFEST.base64.part.$$"
  if [[ ! -s "$PREBUILT_MANIFEST" ]]; then
    print -- "Fetching official manifest $MANIFEST_BRANCH for preflight"
    if /usr/bin/curl --fail --location --silent --show-error --retry 3 --retry-all-errors --retry-delay 2 --connect-timeout 10 --max-time 60 \
      --output "$encoded" \
      "$MANIFEST_URL/+/refs/heads/$MANIFEST_BRANCH/default.xml?format=TEXT"; then
      [[ -s "$encoded" ]] || die "official manifest response is empty"
      /usr/bin/base64 -D -i "$encoded" > "$PREBUILT_MANIFEST"
    else
      print -- "Gitiles manifest fetch failed; using the official Git manifest repository as fallback"
      local manifest_git="$SOURCE_CACHE/manifest-$MANIFEST_BRANCH.git"
      if [[ ! -d "$manifest_git/.git" ]]; then
        GIT_TERMINAL_PROMPT=0 GIT_HTTP_LOW_SPEED_LIMIT=1 GIT_HTTP_LOW_SPEED_TIME=30 \
          /usr/bin/git clone --filter=blob:none --depth=1 --single-branch --branch "$MANIFEST_BRANCH" "$MANIFEST_URL" "$manifest_git"
      else
        GIT_TERMINAL_PROMPT=0 GIT_HTTP_LOW_SPEED_LIMIT=1 GIT_HTTP_LOW_SPEED_TIME=30 \
          /usr/bin/git -C "$manifest_git" fetch --depth=1 origin "$MANIFEST_BRANCH"
      fi
      /usr/bin/git -C "$manifest_git" show "HEAD:default.xml" > "$PREBUILT_MANIFEST"
    fi
    [[ -s "$PREBUILT_MANIFEST" ]] || die "decoded official manifest is empty"
  fi
  /usr/bin/python3 - "$PREBUILT_MANIFEST" "$PROVENANCE_DIR/manifest-preflight.json" "$MANIFEST_URL" "$MANIFEST_BRANCH" <<'PY'
import json
import os
import platform
import sys
import xml.etree.ElementTree as ET
from datetime import datetime, timezone

xml_path, output_path, manifest_url, branch = sys.argv[1:]
root = ET.parse(xml_path).getroot()
projects = []
for project in root.findall("project"):
    path = project.get("path", project.get("name", ""))
    groups = [item for item in project.get("groups", "").split(",") if item]
    projects.append({
        "path": path,
        "name": project.get("name", ""),
        "revision": project.get("revision"),
        "groups": groups,
        "darwin_selected": "notdefault" not in groups or "platform-darwin" in groups,
    })
darwin_projects = [item for item in projects if item["darwin_selected"]]
record = {
    "schema": "meomeoplayer.android-engine-manifest-preflight.v1",
    "manifest_url": manifest_url,
    "manifest_branch": branch,
    "manifest_file": xml_path,
    "recorded_at_utc": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "host": {"system": platform.system(), "machine": platform.machine()},
    "project_count": len(projects),
    "darwin_selected_project_count": len(darwin_projects),
    "darwin_selected_projects": darwin_projects,
    "darwin_toolchain_projects": [item["path"] for item in darwin_projects if item["path"].startswith("prebuilts/")],
}

os.makedirs(os.path.dirname(output_path), exist_ok=True)
with open(output_path, "w", encoding="utf-8") as fh:
    json.dump(record, fh, indent=2, sort_keys=True)
    fh.write("\n")
print(f"Manifest projects: {len(projects)}")
print(f"Darwin-selected projects: {len(darwin_projects)}")
for item in darwin_projects:
    if item["path"].startswith("prebuilts/") or "qemu" in item["path"] or "bazel" in item["path"]:
        print(f"  {item['path']} [{','.join(item['groups']) or 'default'}]")
PY
}

start_space_guard() {
  local main_pid="$$"
  (
    # zsh keeps $$ equal to the parent shell inside subshells. Inheriting the
    # parent's TERM handler here would kill the parent's other descendants
    # when normal cleanup stops this guard.
    trap - EXIT ZERR INT TERM
    zmodload zsh/system
    local guard_pid="$sysparams[pid]"
    while kill -0 "$main_pid" 2>/dev/null; do
      local available=""
      available="$(free_gib "$ENGINE_ROOT")"
      if ! /usr/bin/awk -v available="$available" -v floor="$MIN_FREE_GIB" 'BEGIN {exit !(available >= floor)}'; then
        print -u2 -- "Space guard: $available GiB available is below the $MIN_FREE_GIB GiB floor"
        # zsh defers traps while waiting for a foreground build command.
        # Stop that owned work first, but exclude this guard and the log tee.
        # Recursing over the whole parent tree would kill this guard before
        # it could reach the actual build or signal the parent.
        kill -TERM "$main_pid" 2>/dev/null || true
        local child=""
        local child_command=""
        for child in $(/usr/bin/pgrep -P "$main_pid" 2>/dev/null); do
          child_command="$(/bin/ps -p "$child" -o comm= 2>/dev/null || true)"
          if [[ "$child" != "$guard_pid" && "${child_command:t}" != "tee" ]]; then
            kill_owned_tree "$child"
          fi
        done
        exit 1
      fi
      sleep 15
    done
  ) &
  SPACE_GUARD_PID="$!"
  print -- "Space guard started (pid $SPACE_GUARD_PID; interval 15s)"
}

stop_space_guard() {
  if [[ -n "$SPACE_GUARD_PID" ]]; then
    kill_owned_tree "$SPACE_GUARD_PID"
    wait "$SPACE_GUARD_PID" 2>/dev/null || true
    SPACE_GUARD_PID=""
  fi
}

write_pinned_manifest() {
  [[ -d "$SOURCE_ROOT/.repo" ]] || return 0
  (
    cd "$SOURCE_ROOT"
    "$REPO_PATH" manifest -r -o "$PINNED_MANIFEST_PATH"
  )
  [[ -s "$PINNED_MANIFEST_PATH" ]] || die "repo produced an empty pinned manifest"
  print -- "Pinned manifest written: $PINNED_MANIFEST_PATH"
}

configure_host_manifest() {
  # repo manifest -r must describe the checkout actually being built. Merely
  # omitting paths from `repo sync` leaves unsynced projects in that manifest.
  /usr/bin/python3 - "$PREBUILT_MANIFEST" "$SOURCE_ROOT/.repo/local_manifests/meomeoplayer-host-only.xml" "$SYNC_SKIP[*]" <<'PY'
import os
import sys
import xml.etree.ElementTree as ET

source, destination, omitted = sys.argv[1:]
skip = set(omitted.split())
manifest = ET.Element("manifest")
for project in ET.parse(source).getroot().findall("project"):
    path = project.get("path", project.get("name", ""))
    if path in skip:
        ET.SubElement(manifest, "remove-project", {"name": project.get("name"), "path": path})
os.makedirs(os.path.dirname(destination), exist_ok=True)
temporary = destination + ".tmp"
ET.ElementTree(manifest).write(temporary, encoding="utf-8", xml_declaration=True)
os.replace(temporary, destination)
PY
}

prepare_repo_launcher() {
  mkdir -p "$REPO_CACHE"
  download_once "$REPO_LAUNCHER_URL" "$REPO_PATH"
  local actual
  actual="$(/usr/bin/shasum -a 256 "$REPO_PATH" | /usr/bin/awk '{print $1}')"
  [[ "$actual" == "$REPO_LAUNCHER_SHA256" ]] || die "official repo launcher SHA-256 mismatch: expected $REPO_LAUNCHER_SHA256, got $actual"
  chmod 700 "$REPO_PATH"
  print -- "Official repo launcher verified: $actual"
}

write_provenance() {
  local manifest_revision="unknown"
  local qemu_revision="unknown"
  local grpc_revision="unknown"
  local launcher_sha
  launcher_sha="$(/usr/bin/shasum -a 256 "$REPO_PATH" | /usr/bin/awk '{print $1}')"
  if [[ -d "$SOURCE_ROOT/.repo/manifests/.git" ]]; then
    manifest_revision="$(/usr/bin/git -C "$SOURCE_ROOT/.repo/manifests" rev-parse HEAD 2>/dev/null || print unknown)"
  fi
  if [[ -d "$SOURCE_ROOT/external/qemu/.git" || -f "$SOURCE_ROOT/external/qemu/.git" ]]; then
    qemu_revision="$(/usr/bin/git -C "$SOURCE_ROOT/external/qemu" rev-parse HEAD 2>/dev/null || print unknown)"
  fi
  if [[ -d "$SOURCE_ROOT/external/grpc/.git" || -f "$SOURCE_ROOT/external/grpc/.git" ]]; then
    grpc_revision="$(/usr/bin/git -C "$SOURCE_ROOT/external/grpc" rev-parse HEAD 2>/dev/null || print unknown)"
  fi
  /usr/bin/python3 - "$PROVENANCE_PATH" "$MANIFEST_URL" "$MANIFEST_BRANCH" "$PREBUILT_MANIFEST" "$PINNED_MANIFEST_PATH" "$launcher_sha" "$REPO_LAUNCHER_URL" "$SOURCE_ROOT" "$manifest_revision" "$qemu_revision" "$grpc_revision" "$MIN_FREE_GIB" "$SYNC_SKIP[*]" "$REPO_ROOT/NativeRuntime/AndroidEngine/patches" <<'PY'
import hashlib
import json
import os
import platform
import pathlib
import subprocess
import sys
from datetime import datetime, timezone

(path, manifest_url, branch, preflight, pinned_manifest, launcher_sha, launcher_url, source_root,
 manifest_revision, qemu_revision, grpc_revision, min_free_gib, sync_skip_text, patches_root) = sys.argv[1:]

def digest(filename):
    if not os.path.isfile(filename):
        return None
    h = hashlib.sha256()
    with open(filename, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def output(argv):
    try:
        return subprocess.check_output(argv, text=True, stderr=subprocess.STDOUT).strip()
    except Exception as exc:
        return f"unavailable: {exc}"

record = {
    "schema": "meomeoplayer.android-engine-source-provenance.v1",
    "product": "MeoMeoPlayer",
    "component": "aosp-android-emulator-host-engine",
    "manifest": {
        "url": manifest_url,
        "branch": branch,
        "revision": manifest_revision,
        "preflight_file": preflight,
        "preflight_sha256": digest(preflight),
        "pinned_manifest_file": pinned_manifest,
        "pinned_manifest_sha256": digest(pinned_manifest),
    },
    "repo_launcher": {
        "url": launcher_url,
        "sha256": launcher_sha,
        "path": os.path.expanduser("~/Library/Caches/MeoMeoPlayer/AndroidEngineSource/repo/repo"),
    },
    "projects": {
        "external_qemu_revision": qemu_revision,
        "external_grpc_revision": grpc_revision,
    },
    "host_patches": [],
    "checkout_repair": {
        "report_file": os.path.join(os.path.dirname(path), "checkout-repair-report.json"),
        "report_sha256": digest(os.path.join(os.path.dirname(path), "checkout-repair-report.json")),
    },
    "source_root": source_root,
    "darwin_platform_filter": "darwin",
    "partial_clone": True,
    "depth": 1,
    "jobs_cap": 4,
    "minimum_free_space_gib": int(min_free_gib),
    "sync_skipped_projects": sync_skip_text.split(),
    "deferred_host_patches": [],
    "recorded_at_utc": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "host": {
        "system": platform.system(),
        "machine": platform.machine(),
        "uname": output(["/usr/bin/uname", "-a"]),
        "xcode": output(["/usr/bin/xcodebuild", "-version"]),
        "rosetta_translation": output(["/usr/sbin/sysctl", "-in", "sysctl.proc_translated"]),
    },
}
patch_projects = {
    "0001-allow-macos-sdk-26.5.patch": ("external/qemu", 0),
    "0002-reuse-prebuilts-distribution-directory.patch": ("external/qemu", 0),
    "0003-optional-upstream-unit-targets.patch": ("external/qemu", 0),
    "0004-grpc-callback-null-function.patch": ("external/grpc", 0),
    "0005-netsim-callback-null-factory.patch": ("external/qemu", 0),
    "0006-netsim-callback-holds.patch": ("external/qemu", 0),
    "new0004-explicit-angle-libraries.patch": ("hardware/google/gfxstream", 4),
    "new0005-egl-on-egl-es-profile.patch": ("hardware/google/gfxstream", 4),
    "new0006-colorbuffer-lifetime.patch": ("hardware/google/gfxstream", 4),
}
patch_root_path = pathlib.Path(patches_root)
for patch_name in sorted(patch_projects):
    patch = patch_root_path / patch_name
    if not patch.is_file() or patch.is_symlink():
        record["host_patches"].append({
            "name": patch_name,
            "project": patch_projects[patch_name][0],
            "strip_level": patch_projects[patch_name][1],
            "sha256": None,
            "present": False,
            "direct_reverse_check": False,
            "applied": False,
        })
        continue
    project, strip_level = patch_projects[patch.name]
    project_root = os.path.join(source_root, project)
    apply_command = ["/usr/bin/git", "-C", project_root, "apply"]
    if strip_level:
        apply_command.extend(["-p", str(strip_level)])
    apply_command.extend(["--reverse", "--check", str(patch)])
    applied = subprocess.run(
        apply_command,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode == 0
    record["host_patches"].append({
        "name": patch.name,
        "project": project,
        "strip_level": strip_level,
        "sha256": digest(str(patch)),
        "present": True,
        "direct_reverse_check": applied,
        "applied": applied,
    })
follow_up_entry = next(
    (entry for entry in record["host_patches"]
     if entry["name"] == "0006-netsim-callback-holds.patch"),
    None,
)
predecessor_entry = next(
    (entry for entry in record["host_patches"]
     if entry["name"] == "0005-netsim-callback-null-factory.patch"),
    None,
)
if (follow_up_entry is not None and follow_up_entry.get("applied")
        and predecessor_entry is not None and predecessor_entry.get("present")):
    # 0006's verified reverse image includes the 0005 post-image.  A direct
    # reverse-check of 0005 can fail after 0006 changes the same context, so
    # retain both the diagnostic result and the effective applied state.
    predecessor_entry["applied"] = True
    predecessor_entry["covered_by_follow_up"] = "0006-netsim-callback-holds.patch"
unmanaged = []
for patch in sorted(patch_root_path.glob("*.patch")):
    if patch.name in patch_projects:
        continue
    reason = "unmanaged patch; never auto-applied"
    if patch.name == "0003-optional-upstream-unit-targets 2.patch":
        reason = "noncanonical duplicate of 0003-optional-upstream-unit-targets.patch; never auto-applied"
    elif patch.name == "new0017-iosurface-fence-poll-lock-scope.patch":
        reason = "reviewed candidate-only gfxstream patch; use --iosurface-candidate; never auto-applied"
    elif patch.name == "new0018-iosurface-producer-lifetime.patch":
        reason = "reviewed follow-up candidate-only gfxstream patch; use --iosurface-producer-lifetime-candidate; never auto-applied"
    elif patch.name == "new0018r1-iosurface-quarantine-attach-gate.patch":
        reason = "reviewed quarantine attach-gate follow-up; use --iosurface-quarantine-candidate; never auto-applied"
    unmanaged.append({"name": patch.name, "sha256": digest(str(patch)), "reason": reason})
record["unmanaged_host_patches"] = unmanaged
record["callback_fix"] = {
    "combined_patch_sha256": "0307b9322d7aeec72a19630e822e0a80a567c10250a9b6db7dfb4854740f5e70",
    "grpc_baseline_commit": "fea7de5acfa2da17203f8eea78f974b41bcb6807",
    "grpc_baseline_blob": "6227e7942507fa4838b499ded55045e4378872b0",
    "qemu_baseline_commit": "f0c183f1cc7456ecd6f3607f2f47893768ae4334",
    "qemu_baseline_blob": "b1bda8b22c1a2319ab3427728f0135640df27c48",
    "consumer_invalidation_marker": os.path.join(os.path.dirname(source_root), "build", ".meomeoplayer-netsim-callback-consumers.json"),
}
follow_up_patch = os.path.join(patches_root, "0006-netsim-callback-holds.patch")
follow_up_provenance = follow_up_patch + ".provenance.json"
follow_up_metadata = {}
try:
    with open(follow_up_provenance, encoding="utf-8") as fh:
        follow_up_metadata = json.load(fh)
except (OSError, ValueError):
    follow_up_metadata = {}
affected_files = []
source_metadata = follow_up_metadata.get("source") if isinstance(follow_up_metadata, dict) else None
if isinstance(source_metadata, dict) and isinstance(source_metadata.get("affected_files"), list):
    affected_files = source_metadata["affected_files"]
record["callback_holds_follow_up"] = {
    "patch": follow_up_patch,
    "sha256": digest(follow_up_patch),
    "provenance": follow_up_provenance,
    "provenance_sha256": digest(follow_up_provenance),
    "project": "external/qemu",
    "baseline_commit": "f0c183f1cc7456ecd6f3607f2f47893768ae4334",
    "baseline_files": affected_files,
    "applies_after": {
        "patch": "0005-netsim-callback-null-factory.patch",
        "sha256": "248d5b311189acf6808e63dd2433e3f21dd44587e54daae5479f2c05b6421eb1",
    },
    "consumer_header": "external/qemu/android/android-grpc/utils/include/android/grpc/utils/SimpleAsyncGrpc.h",
    "consumer_invalidation_marker": os.path.join(os.path.dirname(source_root), "build", ".meomeoplayer-netsim-callback-holds-consumers.json"),
    "consumer_rebuild_policy": "read-only ninja -t deps discovers every SimpleAsyncGrpc.h consumer; no handwritten TU allowlist",
    "status": "candidate-only",
}
record["gfxstream_integration"] = {
    "project": "hardware/google/gfxstream",
    "baseline_commit": "04d0287b04f72d908c621a919fa2ea5c563b1a66",
    "strip_level": 4,
    "consumer_rebuild_policy": "Ninja dependency tracking rebuilds every gfxstream source/header consumer; no handwritten TU allowlist",
    "managed_patches": [
        {
            "name": "new0004-explicit-angle-libraries.patch",
            "sha256": "4c17d00c12093427c90292dff00723a0458946754e2b36342dc50e4eeebfc405",
        },
        {
            "name": "new0005-egl-on-egl-es-profile.patch",
            "sha256": "ed61791680a730e9777ab7b1b25f2d6d84d81b322546a77820b002428e63cff2",
        },
        {
            "name": "new0006-colorbuffer-lifetime.patch",
            "sha256": "b0a799ae187f93666c8e44c6e537f6cb2b76c0034dfcd33abfbfd3d438be785b",
            "private_backend_sha256": "5c9f3e88d71e72756a8e6308a3b9eb23702a39c7114464d0a206c4bb7a921971",
        },
    ],
    "candidate_only_patches": [
        {
            "name": "new0017-iosurface-fence-poll-lock-scope.patch",
            "sha256": "f681ba4852276ef95c724aebf98f9da195a73e708a0b560468fc7ef98e698909",
            "provenance": "NativeRuntime/AndroidEngine/patches/new0017-iosurface-fence-poll-lock-scope.provenance.json",
            "provenance_sha256": digest(os.path.join(
                patches_root,
                "new0017-iosurface-fence-poll-lock-scope.provenance.json",
            )),
            "target": "host/meomeo_iosurface_capture.cpp",
            "policy": "never auto-applied to the shared checkout; use --iosurface-candidate",
            "status": "candidate-only",
        },
        {
            "name": "new0018-iosurface-producer-lifetime.patch",
            "sha256": "befffe42d9a71169ac7ea8171a497f93e668891955eb50b3b48c5ae27d2a7a82",
            "provenance": "NativeRuntime/AndroidEngine/patches/new0018-iosurface-producer-lifetime.provenance.json",
            "provenance_sha256": digest(os.path.join(
                patches_root,
                "new0018-iosurface-producer-lifetime.provenance.json",
            )),
            "target": "host/meomeo_iosurface_capture.cpp",
            "policy": "never auto-applied to the shared checkout; use --iosurface-producer-lifetime-candidate",
            "status": "candidate-only-follow-up",
            "applies_after": "new0017-iosurface-fence-poll-lock-scope.patch",
            "base_postimage_sha256": "f3bbda4ab7cd3cf25a18af01e469667ab913bb671c7c7ba56d56873a03dada28",
        },
        {
            "name": "new0018r1-iosurface-quarantine-attach-gate.patch",
            "sha256": "1de6e805c6c54a7cabfead6952e24f166fb37cba68954e7afd011ed807ddbedf",
            "provenance": "NativeRuntime/AndroidEngine/patches/new0018r1-iosurface-quarantine-attach-gate.provenance.json",
            "provenance_sha256": digest(os.path.join(
                patches_root,
                "new0018r1-iosurface-quarantine-attach-gate.provenance.json",
            )),
            "target": "host/meomeo_iosurface_capture.cpp",
            "policy": "never auto-applied to the shared checkout; use --iosurface-quarantine-candidate",
            "status": "candidate-only-follow-up",
            "applies_after": "new0018-iosurface-producer-lifetime.patch",
            "base_postimage_sha256": "e20fbcc389456e5a4fd058ac0259876c307183ca90fbf546b7d26fb01fa02e13",
        },
    ],
}
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(record, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

report_unmanaged_patch_files() {
  local patch=""
  local name=""
  for patch in "$PATCH_ROOT"/*.patch(N); do
    name="${patch:t}"
    case "$name" in
      0001-allow-macos-sdk-26.5.patch|\
      0002-reuse-prebuilts-distribution-directory.patch|\
      0003-optional-upstream-unit-targets.patch|\
      0004-grpc-callback-null-function.patch|\
      0005-netsim-callback-null-factory.patch|\
      0006-netsim-callback-holds.patch|\
      new0004-explicit-angle-libraries.patch|\
      new0005-egl-on-egl-es-profile.patch|\
      new0006-colorbuffer-lifetime.patch)
        ;;
      "0003-optional-upstream-unit-targets 2.patch")
        print -- "Skipping noncanonical duplicate patch (never auto-applied): $name"
        ;;
      new0017-iosurface-fence-poll-lock-scope.patch)
        print -- "Skipping candidate-only patch (use --iosurface-candidate; never auto-applied): $name"
        ;;
      new0018-iosurface-producer-lifetime.patch)
        print -- "Skipping follow-up candidate-only patch (use --iosurface-producer-lifetime-candidate; never auto-applied): $name"
        ;;
      new0018r1-iosurface-quarantine-attach-gate.patch)
        print -- "Skipping quarantine attach-gate follow-up (use --iosurface-quarantine-candidate; never auto-applied): $name"
        ;;
      *)
        print -- "Skipping unmanaged patch (never auto-applied): $name"
        ;;
    esac
  done
}

apply_managed_qemu_patch() {
  local patch="$1"
  [[ -f "$patch" && ! -L "$patch" ]] || die "managed QEMU patch is missing or symlinked: $patch"
  if /usr/bin/git -C "$SOURCE_ROOT/external/qemu" apply --reverse --check "$patch" >/dev/null 2>&1; then
    print -- "Host patch already applied: ${patch:t}"
  elif /usr/bin/git -C "$SOURCE_ROOT/external/qemu" apply --check "$patch"; then
    /usr/bin/git -C "$SOURCE_ROOT/external/qemu" apply "$patch"
    print -- "Applied host patch: ${patch:t}"
  else
    die "managed host patch does not match this checkout: $patch"
  fi
}

apply_host_patches() {
  local patch=""
  report_unmanaged_patch_files
  for patch in "${CANONICAL_QEMU_PATCHES[@]}"; do
    apply_managed_qemu_patch "$patch"
  done
  apply_pinned_callback_patch \
    "external/grpc" \
    "$CALLBACK_GRPC_BASELINE_FILE" \
    "$CALLBACK_GRPC_PATCH" \
    "$CALLBACK_GRPC_PATCH_SHA256" \
    "$CALLBACK_GRPC_BASELINE_COMMIT" \
    "$CALLBACK_GRPC_BASELINE_BLOB"
  apply_pinned_callback_patch_stack
  apply_pinned_source_patch \
    "$GFXSTREAM_PROJECT" \
    4 \
    "$GFXSTREAM_ANGLE_PATCH" \
    "$GFXSTREAM_ANGLE_PATCH_SHA256" \
    "$GFXSTREAM_BASELINE_COMMIT" \
    "${GFXSTREAM_ANGLE_BASELINES[@]}"
  apply_pinned_source_patch \
    "$GFXSTREAM_PROJECT" \
    4 \
    "$GFXSTREAM_EGL_PROFILE_PATCH" \
    "$GFXSTREAM_EGL_PROFILE_PATCH_SHA256" \
    "$GFXSTREAM_BASELINE_COMMIT" \
    "${GFXSTREAM_EGL_PROFILE_BASELINES[@]}"
  apply_pinned_source_patch \
    "$GFXSTREAM_PROJECT" \
    4 \
    "$GFXSTREAM_COLORBUFFER_PATCH" \
    "$GFXSTREAM_COLORBUFFER_PATCH_SHA256" \
    "$GFXSTREAM_BASELINE_COMMIT" \
    "${GFXSTREAM_COLORBUFFER_BASELINES[@]}"
  invalidate_callback_consumers
  invalidate_callback_holds_consumers
}

init_and_sync() {
  assert_free_space "Before repo sync"
  if [[ -e "$SOURCE_ROOT" && ! -d "$SOURCE_ROOT/.repo" ]]; then
    if [[ -n "$(/usr/bin/find "$SOURCE_ROOT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
      die "source root exists and is not a repo checkout: $SOURCE_ROOT"
    fi
  fi
  mkdir -p "$SOURCE_ROOT"
  (
    cd "$SOURCE_ROOT"
    local sync_project_text
    local -a sync_projects
    sync_project_text="$(/usr/bin/python3 - "$PREBUILT_MANIFEST" "$SYNC_SKIP[*]" <<'PY'
import sys
import xml.etree.ElementTree as ET

manifest_file, skip_text = sys.argv[1:]
skip = set(skip_text.split())
root = ET.parse(manifest_file).getroot()
paths = []
for project in root.findall("project"):
    path = project.get("path", project.get("name", ""))
    groups = [item for item in project.get("groups", "").split(",") if item]
    if ("notdefault" not in groups or "platform-darwin" in groups) and path not in skip:
        paths.append(path)
print(" ".join(paths))
PY
)"
    read -r -A sync_projects <<< "$sync_project_text"
    if [[ ! -d ".repo" ]]; then
      print -- "Initializing official $MANIFEST_BRANCH checkout"
      "$REPO_PATH" init \
        -u "$MANIFEST_URL" \
        -b "$MANIFEST_BRANCH" \
        --platform=darwin \
        --partial-clone \
        --clone-filter=blob:none \
        --depth=1 \
        --no-tags
    else
      print -- "Existing repo checkout found; preserving its .repo state"
    fi
    configure_host_manifest
    print -- "Syncing Darwin-selected source projects with $JOBS job(s)"
    print -- "Deferring manifest projects reserved for test/guest payloads: $SYNC_SKIP[*]"
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0=http.version \
    GIT_CONFIG_VALUE_0=HTTP/1.1 \
    GIT_TERMINAL_PROMPT=0 \
    GIT_HTTP_LOW_SPEED_LIMIT=1 \
    GIT_HTTP_LOW_SPEED_TIME=60 \
    "$REPO_PATH" sync \
      --current-branch \
      --no-tags \
      --no-clone-bundle \
      --jobs="$JOBS" \
      "$sync_projects[@]"
  )
  stop_space_guard
  assert_free_space "After repo sync"
  write_pinned_manifest
  write_provenance
}

build_engine() {
  [[ -d "$SOURCE_ROOT/.repo" ]] || die "no synced checkout at $SOURCE_ROOT; run without --build-only"
  [[ -x "$SOURCE_ROOT/external/qemu/android/rebuild.sh" ]] || die "official emulator build entrypoint is missing: $SOURCE_ROOT/external/qemu/android/rebuild.sh"
  apply_host_patches
  write_provenance
  assert_free_space "Before host-engine build"
  mkdir -p "$BUILD_ROOT" "$DIST_ROOT"
  print -- "Building official release target darwin_aarch64 with $JOBS job(s)"
  print -- "Build output: $BUILD_ROOT/objs"
  print -- "Distribution output: $DIST_ROOT"
  local build_started_seconds="$(date +%s)"
  (
    cd "$SOURCE_ROOT/external/qemu"
    CMAKE_BUILD_PARALLEL_LEVEL="$JOBS" \
    CMAKE_INSTALL_PARALLEL_LEVEL="$JOBS" \
    MAKEFLAGS="-j$JOBS" \
    ./android/rebuild.sh \
      --target darwin_aarch64 \
      --config release \
      --out "$BUILD_ROOT/objs" \
      --dist "$DIST_ROOT" \
      --test_jobs "$JOBS" \
      --ccache none \
      --cmake_option QTWEBENGINE:BOOL=FALSE \
      --cmake_option OPTION_MINBUILD:BOOL=TRUE \
      --cmake_option MEOMEOPLAYER_BUILD_UPSTREAM_TESTS:BOOL=FALSE \
      --cmake_option BUILD_TESTING:BOOL=FALSE \
      --cmake_option OPTION_ASTC_TESTS:BOOL=FALSE \
      --task-disable clean \
      --task-disable ctest \
      --task-disable coveragereport \
      --task-disable packagesamples \
      --task-disable zipintegrationtests
  )
  stop_space_guard
  refresh_callback_consumer_marker
  refresh_callback_holds_consumer_marker
  assert_free_space "After host-engine build"
  local artifact
  artifact="$(/usr/bin/python3 - "$DIST_ROOT" "$build_started_seconds" <<'PY'
import pathlib
import sys

root, started = pathlib.Path(sys.argv[1]), float(sys.argv[2])
archives = [path for path in root.glob("sdk-repo-darwin_aarch64-emulator-*.zip")
            if "-emulator-symbols-" not in path.name and "-emulator-full-debug-" not in path.name
            and path.is_file() and path.stat().st_mtime >= started - 1]
if not archives:
    raise SystemExit("no main emulator release archive was created by this build")
print(max(archives, key=lambda path: (path.stat().st_mtime_ns, path.name)))
PY
)"
  [[ -n "$artifact" ]] || die "release build completed without sdk-repo-darwin_aarch64 emulator zip"
  /usr/bin/python3 - "$PROVENANCE_DIR/build-provenance.json" "$artifact" "$BUILD_ROOT/objs" "$DIST_ROOT" "$SOURCE_ROOT" "$JOBS" <<'PY'
import hashlib
import json
import os
import platform
import subprocess
import sys
import zipfile
from datetime import datetime, timezone

path, artifact, build_root, dist_root, source_root, jobs = sys.argv[1:]

with zipfile.ZipFile(artifact) as archive:
    if "emulator/emulator" not in archive.namelist():
        raise SystemExit("release archive does not contain the emulator wrapper")

def digest(filename):
    h = hashlib.sha256()
    with open(filename, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def output(argv):
    try:
        return subprocess.check_output(argv, text=True, stderr=subprocess.STDOUT).strip()
    except Exception as exc:
        return f"unavailable: {exc}"

record = {
    "schema": "meomeoplayer.android-engine-build-provenance.v1",
    "product": "MeoMeoPlayer",
    "component": "aosp-android-emulator-host-engine",
    "source_root": source_root,
    "source_provenance": {
        "path": os.path.join(os.path.dirname(path), "source-provenance.json"),
        "sha256": digest(os.path.join(os.path.dirname(path), "source-provenance.json")),
    },
    "pinned_manifest": {
        "path": os.path.join(os.path.dirname(path), "pinned-manifest.xml"),
        "sha256": digest(os.path.join(os.path.dirname(path), "pinned-manifest.xml")),
    },
    "build_root": build_root,
    "distribution_root": dist_root,
    "target": "darwin_aarch64",
    "configuration": "release",
    "jobs": int(jobs),
    "artifact": {
        "path": artifact,
        "filename": os.path.basename(artifact),
        "bytes": os.path.getsize(artifact),
        "sha256": digest(artifact),
    },
    "recorded_at_utc": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "host": {
        "system": platform.system(),
        "machine": platform.machine(),
        "uname": output(["/usr/bin/uname", "-a"]),
        "xcode": output(["/usr/bin/xcodebuild", "-version"]),
    },
}
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(record, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
  print -- "Built release artifact: $artifact"
  write_status "built" "official darwin_aarch64 release artifact created"
}

load_callback_holds_baselines

if [[ "$ACTION" == "self-test" ]]; then
  write_status "running" "testing header-consumer invalidation in a temporary fixture"
  report_unmanaged_patch_files
  run_header_invalidation_self_test
  run_callback_patch_stack_self_test
  write_status "self-test-passed" "header-consumer invalidation fixture passed"
  exit 0
fi

if [[ "$ACTION" == "iosurface-candidate" ]]; then
  [[ -x "$SOURCE_ROOT/prebuilts/ninja/darwin-x86/ninja" ]] || die "pinned Ninja is missing; sync the Android Engine checkout first"
  write_status "running" "building the reviewed new0017 gfxstream candidate outside the shared engine"
  print -- "Building external new0017 candidate; the shared source/build/install trees remain untouched"
  /usr/bin/python3 "$REPO_ROOT/Scripts/build-iosurface-candidate.py" \
    --source-root "$SOURCE_ROOT" \
    --build-root "$BUILD_ROOT/objs" \
    --patch "$GFXSTREAM_IOSURFACE_FENCE_PATCH" \
    --provenance "$GFXSTREAM_IOSURFACE_FENCE_PROVENANCE" \
    --candidate-root "$GFXSTREAM_IOSURFACE_CANDIDATE_ROOT" \
    --receipt "$GFXSTREAM_IOSURFACE_CANDIDATE_RECEIPT" \
    --jobs "$JOBS"
  write_status "candidate-built" "external new0017 gfxstream candidate built; not installed or launched"
  exit 0
fi

if [[ "$ACTION" == "iosurface-producer-lifetime-candidate" ]]; then
  [[ -x "$SOURCE_ROOT/prebuilts/ninja/darwin-x86/ninja" ]] || die "pinned Ninja is missing; sync the Android Engine checkout first"
  [[ "$(sha256_file "$GFXSTREAM_IOSURFACE_PRODUCER_PATCH")" == "$GFXSTREAM_IOSURFACE_PRODUCER_PATCH_SHA256" ]] || \
    die "new0018 producer-lifetime patch digest does not match the reviewed candidate contract"
  write_status "running" "building the reviewed new0017 -> new0018 gfxstream candidate outside the shared engine"
  print -- "Building external new0017 -> new0018 candidate; the shared source/build/install trees remain untouched"
  /usr/bin/python3 "$REPO_ROOT/Scripts/build-iosurface-candidate.py" \
    --source-root "$SOURCE_ROOT" \
    --build-root "$BUILD_ROOT/objs" \
    --patch "$GFXSTREAM_IOSURFACE_FENCE_PATCH" \
    --provenance "$GFXSTREAM_IOSURFACE_FENCE_PROVENANCE" \
    --patch "$GFXSTREAM_IOSURFACE_PRODUCER_PATCH" \
    --provenance "$GFXSTREAM_IOSURFACE_PRODUCER_PROVENANCE" \
    --candidate-root "$GFXSTREAM_IOSURFACE_PRODUCER_CANDIDATE_ROOT" \
    --receipt "$GFXSTREAM_IOSURFACE_PRODUCER_CANDIDATE_RECEIPT" \
    --jobs "$JOBS"
  write_status "candidate-built" "external new0017 -> new0018 gfxstream candidate built; not installed or launched"
  exit 0
fi

if [[ "$ACTION" == "iosurface-quarantine-candidate" ]]; then
  [[ -x "$SOURCE_ROOT/prebuilts/ninja/darwin-x86/ninja" ]] || die "pinned Ninja is missing; sync the Android Engine checkout first"
  [[ "$(sha256_file "$GFXSTREAM_IOSURFACE_QUARANTINE_PATCH")" == "$GFXSTREAM_IOSURFACE_QUARANTINE_PATCH_SHA256" ]] || \
    die "new0018r1 quarantine attach-gate patch digest does not match the reviewed candidate contract"
  write_status "running" "building the reviewed new0017 -> new0018 -> new0018r1 gfxstream candidate outside the shared engine"
  print -- "Building external new0017 -> new0018 -> new0018r1 candidate; the shared source/build/install trees remain untouched"
  /usr/bin/python3 "$REPO_ROOT/Scripts/build-iosurface-candidate.py" \
    --source-root "$SOURCE_ROOT" \
    --build-root "$BUILD_ROOT/objs" \
    --patch "$GFXSTREAM_IOSURFACE_FENCE_PATCH" \
    --provenance "$GFXSTREAM_IOSURFACE_FENCE_PROVENANCE" \
    --patch "$GFXSTREAM_IOSURFACE_PRODUCER_PATCH" \
    --provenance "$GFXSTREAM_IOSURFACE_PRODUCER_PROVENANCE" \
    --patch "$GFXSTREAM_IOSURFACE_QUARANTINE_PATCH" \
    --provenance "$GFXSTREAM_IOSURFACE_QUARANTINE_PROVENANCE" \
    --candidate-root "$GFXSTREAM_IOSURFACE_QUARANTINE_CANDIDATE_ROOT" \
    --receipt "$GFXSTREAM_IOSURFACE_QUARANTINE_CANDIDATE_RECEIPT" \
    --jobs "$JOBS"
  write_status "candidate-built" "external new0017 -> new0018 -> new0018r1 gfxstream candidate built; not installed or launched"
  exit 0
fi

print -- "MeoMeoPlayer Android Engine bootstrap"
print -- "Workspace: $ENGINE_ROOT"
print -- "Source cache: $SOURCE_CACHE"
print -- "Log: $LOG_FILE"
verify_rosetta
assert_free_space "Initial disk check"
fetch_and_parse_manifest
prepare_repo_launcher
write_provenance

if [[ "$ACTION" == "preflight" ]]; then
  write_status "preflight-complete" "official manifest parsed; source sync not requested"
  print -- "Preflight complete: $PROVENANCE_DIR/manifest-preflight.json"
  exit 0
fi

if [[ "$ACTION" == "build" ]]; then
  write_pinned_manifest
  write_provenance
  write_status "running" "building existing synced checkout"
  start_space_guard
  build_engine
  exit 0
fi

write_status "running" "syncing official source checkout"
start_space_guard
init_and_sync
if [[ "$ACTION" == "sync" ]]; then
  write_status "synced" "official Darwin-filtered checkout synchronized"
  print -- "Sync complete: $SOURCE_ROOT"
  exit 0
fi

write_status "running" "building official darwin_aarch64 release"
start_space_guard
build_engine
exit 0
