#!/usr/bin/env python3
"""Create a candidate managed system with the reviewed ANGLE 0020 dylib.

The command is a create-only package derivation boundary.  It starts from the
verified new0019 ANGLE candidate, replaces exactly
``emulator/lib64/gles_angle/libGLESv2.dylib`` with the externally built ANGLE
0020 artifact, verifies the artifact's existing Mach-O signature, and records
the source/patch/build evidence supplied by the external builder.  It never
installs, boots, signs, or mutates the input package or the source checkout.

The receipt contract is intentionally narrower than the older
``derive-angle-metal-system.py`` helper: that helper describes a gfxstream
backend derivation and must not be used for ANGLE 0020.  ANGLE 0020 changes a
single Metal render-target move constructor on top of the reviewed 0019
candidate; only the ANGLE GLESv2 runtime is admissible at this boundary.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import uuid
from typing import Any, NoReturn


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
GUEST_SCHEMA = "meomeoplayer.managed-android-guest-provenance.v1"
RECEIPT_SCHEMA = "meomeoplayer.android-engine.metal-render-target-move-format-candidate-build.v1"
DELTA_SCHEMA = "meomeoplayer.android-engine.angle-new0020-candidate-delta.v1"
ANGLE_HOST_SCHEMA = "meomeoplayer.managed-android-host-angle-0020-reference.v1"
TARGET_ARTIFACT = "emulator/lib64/gles_angle/libGLESv2.dylib"
REQUIRED_UNCHANGED_ARTIFACTS = (
    "emulator/lib64/gles_angle/libEGL.dylib",
    "emulator/lib64/libgfxstream_backend.dylib",
)
SOURCE_RELATIVE_PATH = "src/libANGLE/renderer/metal/RenderTargetMtl.mm"
PATCH_NAME = "new0020-metal-render-target-move-format.patch"
HOST_RELATIVE = "provenance/host/managed-host-provenance.json"
RECEIPT_RELATIVE = "provenance/host/new0020-angle-candidate-receipt.json"
DELTA_RELATIVE = "provenance/host/new0020-angle-candidate-delta.json"
HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,255}$")
BASE_RELEASE_PREFIX = "meomeo-android-iosurface-new0019-angle-old-guest-"
MAX_INVENTORY = 100_000
REPO_ROOT = Path(__file__).resolve().parents[1]
APPROVED_PATCH_PATH = REPO_ROOT / "NativeRuntime/AndroidEngine/patches" / PATCH_NAME


class DeriveError(RuntimeError):
    """A candidate packaging or provenance invariant failed."""


def fail(message: str) -> NoReturn:
    raise DeriveError(message)


def absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be absolute: {path}")
    if "\x00" in os.fspath(path) or "\\" in os.fspath(path):
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(os.fspath(path)))


def lexists(path: Path) -> bool:
    return os.path.lexists(path)


def regular(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} must be a regular non-symlink file: {path}")
    return path


def directory(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} must be a regular non-symlink directory: {path}")
    return path


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")
    return digest.hexdigest()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_hash(value: Any, label: str) -> str:
    if not isinstance(value, str) or not HASH_RE.fullmatch(value):
        fail(f"{label} is not a SHA-256 digest: {value!r}")
    return value.lower()


def read_json(path: Path, label: str) -> dict[str, Any]:
    regular(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object: {path}")
    return value


def write_json(path: Path, value: dict[str, Any], mode: int = 0o600) -> None:
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    payload = (json.dumps(value, indent=2, sort_keys=True) + "\n").encode("utf-8")
    try:
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        os.chmod(path, mode)
    except OSError as exc:
        try:
            temporary.unlink()
        except OSError:
            pass
        fail(f"could not write JSON {path}: {exc}")


def relative(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        fail(f"path is outside package root: {path}")


def ensure_internal_symlink(path: Path, root: Path) -> str:
    target = os.readlink(path)
    if os.path.isabs(target):
        fail(f"package symlink has an absolute target: {path}")
    root_real = Path(os.path.realpath(root))
    resolved = Path(os.path.realpath(path))
    try:
        resolved.relative_to(root_real)
    except ValueError:
        fail(f"package symlink escapes its root: {path} -> {target}")
    if not resolved.exists():
        fail(f"package symlink target is missing: {path} -> {target}")
    return target


def inventory(root: Path) -> list[dict[str, Any]]:
    """Recompute the managed inventory, excluding self-referential system.json."""

    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in [*dirs, *files]:
            path = current_path / name
            rel = relative(path, root)
            if rel == "system.json":
                continue
            if path.is_symlink():
                target = ensure_internal_symlink(path, root)
                encoded = target.encode("utf-8")
                entries.append({
                    "path": rel,
                    "kind": "symlink",
                    "size": len(encoded),
                    "sha256": sha256_bytes(encoded),
                    "target": target,
                })
            elif path.is_file():
                entries.append({
                    "path": rel,
                    "kind": "regular",
                    "size": path.stat().st_size,
                    "sha256": sha256_file(path),
                })
            elif path.is_dir():
                continue
            else:
                fail(f"package contains an unsupported special file: {path}")
            if len(entries) > MAX_INVENTORY:
                fail(f"package inventory exceeds {MAX_INVENTORY} entries")
    return sorted(entries, key=lambda row: row["path"])


def entry_map(entries: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {str(row["path"]): row for row in entries}


def load_manifest(base: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]]]:
    manifest_path = base / "system.json"
    regular(manifest_path, "base system manifest")
    try:
        manifest_bytes = manifest_path.read_bytes()
        manifest = json.loads(manifest_bytes)
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read base system manifest: {exc}")
    if not isinstance(manifest, dict) or manifest.get("schema") != SYSTEM_SCHEMA:
        fail(f"base system manifest does not use {SYSTEM_SCHEMA}")
    entries = manifest.get("files")
    if not isinstance(entries, list) or not entries:
        fail("base system manifest has no files inventory")
    if inventory(base) != entries:
        fail("base system inventory does not match system.json before cloning")
    return manifest, manifest_bytes, entries


def resolve_receipt_file(raw: Any, label: str, receipt_path: Path) -> Path:
    if not isinstance(raw, str) or not raw:
        fail(f"{label} has no path")
    path = Path(raw).expanduser()
    if not path.is_absolute():
        path = receipt_path.parent / path
    return absolute(path, label)


def run_codesign(path: Path, label: str, tool: Path) -> dict[str, str]:
    """Verify an existing signature; never sign or mutate the artifact."""

    verify = subprocess.run(
        [str(tool), "--verify", "--strict", "--verbose=2", str(path)],
        check=False,
        text=True,
        capture_output=True,
    )
    if verify.returncode != 0:
        detail = (verify.stderr or verify.stdout).strip()
        fail(f"{label} code signature verification failed: {detail}")
    describe = subprocess.run(
        [str(tool), "-dv", "--verbose=4", str(path)],
        check=False,
        text=True,
        capture_output=True,
    )
    if describe.returncode != 0:
        detail = (describe.stderr or describe.stdout).strip()
        fail(f"{label} code signature inspection failed: {detail}")
    output = "\n".join(part for part in (describe.stdout, describe.stderr) if part)
    fields: dict[str, str] = {}
    for line in output.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            # `codesign -dv --verbose=4` emits the full digest as
            # `CandidateCDHashFull sha256=<digest>` on current macOS.  Keep
            # the algorithm annotation out of the field name while retaining
            # compatibility with the compact `CandidateCDHashFull=<digest>`
            # form used by test doubles and older tool output.
            key = key.strip()
            if key.startswith("CandidateCDHashFull "):
                key = "CandidateCDHashFull"
            fields[key] = value.strip()
    if not any("CodeDirectory v" in line for line in output.splitlines()):
        fail(f"{label} has no CodeDirectory signature")
    signature = fields.get("Signature", "").lower().replace("-", "")
    if signature != "adhoc":
        fail(f"{label} must retain an ad-hoc Mach-O signature")
    required = ("Identifier", "CandidateCDHashFull", "Signature")
    missing = [key for key in required if not fields.get(key)]
    if missing:
        fail(f"{label} signature inspection is missing {', '.join(missing)}")
    return fields


def validate_signing_receipt(receipt: dict[str, Any], observed: dict[str, str]) -> dict[str, Any]:
    signing = receipt.get("signing")
    if not isinstance(signing, dict):
        fail("ANGLE receipt has no signing record")
    if signing.get("verification") != "passed":
        fail("ANGLE receipt signing.verification is not passed")
    expected_identity = signing.get("identity")
    observed_identity = observed.get("Signature", "")
    if expected_identity not in {"adhoc", "ad-hoc", observed_identity}:
        fail("ANGLE receipt signing identity does not match the observed signature")
    if signing.get("identifier") != observed.get("Identifier"):
        fail("ANGLE receipt signing identifier does not match the rebuilt artifact")
    expected_cdhash = require_hash(signing.get("cdhash_full"), "ANGLE receipt signing.cdhash_full")
    if expected_cdhash != observed.get("CandidateCDHashFull", "").lower():
        fail("ANGLE receipt signing cdhash_full does not match the rebuilt artifact")
    return {
        "verification": "passed",
        "identity": observed_identity,
        "identifier": observed.get("Identifier"),
        "cdhash_full": observed.get("CandidateCDHashFull", "").lower(),
    }


def validate_source_patch(receipt: dict[str, Any], receipt_path: Path) -> dict[str, Any]:
    source = receipt.get("source")
    if not isinstance(source, dict):
        fail("ANGLE 0020 receipt has no source record")
    if source.get("project") != "ANGLE":
        fail("ANGLE 0020 receipt source project is not ANGLE")
    if source.get("canonical_source_modified") is not False:
        fail("ANGLE 0020 receipt does not prove the canonical source was preserved")
    if source.get("candidate_mirrors_equal") is not True:
        fail("ANGLE 0020 receipt does not prove the source mirrors are equal")
    if source.get("forward_apply_and_byte_compare") != (
        "pass; patch applied cleanly to an isolated 0019 candidate copy; build/external mirror matches"
    ):
        fail("ANGLE 0020 receipt does not record a clean isolated patch application")

    patch = receipt.get("patch")
    if not isinstance(patch, dict):
        fail("ANGLE 0020 receipt has no patch record")
    patch_path = resolve_receipt_file(patch.get("path"), "ANGLE 0020 patch", receipt_path)
    regular(patch_path, "ANGLE 0020 patch")
    if patch_path.name != PATCH_NAME:
        fail(f"ANGLE 0020 receipt names an unexpected patch: {patch_path.name!r}")
    patch_sha = sha256_file(patch_path)
    if patch_sha != require_hash(patch.get("sha256"), "ANGLE 0020 patch sha256"):
        fail("ANGLE 0020 patch does not match the receipt")
    regular(APPROVED_PATCH_PATH, "reviewed ANGLE 0020 patch")
    if patch_sha != sha256_file(APPROVED_PATCH_PATH):
        fail("ANGLE 0020 receipt patch is not the reviewed repository patch")
    if patch.get("target") != SOURCE_RELATIVE_PATH:
        fail("ANGLE 0020 patch target is not RenderTargetMtl.mm")

    before_sha = require_hash(source.get("base_source_sha256"), "ANGLE 0020 source base sha256")
    after_sha = require_hash(source.get("candidate_source_sha256"), "ANGLE 0020 source candidate sha256")
    if before_sha == after_sha:
        fail("ANGLE 0020 source before and after digests are identical")
    before_path = resolve_receipt_file(source.get("base_source_path"), "ANGLE 0020 source base", receipt_path)
    after_path = resolve_receipt_file(source.get("candidate_source_path"), "ANGLE 0020 source candidate", receipt_path)
    mirror_path = resolve_receipt_file(
        source.get("candidate_source_mirror_path"), "ANGLE 0020 source mirror", receipt_path
    )
    canonical_path = resolve_receipt_file(
        source.get("canonical_source_path"), "ANGLE 0020 canonical source", receipt_path
    )
    regular(before_path, "ANGLE 0020 source base")
    regular(after_path, "ANGLE 0020 source candidate")
    regular(mirror_path, "ANGLE 0020 source mirror")
    regular(canonical_path, "ANGLE 0020 canonical source")
    if sha256_file(before_path) != before_sha:
        fail("ANGLE 0020 source base file does not match the receipt")
    if sha256_file(after_path) != after_sha:
        fail("ANGLE 0020 source candidate file does not match the receipt")
    if sha256_file(mirror_path) != require_hash(
        source.get("candidate_source_mirror_sha256"), "ANGLE 0020 source mirror sha256"
    ):
        fail("ANGLE 0020 source mirror file does not match the receipt")
    if sha256_file(mirror_path) != after_sha:
        fail("ANGLE 0020 source mirror differs from the candidate source")
    if sha256_file(canonical_path) != require_hash(
        source.get("canonical_source_sha256"), "ANGLE 0020 canonical source sha256"
    ):
        fail("ANGLE 0020 canonical source file does not match the receipt")
    if sha256_file(canonical_path) != before_sha:
        fail("ANGLE 0020 canonical source differs from the 0019 preimage")

    # The 0019 FrameBufferMtl source is the transitive patch-stack anchor.  It
    # is intentionally checked beside the 0019 RenderTargetMtl preimage rather
    # than trusted from a free-form receipt string.
    framebuffer_path = before_path.with_name("FrameBufferMtl.mm")
    regular(framebuffer_path, "ANGLE 0019 FrameBufferMtl source")
    framebuffer_sha = sha256_file(framebuffer_path)
    if framebuffer_sha != require_hash(
        source.get("new0019_framebuffer_candidate_sha256"),
        "ANGLE 0019 FrameBufferMtl candidate sha256",
    ):
        fail("ANGLE 0020 receipt is not based on the reviewed 0019 source")

    applies_after = patch.get("applies_after")
    if not isinstance(applies_after, dict):
        fail("ANGLE 0020 patch has no applies_after record")
    parent_patch = REPO_ROOT / "NativeRuntime/AndroidEngine/patches/new0019-metal-read-target-refresh.patch"
    regular(parent_patch, "reviewed ANGLE 0019 parent patch")
    if applies_after.get("name") != parent_patch.name:
        fail("ANGLE 0020 patch parent name is not the reviewed 0019 patch")
    if require_hash(applies_after.get("sha256"), "ANGLE 0019 parent patch sha256") != sha256_file(parent_patch):
        fail("ANGLE 0020 patch parent hash does not match the reviewed 0019 patch")
    if require_hash(applies_after.get("candidate_framebuffer_sha256"), "ANGLE 0019 parent source sha256") != framebuffer_sha:
        fail("ANGLE 0020 patch parent source does not match the 0019 candidate")
    if require_hash(patch.get("preimage_sha256"), "ANGLE 0020 patch preimage sha256") != before_sha:
        fail("ANGLE 0020 patch preimage does not match the 0019 source")
    if require_hash(patch.get("postimage_sha256"), "ANGLE 0020 patch postimage sha256") != after_sha:
        fail("ANGLE 0020 patch postimage does not match the candidate source")
    return {
        "target_path": SOURCE_RELATIVE_PATH,
        "before_sha256": before_sha,
        "after_sha256": after_sha,
        "patch": {"path": str(patch_path), "sha256": patch_sha},
        "after_path": str(after_path),
        "parent_patch": {"path": str(parent_patch), "sha256": sha256_file(parent_patch)},
    }


def validate_receipt(
    receipt_path: Path,
    base: Path,
    manifest: dict[str, Any],
    base_artifact_sha: str,
    staged_artifact: Path,
    codesign_tool: Path,
) -> tuple[dict[str, Any], dict[str, Any], dict[str, str]]:
    receipt = read_json(receipt_path, "ANGLE 0020 build receipt")
    if receipt.get("schema") != RECEIPT_SCHEMA:
        fail(f"ANGLE 0020 receipt schema is not {RECEIPT_SCHEMA}: {receipt.get('schema')!r}")
    for key, expected in {
        "product": "MeoMeoPlayer",
        "target": "darwin_aarch64",
        "status": "built_candidate_external_incremental",
        "scope_status": "candidate_only_not_installed",
    }.items():
        if receipt.get(key) != expected:
            fail(f"ANGLE 0020 receipt {key} is not {expected!r}")
    base_release = manifest.get("release_id")
    if not isinstance(base_release, str) or not base_release.startswith(BASE_RELEASE_PREFIX):
        fail("input package is not the verified new0019 old-guest candidate")
    base_manifest_sha = sha256_file(base / "system.json")
    base_map = entry_map(manifest.get("files", []))
    old_artifact = receipt.get("build", {}).get("old_candidate_artifact")
    if not isinstance(old_artifact, dict):
        fail("ANGLE 0020 receipt has no build.old_candidate_artifact record")
    old_artifact_path = old_artifact.get("path")
    if not isinstance(old_artifact_path, str) or Path(old_artifact_path).name != Path(TARGET_ARTIFACT).name:
        fail("ANGLE 0020 old candidate artifact path is not libGLESv2.dylib")
    if require_hash(old_artifact.get("sha256"), "ANGLE 0020 old candidate artifact sha256") != base_artifact_sha:
        fail("ANGLE 0020 old candidate artifact does not match the input package")
    for key in ("old_candidate_sha256", "old_candidate_sha256_from_receipt"):
        if require_hash(receipt["build"].get(key), f"ANGLE 0020 build.{key}") != base_artifact_sha:
            fail(f"ANGLE 0020 build.{key} does not match the input package")
    if receipt["build"].get("old_candidate_mutated") is not False:
        fail("ANGLE 0020 receipt does not prove the 0019 artifact was preserved")
    if receipt["build"].get("old_candidate_source_target_unchanged") is not True:
        fail("ANGLE 0020 receipt does not prove the 0019 source was preserved")
    artifact = receipt.get("build", {}).get("staged_artifact")
    if not isinstance(artifact, dict):
        fail("ANGLE 0020 receipt has no staged_artifact record")
    staged_sha = sha256_file(staged_artifact)
    if staged_sha != require_hash(artifact.get("sha256"), "ANGLE 0020 staged artifact sha256"):
        fail("staged ANGLE artifact differs from the receipt")
    if artifact.get("size") != staged_artifact.stat().st_size:
        fail("ANGLE 0020 staged artifact size does not match the receipt")
    if receipt["build"].get("ninja_exit_code") != 0:
        fail("ANGLE 0020 build did not finish successfully")
    if receipt["build"].get("architecture") != "arm64" or receipt["build"].get("sdk_version") != "27.0":
        fail("ANGLE 0020 build is not the reviewed arm64 macOS 27 build")
    if receipt["build"].get("software_rendering_fallback") is not False:
        fail("ANGLE 0020 build software_rendering_fallback must be false")
    runtime = receipt.get("runtime")
    if not isinstance(runtime, dict):
        fail("ANGLE 0020 receipt has no runtime record")
    for key in ("installed", "launched", "runtime_900_soak", "vm_modified", "canonical_engine_modified", "canonical_source_modified", "applications_modified", "software_rendering_fallback"):
        if runtime.get(key) is not False:
            fail(f"ANGLE 0020 runtime.{key} must be false")
    build = receipt.get("build")
    if not isinstance(build, dict):
        fail("ANGLE receipt has no build record")
    source = validate_source_patch(receipt, receipt_path)
    observed = run_codesign(staged_artifact, "staged ANGLE libGLESv2", codesign_tool)
    signing_record = receipt.get("signing")
    if not isinstance(signing_record, dict) or signing_record.get("verification") != "passed":
        fail("ANGLE 0020 signing verification is not passed")
    if signing_record.get("identity") != "adhoc" or signing_record.get("identifier") != observed.get("Identifier"):
        fail("ANGLE 0020 signing identity does not match the staged artifact")
    expected_cdhash = require_hash(signing_record.get("candidate_cdhash_full"), "ANGLE 0020 signing candidate_cdhash_full")
    if expected_cdhash != observed.get("CandidateCDHashFull", "").lower():
        fail("ANGLE 0020 signing candidate_cdhash_full does not match the staged artifact")
    signing = {
        "verification": "passed",
        "identity": observed.get("Signature", ""),
        "identifier": observed.get("Identifier"),
        "cdhash_full": observed.get("CandidateCDHashFull", "").lower(),
    }
    abi = receipt.get("abi_check")
    if not isinstance(abi, dict) or abi.get("missing_base_exports") != 0 or abi.get("additional_exports") != 0 or abi.get("required_base_exports_preserved") is not True:
        fail("ANGLE 0020 ABI export preservation check did not pass")
    regression = receipt.get("regression")
    if not isinstance(regression, dict):
        fail("ANGLE 0020 receipt has no native regression record")
    if regression.get("base_exit_code") != 1 or regression.get("patched_exit_code") != 0 or regression.get("actual_metal_texture") is not True or regression.get("fix_check") != "pass; base reproduces the format loss and candidate source passes direct move plus vector relocation" or regression.get("software_rendering_fallback") is not False:
        fail("ANGLE 0020 native Metal move regression proof did not pass")
    return receipt, {"artifact_sha256": staged_sha, "source": source, "signing": signing}, observed


def validate_output_location(base: Path, output: Path) -> None:
    base_real = base.resolve(strict=True)
    output_real = output.resolve(strict=False)
    if output_real == base_real or base_real in output_real.parents:
        fail("candidate output must not overlap the base package")
    # The package is a private build artifact.  In particular, a symlinked
    # ancestor into Documents must not make an apparently external path safe.
    documents = (Path.home() / "Documents").resolve(strict=False)
    if output_real == documents or documents in output_real.parents:
        fail("candidate output must be outside Documents")
    if any(part == "Documents" for part in output_real.parts):
        fail("candidate output must be outside Documents")
    if lexists(output):
        fail(f"candidate output already exists; derivation is create-only: {output}")


def clone_tree(base: Path, staging: Path) -> None:
    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if lexists(staging):
        fail(f"private staging path already exists: {staging}")
    result = subprocess.run(
        ["/bin/cp", "-cR", str(base), str(staging)],
        check=False,
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        fail(f"APFS copy-on-write clone failed: {detail}")
    directory(staging, "APFS clone")


def verify_preserved_entries(
    base_entries: list[dict[str, Any]],
    candidate_entries: list[dict[str, Any]],
) -> None:
    base_map = entry_map(base_entries)
    candidate_map = entry_map(candidate_entries)
    allowed_changed = {TARGET_ARTIFACT, HOST_RELATIVE}
    allowed_added = {RECEIPT_RELATIVE, DELTA_RELATIVE}
    missing = sorted(set(base_map) - set(candidate_map))
    if missing:
        fail(f"candidate lost baseline inventory entries: {missing[:5]}")
    unexpected = sorted(set(candidate_map) - set(base_map) - allowed_added)
    if unexpected:
        fail(f"candidate contains unexpected new inventory entries: {unexpected[:5]}")
    for path, row in base_map.items():
        if path in allowed_changed:
            continue
        if candidate_map[path] != row:
            fail(f"candidate changed an unapproved baseline entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = absolute(args.base_system, "base managed system")
    staged = absolute(args.staged_artifact, "staged ANGLE artifact")
    receipt_path = absolute(args.receipt, "ANGLE build receipt")
    output = absolute(args.output, "candidate output")
    codesign_tool = absolute(args.codesign_tool, "codesign tool")
    if not RELEASE_RE.fullmatch(args.release_id):
        fail(f"release ID contains unsafe characters: {args.release_id!r}")
    directory(base, "base managed system")
    regular(staged, "staged ANGLE artifact")
    regular(receipt_path, "ANGLE build receipt")
    regular(codesign_tool, "codesign tool")
    validate_output_location(base, output)

    manifest, manifest_bytes, base_entries = load_manifest(base)
    release_id = manifest.get("release_id")
    if not isinstance(release_id, str) or not release_id.startswith(BASE_RELEASE_PREFIX):
        fail("base managed system is not the verified new0019 ANGLE old-guest candidate")
    host_record = manifest.get("host_source_provenance")
    guest_record = manifest.get("guest_source_provenance")
    if not isinstance(host_record, dict) or not isinstance(guest_record, dict):
        fail("base manifest is missing host or guest provenance records")
    if host_record.get("path") != HOST_RELATIVE:
        fail("base host provenance path is not the managed host provenance")
    host_path = base / HOST_RELATIVE
    guest_path = base / str(guest_record.get("path", ""))
    regular(host_path, "base host provenance")
    regular(guest_path, "base guest provenance")
    if sha256_file(host_path) != require_hash(host_record.get("sha256"), "base host provenance sha256"):
        fail("base host provenance digest does not match system.json")
    if sha256_file(guest_path) != require_hash(guest_record.get("sha256"), "base guest provenance sha256"):
        fail("base guest provenance digest does not match system.json")
    host = read_json(host_path, "base host provenance")
    guest = read_json(guest_path, "base guest provenance")
    if host.get("schema") != HOST_SCHEMA:
        fail("base host provenance has an unexpected schema")
    if guest.get("schema") != GUEST_SCHEMA:
        fail("base guest provenance has an unexpected schema")
    iosurface = host.get("derived_iosurface_transport_layer")
    if not isinstance(iosurface, dict):
        fail("base host provenance has no derived_iosurface_transport_layer")
    if iosurface.get("production_rollout_accepted") is not False:
        fail("base IOSurface layer must already have production_rollout_accepted=false")
    angle0019 = host.get("derived_angle_0019_layer")
    if not isinstance(angle0019, dict):
        fail("base host provenance has no derived_angle_0019_layer")
    if angle0019.get("production_rollout_accepted") is not False:
        fail("base ANGLE 0019 layer must already have production_rollout_accepted=false")
    if angle0019.get("artifact_path") != TARGET_ARTIFACT:
        fail("base ANGLE 0019 layer names an unexpected artifact")
    base_map = entry_map(base_entries)
    base_artifact = base / TARGET_ARTIFACT
    regular(base_artifact, "base ANGLE libGLESv2 artifact")
    base_artifact_entry = base_map.get(TARGET_ARTIFACT)
    if not isinstance(base_artifact_entry, dict) or base_artifact_entry.get("kind") != "regular":
        fail("base system manifest does not inventory the ANGLE libGLESv2 artifact")
    base_artifact_sha = sha256_file(base_artifact)
    if base_artifact_sha != require_hash(base_artifact_entry.get("sha256"), "base ANGLE artifact sha256"):
        fail("base ANGLE artifact digest does not match system.json")

    receipt, receipt_projection, observed_signature = validate_receipt(
        receipt_path, base, manifest, base_artifact_sha, staged, codesign_tool
    )
    staged_sha = receipt_projection["artifact_sha256"]
    base_manifest_sha = sha256_bytes(manifest_bytes)
    base_guest_sha = sha256_file(guest_path)
    base_host_sha = sha256_file(host_path)

    output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    clone_tree(base, staging)
    published = False
    try:
        cloned_entries = inventory(staging)
        if cloned_entries != base_entries:
            fail("APFS clone changed baseline inventory before replacement")
        cloned_artifact = staging / TARGET_ARTIFACT
        regular(cloned_artifact, "cloned ANGLE libGLESv2 artifact")
        if sha256_file(cloned_artifact) != base_artifact_sha:
            fail("APFS clone changed the ANGLE artifact before replacement")
        shutil.copy2(staged, cloned_artifact)
        if sha256_file(cloned_artifact) != staged_sha:
            fail("candidate ANGLE artifact copy does not match its receipt")
        copied_signature = run_codesign(cloned_artifact, "candidate ANGLE libGLESv2", codesign_tool)
        # The verifier includes the absolute `Executable=` path in its
        # diagnostic output. That path necessarily changes after the artifact
        # is copied into the candidate package; compare only stable signature
        # identity fields.
        stable_signature_fields = ("Identifier", "CandidateCDHashFull", "Signature")
        if any(copied_signature.get(key) != observed_signature.get(key) for key in stable_signature_fields):
            fail("candidate ANGLE artifact signature changed during copy")

        candidate_receipt = staging / RECEIPT_RELATIVE
        if lexists(candidate_receipt):
            fail(f"reserved receipt path already exists: {RECEIPT_RELATIVE}")
        shutil.copy2(receipt_path, candidate_receipt)
        if sha256_file(candidate_receipt) != sha256_file(receipt_path):
            fail("copied ANGLE receipt differs from the external receipt")
        receipt_sha = sha256_file(candidate_receipt)

        derived_host = copy.deepcopy(host)
        derived_host["derived_angle_0020_layer"] = {
            "schema": ANGLE_HOST_SCHEMA,
            "release_id": args.release_id,
            "base_release_id": release_id,
            "base_manifest_sha256": base_manifest_sha,
            "base_host_provenance_sha256": base_host_sha,
            "artifact_path": TARGET_ARTIFACT,
            "base_artifact_sha256": base_artifact_sha,
            "derived_artifact_sha256": staged_sha,
            "candidate_receipt_path": RECEIPT_RELATIVE,
            "candidate_receipt_sha256": receipt_sha,
            "delta_provenance_path": DELTA_RELATIVE,
            "guest_preserved": True,
            "host_gpu_required": True,
            "software_rendering_fallback": False,
            "production_rollout_accepted": False,
            "parent_angle_layer": "derived_angle_0019_layer",
            "parent_angle_artifact_sha256": base_artifact_sha,
        }
        write_json(staging / HOST_RELATIVE, derived_host)
        derived_host_sha = sha256_file(staging / HOST_RELATIVE)

        delta = {
            "schema": DELTA_SCHEMA,
            "release_id": args.release_id,
            "base_release_id": release_id,
            "base_manifest_sha256": base_manifest_sha,
            "base_host_provenance_sha256": base_host_sha,
            "base_guest_provenance_sha256": base_guest_sha,
            "artifact": {
                "path": TARGET_ARTIFACT,
                "base_sha256": base_artifact_sha,
                "derived_sha256": staged_sha,
                "receipt_sha256": receipt_sha,
                "signature": receipt_projection["signing"],
            },
            "source_patch": receipt_projection["source"],
            "parent_angle_layer": {
                "name": "derived_angle_0019_layer",
                "artifact_sha256": base_artifact_sha,
            },
            "changed_paths": [TARGET_ARTIFACT, HOST_RELATIVE, RECEIPT_RELATIVE, DELTA_RELATIVE, "system.json"],
            "policy": {
                "canonical_system_mutated": False,
                "base_guest_preserved": True,
                "all_other_host_bytes_preserved": True,
                "software_rendering_fallback": False,
                "installation_performed": False,
                "runtime_launch": False,
                "production_rollout_accepted": False,
            },
        }
        delta_path = staging / DELTA_RELATIVE
        if lexists(delta_path):
            fail(f"reserved delta path already exists: {DELTA_RELATIVE}")
        write_json(delta_path, delta)

        candidate_entries = inventory(staging)
        verify_preserved_entries(base_entries, candidate_entries)
        candidate_map = entry_map(candidate_entries)
        if candidate_map[TARGET_ARTIFACT]["sha256"] != staged_sha:
            fail("candidate inventory does not bind the rebuilt ANGLE artifact")
        if sha256_file(staging / str(guest_record["path"])) != base_guest_sha:
            fail("guest provenance changed in ANGLE candidate")
        if sha256_file(staging / HOST_RELATIVE) != derived_host_sha:
            fail("candidate host provenance changed unexpectedly")

        final_manifest = copy.deepcopy(manifest)
        final_manifest["release_id"] = args.release_id
        final_manifest["host_source_provenance"] = {"path": HOST_RELATIVE, "sha256": derived_host_sha}
        final_manifest["guest_source_provenance"] = copy.deepcopy(guest_record)
        final_manifest["files"] = candidate_entries
        write_json(staging / "system.json", final_manifest)
        final_manifest_sha = sha256_file(staging / "system.json")
        if inventory(staging) != candidate_entries:
            fail("candidate inventory changed while writing system.json")
        if lexists(output):
            fail(f"candidate output appeared during staging; refusing to replace it: {output}")
        os.replace(staging, output)
        published = True
        return {
            "status": "staged_candidate_only",
            "package": str(output),
            "release_id": args.release_id,
            "base_release_id": release_id,
            "manifest": str(output / "system.json"),
            "manifest_sha256": final_manifest_sha,
            "base_manifest_sha256": base_manifest_sha,
            "artifact_path": TARGET_ARTIFACT,
            "artifact_sha256": staged_sha,
            "receipt": str(output / RECEIPT_RELATIVE),
            "receipt_sha256": receipt_sha,
            "delta": str(output / DELTA_RELATIVE),
            "host_provenance_sha256": derived_host_sha,
            "guest_provenance_sha256": base_guest_sha,
            "inventory_entries": len(candidate_entries),
            "base_guest_unchanged": True,
            "all_other_host_bytes_unchanged": True,
            "canonical_mutated": False,
            "installation_performed": False,
            "runtime_launched": False,
            "production_rollout_accepted": False,
            "parent_candidate_preserved": True,
        }
    finally:
        if not published and lexists(staging):
            shutil.rmtree(staging)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", required=True, help="verified new0019 ANGLE old-guest managed system")
    parser.add_argument("--staged-artifact", required=True, help="rebuilt ANGLE 0020 libGLESv2.dylib")
    parser.add_argument("--receipt", required=True, help="ANGLE 0020 external build receipt")
    parser.add_argument("--output", required=True, help="new candidate package path")
    parser.add_argument("--release-id", required=True, help="derived candidate release ID")
    parser.add_argument("--codesign-tool", default="/usr/bin/codesign", help="codesign verifier (tests may inject a stub)")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    try:
        result = derive(parse_args(argv))
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    except DeriveError as exc:
        print(f"derive-angle-0020-candidate-system.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
