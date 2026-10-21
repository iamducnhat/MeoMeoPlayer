#!/usr/bin/env python3
"""Derive a candidate system with opt-in GPU composition diagnostics (0021).

The input must be the exact, loader-verified ANGLE 0020 candidate.  This
command replaces only the host ANGLE and gfxstream libraries with externally
built, ad-hoc-signed artifacts and records one receipt for each artifact.  It
is a create-only boundary: it never installs, launches, signs, or modifies a
managed system, guest image, canonical engine checkout, or source checkout.

The 0021 patch is diagnostic instrumentation for the existing hardware
IOSurface path.  It does not change the renderer, add a CPU readback, add a
GPU wait, or select software rendering.  The candidate remains ineligible for
production until a separate native GPU/UI acceptance run proves it.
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
RECEIPT_SCHEMA = "meomeoplayer.android-engine.gpu-compose-blit-diagnostics-candidate-build.v1"
DELTA_SCHEMA = "meomeoplayer.android-engine.gpu-compose-blit-diagnostics-0021-delta.v1"
HOST_LAYER_SCHEMA = "meomeoplayer.managed-android-host-gpu-diagnostics-0021-reference.v1"
PATCH_NAME = "new0021-gpu-compose-blit-diagnostics.patch"
PATCH_RELATIVE = "NativeRuntime/AndroidEngine/patches/" + PATCH_NAME
HOST_RELATIVE = "provenance/host/managed-host-provenance.json"
ANGLE_PATH = "emulator/lib64/gles_angle/libGLESv2.dylib"
GFXSTREAM_PATH = "emulator/lib64/libgfxstream_backend.dylib"
ANGLE_RECEIPT_RELATIVE = "provenance/host/new0021-angle-diagnostics-receipt.json"
GFXSTREAM_RECEIPT_RELATIVE = "provenance/host/new0021-gfxstream-diagnostics-receipt.json"
DELTA_RELATIVE = "provenance/host/new0021-gpu-compose-blit-diagnostics-delta.json"
RECEIPT_RELATIVE_BY_COMPONENT = {
    "angle": ANGLE_RECEIPT_RELATIVE,
    "gfxstream": GFXSTREAM_RECEIPT_RELATIVE,
}
ARTIFACT_PATH_BY_COMPONENT = {"angle": ANGLE_PATH, "gfxstream": GFXSTREAM_PATH}
REQUIRED_PATCH_TARGETS = {
    "angle": {
        "external/angle/src/libANGLE/renderer/metal/FrameBufferMtl.mm",
    },
    "gfxstream": {
        "hardware/google/gfxstream/host/gl/compositor_gl.cpp",
        "hardware/google/gfxstream/host/gl/texture_draw.cpp",
        "hardware/google/gfxstream/host/gl/color_buffer_gl.cpp",
        "hardware/google/gfxstream/host/gl/meomeo_gpu_diagnostics.h",
    },
}
HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,255}$")
MAX_INVENTORY = 100_000
REPO_ROOT = Path(__file__).resolve().parents[1]
APPROVED_PATCH_PATH = REPO_ROOT / "NativeRuntime/AndroidEngine/patches" / PATCH_NAME


class DeriveError(RuntimeError):
    """A candidate package or provenance invariant failed."""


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
    verify = subprocess.run(
        [str(tool), "--verify", "--strict", "--verbose=2", str(path)],
        check=False,
        text=True,
        capture_output=True,
    )
    if verify.returncode != 0:
        fail(f"{label} code signature verification failed")
    describe = subprocess.run(
        [str(tool), "-dv", "--verbose=4", str(path)],
        check=False,
        text=True,
        capture_output=True,
    )
    if describe.returncode != 0:
        fail(f"{label} code signature inspection failed")
    output = "\n".join(part for part in (describe.stdout, describe.stderr) if part)
    fields: dict[str, str] = {}
    for line in output.splitlines():
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        if key.startswith("CandidateCDHashFull "):
            key = "CandidateCDHashFull"
        fields[key] = value.strip()
    if not any("CodeDirectory v" in line for line in output.splitlines()):
        fail(f"{label} has no CodeDirectory signature")
    if fields.get("Signature", "").lower().replace("-", "") != "adhoc":
        fail(f"{label} must retain an ad-hoc Mach-O signature")
    for key in ("Identifier", "CandidateCDHashFull", "Signature"):
        if not fields.get(key):
            fail(f"{label} signature inspection is missing {key}")
    return fields


def validate_base_0020(
    base: Path,
    manifest: dict[str, Any],
    entries: list[dict[str, Any]],
) -> tuple[dict[str, Any], dict[str, Any], str, str, str]:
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
    host_sha = sha256_file(host_path)
    guest_sha = sha256_file(guest_path)
    if host_sha != require_hash(host_record.get("sha256"), "base host provenance sha256"):
        fail("base host provenance digest does not match system.json")
    if guest_sha != require_hash(guest_record.get("sha256"), "base guest provenance sha256"):
        fail("base guest provenance digest does not match system.json")
    host = read_json(host_path, "base host provenance")
    guest = read_json(guest_path, "base guest provenance")
    if host.get("schema") != HOST_SCHEMA:
        fail("base host provenance has an unexpected schema")
    if guest.get("schema") != GUEST_SCHEMA:
        fail("base guest provenance has an unexpected schema")
    iosurface = host.get("derived_iosurface_transport_layer")
    angle0020 = host.get("derived_angle_0020_layer")
    if not isinstance(iosurface, dict) or iosurface.get("production_rollout_accepted") is not False:
        fail("base IOSurface layer is not an explicit unaccepted candidate")
    if not isinstance(angle0020, dict):
        fail("base host provenance has no derived_angle_0020_layer")
    if angle0020.get("schema") != "meomeoplayer.managed-android-host-angle-0020-reference.v1":
        fail("base ANGLE layer is not the reviewed 0020 layer")
    if angle0020.get("production_rollout_accepted") is not False:
        fail("base ANGLE 0020 layer must remain unaccepted")
    if angle0020.get("artifact_path") != ANGLE_PATH:
        fail("base ANGLE 0020 layer names an unexpected artifact")
    if angle0020.get("parent_angle_layer") != "derived_angle_0019_layer":
        fail("base ANGLE 0020 layer is not attached to the reviewed 0019 parent")
    receipt_path = angle0020.get("candidate_receipt_path")
    delta_path = angle0020.get("delta_provenance_path")
    if receipt_path != "provenance/host/new0020-angle-candidate-receipt.json":
        fail("base ANGLE 0020 receipt path is not the reviewed path")
    if delta_path != "provenance/host/new0020-angle-candidate-delta.json":
        fail("base ANGLE 0020 delta path is not the reviewed path")
    for relative_path, label in ((receipt_path, "base ANGLE 0020 receipt"), (delta_path, "base ANGLE 0020 delta")):
        path = base / str(relative_path)
        regular(path, label)
    base_map = entry_map(entries)
    for artifact_path in (ANGLE_PATH, GFXSTREAM_PATH):
        artifact = base / artifact_path
        regular(artifact, f"base {artifact_path}")
        entry = base_map.get(artifact_path)
        if not isinstance(entry, dict) or entry.get("kind") != "regular":
            fail(f"base manifest does not inventory {artifact_path}")
        if sha256_file(artifact) != require_hash(entry.get("sha256"), f"base {artifact_path} sha256"):
            fail(f"base {artifact_path} digest does not match system.json")
    base_manifest_sha = sha256_file(base / "system.json")
    return host, guest, host_sha, guest_sha, base_manifest_sha


def validate_receipt(
    component: str,
    receipt_path: Path,
    staged: Path,
    base_artifact_sha: str,
    codesign_tool: Path,
    patch_sha: str,
) -> tuple[dict[str, Any], dict[str, Any], dict[str, str]]:
    receipt = read_json(receipt_path, f"0021 {component} build receipt")
    if receipt.get("schema") != RECEIPT_SCHEMA:
        fail(f"0021 {component} receipt schema is not {RECEIPT_SCHEMA}")
    for key, expected in {
        "product": "MeoMeoPlayer",
        "target": "darwin_aarch64",
        "status": "built_candidate_external_incremental",
        "scope_status": "candidate_only_not_installed",
        "component": component,
    }.items():
        if receipt.get(key) != expected:
            fail(f"0021 {component} receipt {key} is not {expected!r}")
    source = receipt.get("source")
    if not isinstance(source, dict) or source.get("canonical_source_modified") is not False:
        fail(f"0021 {component} receipt does not prove canonical source preservation")
    if source.get("candidate_mirrors_equal") is not True:
        fail(f"0021 {component} receipt does not prove candidate mirror equality")
    patch = receipt.get("patch")
    if not isinstance(patch, dict):
        fail(f"0021 {component} receipt has no patch record")
    patch_path = resolve_receipt_file(patch.get("path"), f"0021 {component} patch", receipt_path)
    regular(patch_path, f"0021 {component} patch")
    if patch_path.name != PATCH_NAME or require_hash(patch.get("sha256"), f"0021 {component} patch sha256") != patch_sha:
        fail(f"0021 {component} receipt patch does not match the reviewed 0021 patch")
    target_paths = patch.get("target_paths")
    if not isinstance(target_paths, list) or not REQUIRED_PATCH_TARGETS[component].issubset(set(target_paths)):
        fail(f"0021 {component} receipt patch target list is incomplete")
    build = receipt.get("build")
    if not isinstance(build, dict):
        fail(f"0021 {component} receipt has no build record")
    if build.get("architecture") != "arm64" or build.get("sdk_version") != "27.0":
        fail(f"0021 {component} build is not the reviewed arm64 macOS 27 build")
    if build.get("ninja_exit_code") != 0 or build.get("software_rendering_fallback") is not False:
        fail(f"0021 {component} build did not pass the native GPU build gates")
    old = build.get("old_candidate_artifact")
    staged_record = build.get("staged_artifact")
    if not isinstance(old, dict) or require_hash(old.get("sha256"), f"0021 {component} old artifact sha256") != base_artifact_sha:
        fail(f"0021 {component} receipt does not bind the exact 0020 input artifact")
    old_path = old.get("path")
    if not isinstance(old_path, str) or Path(old_path).as_posix().rstrip("/").endswith(
        ARTIFACT_PATH_BY_COMPONENT[component]
    ) is False:
        fail(f"0021 {component} receipt names the wrong 0020 input artifact")
    if old.get("mutated") is not False:
        fail(f"0021 {component} receipt does not prove the 0020 artifact was preserved")
    if not isinstance(staged_record, dict):
        fail(f"0021 {component} receipt has no staged_artifact record")
    staged_sha = sha256_file(staged)
    receipt_staged_path = resolve_receipt_file(
        staged_record.get("path"), f"0021 {component} staged artifact", receipt_path
    )
    if receipt_staged_path.resolve(strict=True) != staged.resolve(strict=True):
        fail(f"0021 {component} receipt staged path does not match the supplied artifact")
    if staged_sha != require_hash(staged_record.get("sha256"), f"0021 {component} staged artifact sha256"):
        fail(f"staged 0021 {component} artifact differs from the receipt")
    if staged_record.get("size") != staged.stat().st_size:
        fail(f"0021 {component} staged artifact size does not match the receipt")
    runtime = receipt.get("runtime")
    if not isinstance(runtime, dict):
        fail(f"0021 {component} receipt has no runtime record")
    for key in ("installed", "launched", "runtime_900_soak", "vm_modified", "canonical_engine_modified", "canonical_source_modified", "applications_modified", "software_rendering_fallback"):
        if runtime.get(key) is not False:
            fail(f"0021 {component} runtime.{key} must be false")
    signing = receipt.get("signing")
    if not isinstance(signing, dict) or signing.get("verification") != "passed":
        fail(f"0021 {component} signing verification is not passed")
    observed = run_codesign(staged, f"staged 0021 {component} artifact", codesign_tool)
    if signing.get("identity") not in {"adhoc", "ad-hoc", observed.get("Signature")}:
        fail(f"0021 {component} signing identity does not match the artifact")
    if signing.get("identifier") != observed.get("Identifier"):
        fail(f"0021 {component} signing identifier does not match the artifact")
    if require_hash(signing.get("candidate_cdhash_full"), f"0021 {component} cdhash") != observed.get("CandidateCDHashFull", "").lower():
        fail(f"0021 {component} signing cdhash does not match the artifact")
    return receipt, {
        "artifact_sha256": staged_sha,
        "source": copy.deepcopy(source),
        "signing": {
            "verification": "passed",
            "identity": observed.get("Signature"),
            "identifier": observed.get("Identifier"),
            "cdhash_full": observed.get("CandidateCDHashFull", "").lower(),
        },
    }, observed


def validate_output_location(base: Path, output: Path) -> None:
    base_real = base.resolve(strict=True)
    output_real = output.resolve(strict=False)
    if output_real == base_real or base_real in output_real.parents:
        fail("candidate output must not overlap the base package")
    documents = (Path.home() / "Documents").resolve(strict=False)
    if output_real == documents or documents in output_real.parents or any(part == "Documents" for part in output_real.parts):
        fail("candidate output must be outside Documents")
    if lexists(output):
        fail(f"candidate output already exists; derivation is create-only: {output}")


def clone_tree(base: Path, staging: Path) -> None:
    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if lexists(staging):
        fail(f"private staging path already exists: {staging}")
    result = subprocess.run(["/bin/cp", "-cR", str(base), str(staging)], check=False, text=True, capture_output=True)
    if result.returncode != 0:
        fail("APFS copy-on-write clone failed")
    directory(staging, "APFS clone")


def verify_preserved_entries(base_entries: list[dict[str, Any]], candidate_entries: list[dict[str, Any]]) -> None:
    base_map = entry_map(base_entries)
    candidate_map = entry_map(candidate_entries)
    changed = {ANGLE_PATH, GFXSTREAM_PATH, HOST_RELATIVE}
    added = {ANGLE_RECEIPT_RELATIVE, GFXSTREAM_RECEIPT_RELATIVE, DELTA_RELATIVE}
    missing = sorted(set(base_map) - set(candidate_map))
    if missing:
        fail(f"candidate lost baseline inventory entries: {missing[:5]}")
    unexpected = sorted(set(candidate_map) - set(base_map) - added)
    if unexpected:
        fail(f"candidate contains unexpected new inventory entries: {unexpected[:5]}")
    for path, row in base_map.items():
        if path in changed:
            continue
        if candidate_map[path] != row:
            fail(f"candidate changed an unapproved baseline entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = absolute(args.base_system, "base managed system")
    staged_angle = absolute(args.staged_angle, "staged ANGLE artifact")
    staged_gfxstream = absolute(args.staged_gfxstream, "staged gfxstream artifact")
    angle_receipt_path = absolute(args.angle_receipt, "0021 ANGLE receipt")
    gfxstream_receipt_path = absolute(args.gfxstream_receipt, "0021 gfxstream receipt")
    output = absolute(args.output, "candidate output")
    codesign_tool = absolute(args.codesign_tool, "codesign tool")
    if not RELEASE_RE.fullmatch(args.release_id):
        fail(f"release ID contains unsafe characters: {args.release_id!r}")
    directory(base, "base managed system")
    for path, label in ((staged_angle, "staged ANGLE artifact"), (staged_gfxstream, "staged gfxstream artifact"), (angle_receipt_path, "0021 ANGLE receipt"), (gfxstream_receipt_path, "0021 gfxstream receipt"), (codesign_tool, "codesign tool")):
        regular(path, label)
    validate_output_location(base, output)
    regular(APPROVED_PATCH_PATH, "reviewed 0021 patch")
    patch_sha = sha256_file(APPROVED_PATCH_PATH)
    manifest, manifest_bytes, base_entries = load_manifest(base)
    host, guest, base_host_sha, base_guest_sha, base_manifest_sha = validate_base_0020(base, manifest, base_entries)
    base_map = entry_map(base_entries)
    base_angle_sha = require_hash(base_map[ANGLE_PATH].get("sha256"), "base ANGLE artifact sha256")
    base_gfx_sha = require_hash(base_map[GFXSTREAM_PATH].get("sha256"), "base gfxstream artifact sha256")
    angle_receipt, angle_projection, angle_signature = validate_receipt("angle", angle_receipt_path, staged_angle, base_angle_sha, codesign_tool, patch_sha)
    gfx_receipt, gfx_projection, gfx_signature = validate_receipt("gfxstream", gfxstream_receipt_path, staged_gfxstream, base_gfx_sha, codesign_tool, patch_sha)
    base_manifest_sha = sha256_bytes(manifest_bytes)
    output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    clone_tree(base, staging)
    published = False
    try:
        if inventory(staging) != base_entries:
            fail("APFS clone changed baseline inventory before replacement")
        for source, relative_path, expected_sha in ((staged_angle, ANGLE_PATH, angle_projection["artifact_sha256"]), (staged_gfxstream, GFXSTREAM_PATH, gfx_projection["artifact_sha256"])):
            target = staging / relative_path
            regular(target, f"cloned {relative_path}")
            shutil.copy2(source, target)
            if sha256_file(target) != expected_sha:
                fail(f"candidate copy does not match the receipt: {relative_path}")
        for source, relative_path in ((angle_receipt_path, ANGLE_RECEIPT_RELATIVE), (gfxstream_receipt_path, GFXSTREAM_RECEIPT_RELATIVE)):
            target = staging / relative_path
            if lexists(target):
                fail(f"reserved receipt path already exists: {relative_path}")
            shutil.copy2(source, target)
            if sha256_file(target) != sha256_file(source):
                fail(f"copied receipt differs from its external receipt: {relative_path}")
        angle_receipt_sha = sha256_file(staging / ANGLE_RECEIPT_RELATIVE)
        gfx_receipt_sha = sha256_file(staging / GFXSTREAM_RECEIPT_RELATIVE)
        derived_host = copy.deepcopy(host)
        derived_host["derived_gpu_diagnostics_0021_layer"] = {
            "schema": HOST_LAYER_SCHEMA,
            "release_id": args.release_id,
            "base_release_id": manifest.get("release_id"),
            "base_manifest_sha256": base_manifest_sha,
            "base_host_provenance_sha256": base_host_sha,
            "parent_angle_layer": "derived_angle_0020_layer",
            "artifact_paths": [ANGLE_PATH, GFXSTREAM_PATH],
            "artifacts": [
                {"component": "angle", "path": ANGLE_PATH, "base_sha256": base_angle_sha, "derived_sha256": angle_projection["artifact_sha256"], "receipt_path": ANGLE_RECEIPT_RELATIVE, "receipt_sha256": angle_receipt_sha},
                {"component": "gfxstream", "path": GFXSTREAM_PATH, "base_sha256": base_gfx_sha, "derived_sha256": gfx_projection["artifact_sha256"], "receipt_path": GFXSTREAM_RECEIPT_RELATIVE, "receipt_sha256": gfx_receipt_sha},
            ],
            "delta_provenance_path": DELTA_RELATIVE,
            "diagnostics_environment": {"MEOMEOPLAYER_GPU_DIAGNOSTICS": "1"},
            "host_gpu_required": True,
            "software_rendering_fallback": False,
            "production_rollout_accepted": False,
            "candidate_only": True,
        }
        write_json(staging / HOST_RELATIVE, derived_host)
        derived_host_sha = sha256_file(staging / HOST_RELATIVE)
        delta = {
            "schema": DELTA_SCHEMA,
            "release_id": args.release_id,
            "base_release_id": manifest.get("release_id"),
            "base_manifest_sha256": base_manifest_sha,
            "base_host_provenance_sha256": base_host_sha,
            "base_guest_provenance_sha256": base_guest_sha,
            "parent_layer": "derived_angle_0020_layer",
            "artifacts": [
                {"component": "angle", "path": ANGLE_PATH, "base_sha256": base_angle_sha, "derived_sha256": angle_projection["artifact_sha256"], "receipt_sha256": angle_receipt_sha, "signing": angle_projection["signing"]},
                {"component": "gfxstream", "path": GFXSTREAM_PATH, "base_sha256": base_gfx_sha, "derived_sha256": gfx_projection["artifact_sha256"], "receipt_sha256": gfx_receipt_sha, "signing": gfx_projection["signing"]},
            ],
            "patch": {"path": PATCH_RELATIVE, "sha256": patch_sha, "diagnostic_only": True},
            "changed_paths": [ANGLE_PATH, GFXSTREAM_PATH, HOST_RELATIVE, ANGLE_RECEIPT_RELATIVE, GFXSTREAM_RECEIPT_RELATIVE, DELTA_RELATIVE, "system.json"],
            "policy": {
                "canonical_system_mutated": False,
                "base_guest_preserved": True,
                "all_other_host_bytes_preserved": True,
                "host_gpu_required": True,
                "software_rendering_fallback": False,
                "installation_performed": False,
                "runtime_launch": False,
                "production_rollout_accepted": False,
                "diagnostics_opt_in_only": True,
            },
        }
        write_json(staging / DELTA_RELATIVE, delta)
        candidate_entries = inventory(staging)
        verify_preserved_entries(base_entries, candidate_entries)
        final_manifest = copy.deepcopy(manifest)
        final_manifest["release_id"] = args.release_id
        final_manifest["host_source_provenance"] = {"path": HOST_RELATIVE, "sha256": derived_host_sha}
        final_manifest["guest_source_provenance"] = copy.deepcopy(manifest["guest_source_provenance"])
        final_manifest["files"] = candidate_entries
        write_json(staging / "system.json", final_manifest)
        if inventory(staging) != candidate_entries:
            fail("candidate inventory changed while writing system.json")
        final_manifest_sha = sha256_file(staging / "system.json")
        if lexists(output):
            fail(f"candidate output appeared during staging; refusing to replace it: {output}")
        os.replace(staging, output)
        published = True
        return {
            "status": "staged_candidate_only",
            "package": str(output),
            "release_id": args.release_id,
            "base_release_id": manifest.get("release_id"),
            "manifest": str(output / "system.json"),
            "manifest_sha256": final_manifest_sha,
            "base_manifest_sha256": base_manifest_sha,
            "patch_sha256": patch_sha,
            "artifacts": {
                "angle": angle_projection["artifact_sha256"],
                "gfxstream": gfx_projection["artifact_sha256"],
            },
            "production_rollout_accepted": False,
            "installation_performed": False,
            "runtime_launched": False,
            "software_rendering_fallback": False,
            "base_guest_unchanged": True,
            "all_other_host_bytes_unchanged": True,
        }
    finally:
        if not published and lexists(staging):
            shutil.rmtree(staging)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", required=True, help="exact verified ANGLE 0020 managed system")
    parser.add_argument("--staged-angle", required=True, help="rebuilt ANGLE libGLESv2.dylib")
    parser.add_argument("--staged-gfxstream", required=True, help="rebuilt gfxstream backend dylib")
    parser.add_argument("--angle-receipt", required=True, help="external ANGLE 0021 receipt")
    parser.add_argument("--gfxstream-receipt", required=True, help="external gfxstream 0021 receipt")
    parser.add_argument("--output", required=True, help="new candidate package path")
    parser.add_argument("--release-id", required=True, help="derived candidate release ID")
    parser.add_argument("--codesign-tool", default="/usr/bin/codesign", help="codesign verifier")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    try:
        result = derive(parse_args(argv))
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    except DeriveError as exc:
        print(f"derive-gpu-compose-0021-candidate-system.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
