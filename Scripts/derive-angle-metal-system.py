#!/usr/bin/env python3
"""Derive a managed Android package with the rebuilt ANGLE/Metal loader.

This command is deliberately a staging command.  It clones an already
verified managed package with APFS copy-on-write, changes the one discovered
gfxstream backend, adds a small loader marker, preserves the base provenance,
and writes a separate delta record.  It never installs the result and never
writes to the base package.

The managed package contract calls the root manifest ``system.json``.  The
manifest inventory excludes that file because the manifest contains the
inventory itself; every other regular file and symlink, including provenance,
is recorded with a size and SHA-256 digest.
"""

from __future__ import annotations

import argparse
import copy
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import uuid
from typing import Any, Iterable


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
GUEST_SCHEMA = "meomeoplayer.managed-android-guest-provenance.v1"
DELTA_SCHEMA = "meomeoplayer.angle-metal-host-delta-provenance.v1"
MARKER = {
    "schema": "meomeoplayer.angle-metal-loader.v1",
    "backend": "angle-metal",
}
MAX_INVENTORY = 100_000
REPO_ROOT = Path(__file__).resolve().parents[1]


class DeriveError(RuntimeError):
    """A user-actionable derivation or integrity error."""


def fail(message: str) -> "NoReturn":
    raise DeriveError(message)


def lexical_absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        path = (REPO_ROOT / path).resolve()
    else:
        path = path.resolve()
    if not path.is_absolute():
        fail(f"{label} is not absolute: {path}")
    return path


def lexists(path: Path) -> bool:
    return os.path.lexists(path)


def regular_file(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} must be a regular non-symlink file: {path}")


def directory(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} must be a regular non-symlink directory: {path}")


def sha256_bytes(payload: bytes) -> str:
    return hashlib.sha256(payload).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            while True:
                block = stream.read(1024 * 1024)
                if not block:
                    return digest.hexdigest()
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")


def read_json(path: Path, label: str) -> dict[str, Any]:
    regular_file(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must have a JSON object root: {path}")
    return value


def write_json(path: Path, value: dict[str, Any], mode: int = 0o644) -> None:
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    payload = (json.dumps(value, indent=2, sort_keys=True) + "\n").encode("utf-8")
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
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
        except FileNotFoundError:
            pass
        fail(f"could not write JSON {path}: {exc}")


def relative_path(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        fail(f"path is outside package root: {path}")


def ensure_internal_symlink(path: Path, root: Path) -> str:
    try:
        target = os.readlink(path)
    except OSError as exc:
        fail(f"could not read symlink {path}: {exc}")
    resolved = Path(os.path.realpath(path))
    root_real = Path(os.path.realpath(root))
    try:
        resolved.relative_to(root_real)
    except ValueError:
        fail(f"symlink escapes package root: {path} -> {target}")
    if not resolved.exists():
        fail(f"symlink target is missing: {path} -> {target}")
    return target


def inventory(root: Path) -> list[dict[str, Any]]:
    """Hash every package entry except the self-referential system.json."""

    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in [*dirs, *files]:
            path = current_path / name
            relative = relative_path(path, root)
            if relative == "system.json":
                continue
            if path.is_symlink():
                target = ensure_internal_symlink(path, root)
                target_bytes = target.encode("utf-8")
                entries.append({
                    "path": relative,
                    "kind": "symlink",
                    "size": len(target_bytes),
                    "sha256": sha256_bytes(target_bytes),
                    "target": target,
                })
            elif path.is_file():
                entries.append({
                    "path": relative,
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
    return sorted(entries, key=lambda item: item["path"])


def entry_map(entries: Iterable[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {str(entry["path"]): entry for entry in entries}


def path_record(path: Path) -> dict[str, Any]:
    """Record a build command/log without embedding mutable absolute paths."""

    try:
        display = path.relative_to(REPO_ROOT).as_posix()
    except ValueError:
        display = str(path)
    regular_file(path, "build evidence")
    return {
        "path": display,
        "sha256": sha256_file(path),
        "size": path.stat().st_size,
    }


def resolve_recorded_path(raw: str, label: str) -> Path:
    path = Path(raw).expanduser()
    if not path.is_absolute():
        path = REPO_ROOT / path
    path = path.resolve()
    if not path.exists():
        fail(f"{label} is missing: {path}")
    return path


def run_apfs_clone(base: Path, staging: Path) -> None:
    """Clone the base package without recursively copying its 4.4 GiB data."""

    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if lexists(staging):
        fail(f"private staging path unexpectedly exists: {staging}")
    command = ["/bin/cp", "-cR", str(base), str(staging)]
    try:
        completed = subprocess.run(command, check=False, text=True, capture_output=True)
    except OSError as exc:
        fail(f"could not invoke APFS clone command {' '.join(command)}: {exc}")
    if completed.returncode != 0:
        detail = (completed.stderr or completed.stdout).strip()
        fail(f"APFS clone failed ({completed.returncode}): {detail}")
    directory(staging, "APFS clone output")


def validate_base_manifest(base: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]]]:
    manifest_path = base / "system.json"
    regular_file(manifest_path, "base system manifest")
    try:
        manifest_bytes = manifest_path.read_bytes()
        manifest = json.loads(manifest_bytes)
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read base system manifest {manifest_path}: {exc}")
    if not isinstance(manifest, dict) or manifest.get("schema") != SYSTEM_SCHEMA:
        fail(f"base system manifest does not use {SYSTEM_SCHEMA}: {manifest_path}")
    if not isinstance(manifest.get("release_id"), str) or not manifest["release_id"]:
        fail("base system manifest has no release_id")
    entries = manifest.get("files")
    if not isinstance(entries, list) or not entries:
        fail("base system manifest has no files inventory")
    for entry in entries:
        if not isinstance(entry, dict) or not isinstance(entry.get("path"), str):
            fail("base system manifest contains an invalid inventory entry")
    return manifest, manifest_bytes, entries


def require_hash(value: Any, label: str) -> str:
    if not isinstance(value, str) or len(value) != 64 or any(c not in "0123456789abcdefABCDEF" for c in value):
        fail(f"{label} is not a SHA-256 digest: {value!r}")
    return value.lower()


def discover_backend(base: Path, manifest_entries: list[dict[str, Any]]) -> tuple[Path, str]:
    preferred = base / "emulator" / "lib64" / "libgfxstream_backend.dylib"
    candidates: list[Path]
    if lexists(preferred):
        candidates = [preferred]
    else:
        candidates = sorted(
            path for path in (base / "emulator").rglob("libgfxstream_backend.dylib")
            if not path.is_symlink() and path.is_file()
        )
    if len(candidates) != 1:
        fail(f"expected one libgfxstream_backend.dylib under emulator, found {len(candidates)}: {candidates}")
    backend = candidates[0]
    regular_file(backend, "base gfxstream backend")
    relative = relative_path(backend, base)
    manifest_entry = entry_map(manifest_entries).get(relative)
    if manifest_entry is None or manifest_entry.get("kind") != "regular":
        fail(f"base manifest does not inventory discovered backend: {relative}")
    actual = sha256_file(backend)
    recorded = require_hash(manifest_entry.get("sha256"), f"base backend inventory {relative}")
    if actual != recorded:
        fail(f"base backend hash differs from manifest for {relative}: {actual} != {recorded}")
    return backend, relative


def load_gpu_provenance(path: Path) -> tuple[dict[str, Any], dict[str, Any]]:
    gpu = read_json(path, "GPU fix provenance")
    if gpu.get("schema") != "meomeoplayer.gpu-fix-provenance.v1":
        fail(f"unexpected GPU fix provenance schema: {gpu.get('schema')!r}")
    artifacts = gpu.get("artifacts")
    if not isinstance(artifacts, dict):
        fail("GPU fix provenance is missing artifacts")
    return gpu, artifacts


def deterministic_utc_timestamp(value: Any) -> str:
    """Normalize the recorded build timestamp without using wall-clock time."""

    if not isinstance(value, str) or not value:
        fail("GPU fix provenance is missing recorded_at")
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as exc:
        fail(f"GPU fix provenance recorded_at is not ISO-8601: {value!r} ({exc})")
    if parsed.tzinfo is None:
        fail("GPU fix provenance recorded_at must include a timezone")
    return parsed.astimezone(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def relative_or_absolute_recorded(path: Path) -> str:
    try:
        return path.relative_to(REPO_ROOT).as_posix()
    except ValueError:
        return str(path)


def make_command_evidence(gpu: dict[str, Any]) -> dict[str, Any]:
    build = gpu.get("build")
    if not isinstance(build, dict):
        fail("GPU fix provenance is missing build evidence")
    keys = (
        "dry_run_log",
        "compile_command",
        "compile_log",
        "archive_command",
        "archive_log",
        "link_command",
        "link_log",
    )
    result: dict[str, Any] = {}
    for key in keys:
        raw = build.get(key)
        if not isinstance(raw, str):
            fail(f"GPU fix provenance is missing build evidence path {key}")
        result[key] = path_record(resolve_recorded_path(raw, f"GPU build evidence {key}"))
    result["dry_run_command"] = build.get("dry_run_command")
    result["requested_target"] = build.get("requested_target")
    result["requested_jobs"] = build.get("requested_jobs")
    result["dry_run_planned_steps"] = build.get("dry_run_planned_steps")
    result["dry_run_note"] = build.get("dry_run_note")
    return result


def validate_patch_chain(gpu: dict[str, Any], latest_patch: dict[str, Any]) -> list[dict[str, Any]]:
    """Verify every patch represented by a combined GPU-fix provenance file."""

    raw_chain = gpu.get("patches")
    if raw_chain is None:
        raw_chain = [latest_patch]
    if not isinstance(raw_chain, list) or not raw_chain:
        fail("GPU fix provenance patches must be a non-empty list")
    chain: list[dict[str, Any]] = []
    for index, raw in enumerate(raw_chain):
        if not isinstance(raw, dict) or not isinstance(raw.get("path"), str):
            fail(f"GPU fix provenance patch chain entry {index} is missing path")
        patch_path = resolve_recorded_path(raw["path"], f"GPU fix patch chain entry {index}")
        actual = sha256_file(patch_path)
        expected = require_hash(raw.get("sha256"), f"GPU fix patch chain entry {index} digest")
        if actual != expected:
            fail(f"GPU fix patch chain entry {index} does not match recorded digest")
        normalized = copy.deepcopy(raw)
        normalized["sha256"] = actual
        chain.append(normalized)
    return chain


def update_host_provenance(
    path: Path,
    delta_path: str,
    delta_sha256: str | None,
    release_id: str,
    base_release_id: str,
    backend_path: str,
    base_backend_sha256: str,
    derived_backend_sha256: str,
    marker_path: str,
    marker_sha256: str,
    base_manifest_sha256: str,
) -> str:
    host = read_json(path, "base host provenance")
    if host.get("schema") != HOST_SCHEMA:
        fail(f"base host provenance has unexpected schema: {path}")
    # Keep every original base field and value intact.  This is an additive
    # reference to the delta layer; archive/engine/receipt digests remain the
    # base archive's evidence and are never overwritten with derived values.
    layer = {
        "schema": "meomeoplayer.managed-android-host-delta-reference.v1",
        "release_id": release_id,
        "base_release_id": base_release_id,
        "delta_provenance_path": delta_path,
        "base_manifest_sha256": base_manifest_sha256,
        "base_backend_path": backend_path,
        "base_backend_sha256": base_backend_sha256,
        "derived_backend_path": backend_path,
        "derived_backend_sha256": derived_backend_sha256,
        "angle_metal_marker_path": marker_path,
        "angle_metal_marker_sha256": marker_sha256,
        "base_archive_preserved": True,
        "base_receipts_preserved": True,
    }
    # A digest of the delta cannot be embedded in both files without a hash
    # cycle.  The final delta records the derived host-provenance digest; the
    # host layer therefore keeps the immutable path pointer and inventory,
    # while system.json binds the host file itself by digest.
    if delta_sha256 is not None:
        layer["delta_provenance_sha256"] = delta_sha256
    host["derived_host_layer"] = layer
    write_json(path, host)
    return sha256_file(path)


def verify_common_paths(
    base_entries: list[dict[str, Any]],
    derived_entries: list[dict[str, Any]],
    allowed_changed: set[str],
    allowed_added: set[str],
) -> None:
    base_map = entry_map(base_entries)
    derived_map = entry_map(derived_entries)
    base_paths = set(base_map)
    derived_paths = set(derived_map)
    missing = sorted(base_paths - derived_paths)
    if missing:
        fail(f"derived package lost base inventory entries: {missing[:5]}")
    unexpected = sorted(derived_paths - base_paths - allowed_added)
    if unexpected:
        fail(f"derived package contains unexpected new entries: {unexpected[:5]}")
    for path in sorted(base_paths):
        if path in allowed_changed:
            continue
        if derived_map[path] != base_map[path]:
            fail(f"derived package changed an unapproved base entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = lexical_absolute(args.base_system, "base managed system")
    staged_backend = lexical_absolute(args.staged_backend, "staged gfxstream backend")
    output = lexical_absolute(args.output, "derived package output")
    gpu_provenance_path = lexical_absolute(args.gpu_provenance, "GPU fix provenance")
    directory(base, "base managed system")
    regular_file(staged_backend, "staged gfxstream backend")
    if base == output or base in output.parents or output in base.parents:
        fail("derived output must not overlap the canonical base package")
    if lexists(output):
        fail(f"derived output already exists; staging is create-only: {output}")
    if output.name.startswith("."):
        fail("derived output must have a visible package name")

    base_manifest, base_manifest_bytes, base_entries = validate_base_manifest(base)
    base_manifest_sha256 = sha256_bytes(base_manifest_bytes)
    base_release_id = str(base_manifest["release_id"])
    base_host_record = base_manifest.get("host_source_provenance")
    base_guest_record = base_manifest.get("guest_source_provenance")
    if not isinstance(base_host_record, dict) or not isinstance(base_guest_record, dict):
        fail("base manifest is missing host or guest provenance record")
    base_host_rel = str(base_host_record.get("path"))
    base_guest_rel = str(base_guest_record.get("path"))
    base_host_path = base / base_host_rel
    base_guest_path = base / base_guest_rel
    regular_file(base_host_path, "base host provenance")
    regular_file(base_guest_path, "base guest provenance")
    base_host_sha256 = sha256_file(base_host_path)
    base_guest_sha256 = sha256_file(base_guest_path)
    if base_host_sha256 != require_hash(base_host_record.get("sha256"), "base host provenance digest"):
        fail("base host provenance digest does not match system.json")
    if base_guest_sha256 != require_hash(base_guest_record.get("sha256"), "base guest provenance digest"):
        fail("base guest provenance digest does not match system.json")
    guest = read_json(base_guest_path, "base guest provenance")
    if guest.get("schema") != GUEST_SCHEMA:
        fail(f"base guest provenance has unexpected schema: {base_guest_path}")
    host = read_json(base_host_path, "base host provenance")
    if host.get("schema") != HOST_SCHEMA:
        fail(f"base host provenance has unexpected schema: {base_host_path}")
    backend, backend_rel = discover_backend(base, base_entries)
    base_backend_sha256 = sha256_file(backend)
    staged_backend_sha256 = sha256_file(staged_backend)

    gpu, gpu_artifacts = load_gpu_provenance(gpu_provenance_path)
    recorded_at_utc = deterministic_utc_timestamp(gpu.get("recorded_at"))
    recorded_staged = require_hash(gpu_artifacts.get("staged_backend_sha256"), "staged backend provenance digest")
    if staged_backend_sha256 != recorded_staged:
        fail(f"staged backend differs from GPU provenance: {staged_backend_sha256} != {recorded_staged}")
    source_root_raw = gpu.get("source_root")
    source_file_raw = gpu.get("source_file")
    if not isinstance(source_root_raw, str) or not isinstance(source_file_raw, str):
        fail("GPU provenance is missing source root/file")
    source_file = lexical_absolute(Path(source_root_raw) / source_file_raw, "patched gfxstream source file")
    regular_file(source_file, "patched gfxstream source file")
    source_after = sha256_file(source_file)
    if source_after != require_hash(gpu.get("source_file_sha256_after"), "patched source after digest"):
        fail("patched gfxstream source does not match recorded after digest")
    patch_info = gpu.get("patch")
    if not isinstance(patch_info, dict) or not isinstance(patch_info.get("path"), str):
        fail("GPU provenance is missing patch path")
    patch_path = resolve_recorded_path(patch_info["path"], "gfxstream patch")
    patch_sha256 = sha256_file(patch_path)
    if patch_sha256 != require_hash(patch_info.get("sha256"), "gfxstream patch digest"):
        fail("gfxstream patch does not match GPU provenance")
    patch_chain = validate_patch_chain(gpu, patch_info)
    command_evidence = make_command_evidence(gpu)

    output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    run_apfs_clone(base, staging)
    published = False
    try:
        derived_backend = staging / backend_rel
        regular_file(derived_backend, "cloned gfxstream backend")
        if sha256_file(derived_backend) != base_backend_sha256:
            fail("APFS clone changed the backend before the derived replacement")
        shutil.copy2(staged_backend, derived_backend)
        if sha256_file(derived_backend) != staged_backend_sha256:
            fail("derived backend copy does not match staged backend")

        marker_rel = "emulator/lib64/meomeo-angle-metal.json"
        marker_path = staging / marker_rel
        if lexists(marker_path):
            fail(f"base package already contains the reserved ANGLE/Metal marker: {marker_rel}")
        write_json(marker_path, MARKER)
        marker_sha256 = sha256_file(marker_path)

        delta_rel = "provenance/host/angle-metal-delta-provenance.json"
        delta_path = staging / delta_rel
        if lexists(delta_path):
            fail(f"base package already contains the reserved delta provenance path: {delta_rel}")

        receipt_rel = str(host.get("engine_receipt_path", ""))
        receipt_path = staging / receipt_rel if receipt_rel else None
        receipt: dict[str, Any] = {}
        receipt_sha256: str | None = None
        if receipt_path is not None and receipt_path.exists():
            receipt = read_json(receipt_path, "base engine receipt")
            receipt_sha256 = sha256_file(receipt_path)
        archive_sha256 = require_hash(host.get("archive_sha256"), "base archive digest")
        if receipt and isinstance(receipt.get("archive_sha256"), str):
            if require_hash(receipt["archive_sha256"], "engine receipt archive digest") != archive_sha256:
                fail("base host provenance and engine receipt disagree on archive digest")

        recorded_gpu_rel = relative_or_absolute_recorded(gpu_provenance_path)
        delta = {
            "schema": DELTA_SCHEMA,
            "release_id": str(args.release_id),
            "base_release_id": base_release_id,
            "recorded_at_utc": recorded_at_utc,
            "recorded_at_source": "gpu_fix_provenance.recorded_at",
            "clone": {
                "method": "cp -cR (APFS copy-on-write clone)",
                "base_system_path": str(base),
                "base_manifest_sha256": base_manifest_sha256,
                "base_guest_unchanged": True,
            },
            "base_archive_lineage": {
                "archive_sha256": archive_sha256,
                "archive_filename": receipt.get("archive_filename"),
                "archive_root": receipt.get("archive_root"),
                "engine_relative_path": host.get("engine_path"),
                "engine_sha256": require_hash(host.get("engine_sha256"), "base engine digest"),
                "receipt_path": receipt_rel,
                "receipt_sha256": receipt_sha256,
                "host_provenance_path": base_host_rel,
                "host_provenance_sha256": base_host_sha256,
                "guest_provenance_path": base_guest_rel,
                "guest_provenance_sha256": base_guest_sha256,
                "base_manifest_path": "system.json",
                "base_manifest_sha256": base_manifest_sha256,
            },
            "backend_delta": {
                "path": backend_rel,
                "base_sha256": base_backend_sha256,
                "staged_sha256": staged_backend_sha256,
                "derived_sha256": sha256_file(derived_backend),
                "staged_backend_path": str(staged_backend),
            },
            "angle_metal_marker": {
                "path": marker_rel,
                "schema": MARKER["schema"],
                "backend": MARKER["backend"],
                "sha256": marker_sha256,
            },
            "source_delta": {
                "project": gpu.get("source_project"),
                "revision": gpu.get("source_project_revision"),
                "source_root": source_root_raw,
                "source_file": source_file_raw,
                "source_file_sha256_before": require_hash(gpu.get("source_file_sha256_before"), "source before digest"),
                "source_file_sha256_after": source_after,
                "patch_path": patch_info["path"],
                "patch_sha256": patch_sha256,
                "patch_chain": patch_chain,
            },
            "build_evidence": {
                "gpu_fix_provenance_path": recorded_gpu_rel,
                "gpu_fix_provenance_sha256": sha256_file(gpu_provenance_path),
                "rebuilt_backend_path": gpu_artifacts.get("rebuilt_backend_path"),
                "rebuilt_backend_sha256": require_hash(gpu_artifacts.get("rebuilt_backend_sha256"), "rebuilt backend digest"),
                "compiler_commands_and_logs": command_evidence,
            },
            "derived_host_provenance": {
                "path": base_host_rel,
                "delta_path": delta_rel,
                "manifest_host_source_provenance_digest": None,
            },
            "changed_paths": [
                backend_rel,
                marker_rel,
                delta_rel,
                base_host_rel,
                "system.json",
            ],
            "policy": {
                "canonical_system_mutated": False,
                "canonical_receipts_mutated": False,
                "base_archive_falsified": False,
                "guest_files_changed": False,
                "software_rendering_fallback_added": False,
                "installation_performed": False,
            },
        }
        write_json(delta_path, delta)
        derived_host_sha256 = update_host_provenance(
            staging / base_host_rel,
            delta_rel,
            None,
            str(args.release_id),
            base_release_id,
            backend_rel,
            base_backend_sha256,
            staged_backend_sha256,
            marker_rel,
            marker_sha256,
            base_manifest_sha256,
        )
        # The host wrapper is part of the manifest inventory.  Its digest is
        # deliberately written into the manifest and retained as an
        # observable host-source-provenance digest; it is not put back into
        # the delta because that would create a hash cycle through the host
        # wrapper's delta pointer.  The final delta file records the derived
        # host digest after this update; the host layer keeps a path-only
        # pointer so the two provenance files do not form a hash cycle.
        delta["derived_host_provenance"]["manifest_host_source_provenance_digest"] = derived_host_sha256
        write_json(delta_path, delta)
        delta_sha256 = sha256_file(delta_path)

        derived_entries = inventory(staging)
        verify_common_paths(
            base_entries,
            derived_entries,
            allowed_changed={backend_rel, base_host_rel},
            allowed_added={marker_rel, delta_rel},
        )
        derived_map = entry_map(derived_entries)
        guest_derived_sha256 = sha256_file(staging / base_guest_rel)
        if guest_derived_sha256 != base_guest_sha256:
            fail("guest provenance changed in derived package")
        if derived_map[base_guest_rel]["sha256"] != base_guest_sha256:
            fail("derived inventory does not preserve guest provenance digest")

        manifest = copy.deepcopy(base_manifest)
        manifest["release_id"] = str(args.release_id)
        manifest["host_source_provenance"] = {
            "path": base_host_rel,
            "sha256": derived_host_sha256,
        }
        # Keep the base guest record byte-for-byte and value-for-value.
        manifest["guest_source_provenance"] = copy.deepcopy(base_guest_record)
        manifest["files"] = derived_entries
        write_json(staging / "system.json", manifest)
        manifest_sha256 = sha256_file(staging / "system.json")
        if (staging / "system.json").stat().st_size > 4 * 1024 * 1024:
            fail("derived system.json exceeds the managed loader's 4 MiB limit")

        # Verify the inventory after writing the manifest (the manifest itself
        # is excluded by contract), and verify the new host/guest references.
        final_entries = inventory(staging)
        if final_entries != derived_entries:
            fail("package inventory changed while writing system.json")
        if sha256_file(staging / base_host_rel) != derived_host_sha256:
            fail("derived host provenance digest changed after manifest write")
        if sha256_file(staging / base_guest_rel) != base_guest_sha256:
            fail("derived guest provenance digest changed after manifest write")
        if manifest["host_source_provenance"]["sha256"] != derived_host_sha256:
            fail("system.json host provenance digest is not the derived host digest")
        if manifest["guest_source_provenance"] != base_guest_record:
            fail("system.json guest provenance record changed")

        if lexists(output):
            fail(f"derived output appeared during staging; refusing to replace it: {output}")
        os.replace(staging, output)
        published = True
        return {
            "status": "staged",
            "package": str(output),
            "release_id": str(args.release_id),
            "manifest": str(output / "system.json"),
            "manifest_sha256": manifest_sha256,
            "base_manifest_sha256": base_manifest_sha256,
            "backend_path": backend_rel,
            "backend_sha256": staged_backend_sha256,
            "marker": str(output / marker_rel),
            "marker_sha256": marker_sha256,
            "delta_provenance": str(output / delta_rel),
            "delta_provenance_sha256": delta_sha256,
            "host_provenance": str(output / base_host_rel),
            "host_provenance_sha256": derived_host_sha256,
            "guest_provenance_sha256": base_guest_sha256,
            "inventory_entries": len(final_entries),
            "base_guest_unchanged": True,
            "canonical_mutated": False,
            "installation_performed": False,
        }
    finally:
        if not published and lexists(staging):
            shutil.rmtree(staging)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", required=True, help="canonical managed system to clone")
    parser.add_argument("--staged-backend", required=True, help="rebuilt libgfxstream_backend.dylib")
    parser.add_argument("--output", required=True, help="new package path under the staging workspace")
    parser.add_argument("--gpu-provenance", default=str(REPO_ROOT / "output/gpu-fix/provenance.json"), help="GPU fix provenance JSON")
    parser.add_argument("--release-id", default="remote-b83-angle-metal1", help="derived release ID")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    try:
        args = parse_args(argv)
        result = derive(args)
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    except DeriveError as exc:
        print(f"derive-angle-metal-system.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
