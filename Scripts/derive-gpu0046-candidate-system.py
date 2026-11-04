#!/usr/bin/env python3
"""Derive a host-only GPU0046 candidate from the installed GPU0045 base system.

GPU0046 is deliberately a successor of the *current managed package*, rather
than a new guest composition.  The deriver uses an APFS copy-on-write clone,
replaces only the supplied cached gfxstream backend, and records a typed
  receipt and delta.  Android images, guest provenance, the existing GPU0045
  lineage, and instance userdata are outside this operation.  The GPU0045
  receipt and delta remain byte-for-byte preserved.

The external build worker supplies two inputs:

``--backend``
    The actual non-symlink ``libgfxstream_backend.dylib`` produced by the
    frozen build.

``--build-receipt``
    A candidate-only build receipt.  Its ``link`` record is checked against
    the actual backend bytes, and its build/dependency/verification evidence
    is copied into the package without being rewritten.

This command is create-only.  It never mutates the canonical package and it
never starts the VM, ADB, or a GUI.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import uuid
from typing import Any, Iterable, NoReturn


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
RECEIPT_SCHEMA = "meomeoplayer.android-engine.gpu0046-candidate-build.v1"
DELTA_SCHEMA = "meomeoplayer.android-engine.gpu0046-candidate-system-delta.v1"
HOST_LAYER_SCHEMA = "meomeoplayer.managed-android-host-gpu0046-candidate-reference.v1"
BACKEND_RELATIVE = "emulator/lib64/libgfxstream_backend.dylib"
HOST_RELATIVE = "provenance/host/managed-host-provenance.json"
RECEIPT_RELATIVE = "provenance/host/new0046-empty-invalidation-candidate-receipt.json"
DELTA_RELATIVE = "provenance/host/new0046-empty-invalidation-candidate-delta.json"
GPU0043_LAYER_KEY = "derived_gpu_model_0043_layer"
GPU0045_LAYER_KEY = "derived_gpu_model_0045_layer"
GPU0046_LAYER_KEY = "derived_gpu_model_0046_layer"
GPU0045_RECEIPT_RELATIVE = "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json"
GPU0045_DELTA_RELATIVE = "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json"
GPU0045_LAYER_SCHEMA = "meomeoplayer.managed-android-host-gpu0045-candidate-reference.v1"
GPU0043_RECEIPT_RELATIVE = "provenance/host/new0043-gpu-model-candidate-receipt.json"
GPU0043_DELTA_RELATIVE = "provenance/host/new0043-gpu-model-candidate-delta.json"
GPU0043_MARKER_RELATIVE = "emulator/lib64/meomeo-gpu-model.json"
GPU0043_SCOPE_RELATIVE = "emulator/lib64/meomeo-gpu-model-scope.json"
GPU0043_MARKER_PATHS = (GPU0043_MARKER_RELATIVE, GPU0043_SCOPE_RELATIVE)
IMAGE_RELATIVE = "system-images/android-36/meomeo/arm64-v8a"
HEX64 = set("0123456789abcdefABCDEF")


class DeriveError(RuntimeError):
    """A candidate package or provenance contract failure."""


def fail(message: str) -> NoReturn:
    raise DeriveError(message)


def absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be absolute: {path}")
    spelling = os.fspath(path)
    if "\x00" in spelling or "\\" in spelling:
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(spelling))


def reject_symlink_ancestors(path: Path, label: str) -> None:
    current = path.parent
    while True:
        # macOS exposes /tmp and /var/tmp as conventional aliases.  They do
        # not represent a package-controlled parent; reject everything below
        # them that is actually a symlink.
        if current not in {Path("/tmp"), Path("/var"), Path("/var/tmp")} and current.is_symlink():
            fail(f"{label} has a symlinked ancestor: {current}")
        parent = current.parent
        if parent == current:
            return
        current = parent


def directory(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} must be a non-symlink directory: {path}")
    return path


def regular(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} must be a non-symlink regular file: {path}")
    return path


def sha256_file(path: Path, label: str = "file") -> str:
    regular(path, label)
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {label} {path}: {exc}")
    return digest.hexdigest()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_hash(value: Any, label: str) -> str:
    if not isinstance(value, str) or len(value) != 64 or any(char not in HEX64 for char in value):
        fail(f"{label} is not a SHA-256 digest")
    return value.lower()


def read_json(path: Path, label: str) -> dict[str, Any]:
    regular(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object")
    return value


def marker_without_library_sha(marker: dict[str, Any], label: str) -> dict[str, Any]:
    """Return marker content with only the backend binding removed.

    GPU0043 markers are part of the guest identity contract.  GPU0046 may
    rebind their library digest to the replaced host backend, but every other
    marker field must remain identical.  The copy keeps this comparison
    explicit and prevents a profile or scope field from being silently
    changed while deriving a host-only candidate.
    """
    result = copy.deepcopy(marker)
    library = result.get("library")
    if not isinstance(library, dict) or not isinstance(library.get("path"), str):
        fail(f"{label} has no valid library object")
    if not isinstance(library.get("sha256"), str):
        fail(f"{label}.library.sha256 is missing")
    library.pop("sha256", None)
    return result


def update_gpu0043_marker_binding(
    base_root: Path,
    candidate_root: Path,
    relative_path: str,
    base_backend_sha: str,
    candidate_backend_sha: str,
) -> tuple[str, str]:
    """Rebind one existing GPU0043 marker to the candidate backend.

    The cloned marker must match the base marker in every field before the
    single permitted `library.sha256` change is applied.  Return the old and
    new marker file digests for provenance.
    """
    base_path = base_root / relative_path
    candidate_path = candidate_root / relative_path
    base_marker = read_json(base_path, f"base GPU0043 marker {relative_path}")
    candidate_marker = read_json(candidate_path, f"cloned GPU0043 marker {relative_path}")
    if marker_without_library_sha(base_marker, f"base GPU0043 marker {relative_path}") != marker_without_library_sha(
        candidate_marker,
        f"cloned GPU0043 marker {relative_path}",
    ):
        fail(f"GPU0046 clone changed non-binding fields in {relative_path}")
    base_library = base_marker["library"]
    candidate_library = candidate_marker["library"]
    if base_library.get("sha256", "").casefold() != base_backend_sha.casefold():
        fail(f"base GPU0043 marker {relative_path} is not bound to the base backend")
    if candidate_library.get("sha256", "").casefold() != base_backend_sha.casefold():
        fail(f"cloned GPU0043 marker {relative_path} is not bound to the base backend")
    candidate_library["sha256"] = candidate_backend_sha
    write_json(candidate_path, candidate_marker)
    return sha256_file(base_path, f"base GPU0043 marker {relative_path}"), sha256_file(
        candidate_path,
        f"candidate GPU0043 marker {relative_path}",
    )


def validate_marker_binding_update(
    base_root: Path,
    candidate_root: Path,
    relative_path: str,
    base_marker_sha: str,
    candidate_marker_sha: str,
    candidate_backend_sha: str,
) -> None:
    """Verify the inventory-visible marker update is exactly one SHA field."""
    base_marker = read_json(base_root / relative_path, f"base GPU0043 marker {relative_path}")
    candidate_marker = read_json(candidate_root / relative_path, f"candidate GPU0043 marker {relative_path}")
    if sha256_file(base_root / relative_path, f"base GPU0043 marker {relative_path}") != base_marker_sha:
        fail(f"base marker hash drifted for {relative_path}")
    if sha256_file(candidate_root / relative_path, f"candidate GPU0043 marker {relative_path}") != candidate_marker_sha:
        fail(f"candidate marker hash drifted for {relative_path}")
    if marker_without_library_sha(base_marker, f"base GPU0043 marker {relative_path}") != marker_without_library_sha(
        candidate_marker,
        f"candidate GPU0043 marker {relative_path}",
    ):
        fail(f"GPU0046 changed non-binding fields in {relative_path}")
    candidate_library = candidate_marker.get("library")
    if not isinstance(candidate_library, dict) or candidate_library.get("sha256", "").casefold() != candidate_backend_sha.casefold():
        fail(f"candidate GPU0043 marker {relative_path} is not bound to GPU0046 backend")


def write_json(path: Path, value: dict[str, Any], *, create_only: bool = False) -> None:
    if create_only:
        reject_symlink_ancestors(path, "create-only JSON output")
        if os.path.lexists(path):
            fail(f"refusing to overwrite existing file: {path}")
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    try:
        temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    except OSError as exc:
        try:
            temporary.unlink()
        except OSError:
            pass
        fail(f"could not write JSON {path}: {exc}")


def safe_relative(value: Any, label: str) -> str:
    if (
        not isinstance(value, str)
        or not value
        or value.startswith(("/", "~"))
        or "\\" in value
        or "\x00" in value
        or value.endswith("/")
        or any(part in {"", ".", ".."} for part in value.split("/"))
    ):
        fail(f"{label} is not a safe relative package path")
    return value


def internal_symlink_target(path: Path, root: Path) -> str:
    try:
        target = os.readlink(path)
        resolved = path.resolve(strict=True)
    except OSError as exc:
        fail(f"could not resolve package symlink {path}: {exc}")
    try:
        resolved.relative_to(root.resolve())
    except ValueError:
        fail(f"package symlink escapes the root: {path} -> {target}")
    return target


def relative(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        fail(f"package path escapes root: {path}")


def inventory(root: Path) -> list[dict[str, Any]]:
    directory(root, "managed package")
    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in [*dirs, *files]:
            path = current_path / name
            path_relative = relative(path, root)
            if path_relative == "system.json":
                continue
            if path.is_symlink():
                target = internal_symlink_target(path, root)
                payload = target.encode("utf-8")
                entries.append({
                    "path": path_relative,
                    "kind": "symlink",
                    "size": len(payload),
                    "sha256": sha256_bytes(payload),
                    "target": target,
                })
            elif path.is_file():
                entries.append({
                    "path": path_relative,
                    "kind": "regular",
                    "size": path.stat().st_size,
                    "sha256": sha256_file(path),
                    "target": None,
                })
            elif path.is_dir():
                continue
            else:
                fail(f"package contains an unsupported special file: {path}")
    return sorted(entries, key=lambda entry: entry["path"])


def canonical_inventory(entries: Iterable[dict[str, Any]], label: str) -> list[dict[str, Any]]:
    result: list[dict[str, Any]] = []
    for index, raw in enumerate(entries):
        if not isinstance(raw, dict):
            fail(f"{label}[{index}] is not an inventory object")
        entry = dict(raw)
        if entry.get("kind") == "regular":
            if entry.get("target") is not None:
                fail(f"{label}[{index}] regular entry has an unexpected target")
            entry["target"] = None
        elif entry.get("kind") == "symlink":
            if not isinstance(entry.get("target"), str) or not entry["target"]:
                fail(f"{label}[{index}] symlink target is invalid")
        else:
            fail(f"{label}[{index}] has an unknown kind")
        result.append(entry)
    return result


def entry_map(entries: Iterable[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {str(entry["path"]): entry for entry in entries}


def validate_manifest(root: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]]]:
    manifest_path = root / "system.json"
    regular(manifest_path, "managed system manifest")
    try:
        raw = manifest_path.read_bytes()
        manifest = json.loads(raw)
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read managed system manifest: {exc}")
    if not isinstance(manifest, dict) or manifest.get("schema") != SYSTEM_SCHEMA:
        fail(f"managed system manifest does not use {SYSTEM_SCHEMA}")
    entries = manifest.get("files")
    if not isinstance(entries, list) or not entries:
        fail("managed system manifest has no files inventory")
    actual = inventory(root)
    if canonical_inventory(actual, "reconstructed inventory") != canonical_inventory(entries, "system.json files"):
        fail("managed system inventory does not match system.json")
    return manifest, raw, entries


def package_file(root: Path, entries: dict[str, dict[str, Any]], path: str, label: str) -> Path:
    safe_relative(path, f"{label} path")
    entry = entries.get(path)
    if not isinstance(entry, dict) or entry.get("kind") != "regular":
        fail(f"{label} is not a regular inventory file")
    file_path = regular(root / path, label)
    if file_path.stat().st_size != entry.get("size"):
        fail(f"{label} size does not match inventory")
    if sha256_file(file_path, label) != require_hash(entry.get("sha256"), f"{label} inventory"):
        fail(f"{label} hash does not match inventory")
    return file_path


def require_string(obj: dict[str, Any], key: str, label: str, *, expected: str | None = None) -> str:
    value = obj.get(key)
    if not isinstance(value, str) or not value:
        fail(f"{label}.{key} must be a non-empty string")
    if expected is not None and value.casefold() != expected.casefold():
        fail(f"{label}.{key} must equal {expected}")
    return value


def require_bool(obj: dict[str, Any], key: str, label: str, expected: bool) -> None:
    if obj.get(key) is not expected:
        fail(f"{label}.{key} must equal {expected}")


def validate_gpu0045_lineage(
    root: Path,
    manifest: dict[str, Any],
    entries: list[dict[str, Any]],
    host: dict[str, Any],
    backend_sha: str,
) -> dict[str, Any]:
    layer = host.get(GPU0045_LAYER_KEY)
    if not isinstance(layer, dict):
        fail("base package has no GPU0045 host lineage")
    require_string(layer, "schema", "base GPU0045 layer", expected=GPU0045_LAYER_SCHEMA)
    require_string(layer, "base_manifest_sha256", "base GPU0045 layer")
    require_string(layer, "base_host_provenance_sha256", "base GPU0045 layer")
    require_string(layer, "base_backend_path", "base GPU0045 layer", expected=BACKEND_RELATIVE)
    require_string(layer, "derived_backend_path", "base GPU0045 layer", expected=BACKEND_RELATIVE)
    require_string(layer, "derived_backend_sha256", "base GPU0045 layer", expected=backend_sha)
    for key in ("guest_preserved", "host_gpu_required", "qa_only"):
        require_bool(layer, key, "base GPU0045 layer", True)
    for key in ("software_rendering_fallback", "runtime_verified", "installation_performed", "runtime_launch", "production_rollout_accepted"):
        require_bool(layer, key, "base GPU0045 layer", False)

    mapping = entry_map(entries)
    for path in (GPU0045_RECEIPT_RELATIVE, GPU0045_DELTA_RELATIVE, GPU0043_MARKER_RELATIVE, GPU0043_SCOPE_RELATIVE):
        package_file(root, mapping, path, f"GPU0045 lineage {path}")
    marker = read_json(root / GPU0043_MARKER_RELATIVE, "GPU0045 model marker")
    marker_library = marker.get("library")
    if not isinstance(marker_library, dict) or marker_library.get("sha256", "").casefold() != backend_sha.casefold():
        fail("GPU0045 model marker is not bound to the current backend")
    scope = read_json(root / GPU0043_SCOPE_RELATIVE, "GPU0045 scope marker")
    scope_library = scope.get("library")
    if not isinstance(scope_library, dict) or scope_library.get("sha256", "").casefold() != backend_sha.casefold():
        fail("GPU0045 scope marker is not bound to the current backend")
    return {
        "layer_key": GPU0045_LAYER_KEY,
        "release_id": require_string(layer, "release_id", "base GPU0045 layer"),
        "base_release_id": require_string(layer, "base_release_id", "base GPU0045 layer"),
        "derived_backend_sha256": backend_sha,
        "receipt_path": require_string(layer, "candidate_receipt_path", "base GPU0045 layer", expected=GPU0045_RECEIPT_RELATIVE),
        "delta_path": require_string(layer, "delta_provenance_path", "base GPU0045 layer", expected=GPU0045_DELTA_RELATIVE),
        "marker_path": GPU0043_MARKER_RELATIVE,
        "marker_sha256": mapping[GPU0043_MARKER_RELATIVE]["sha256"],
        "scope_path": GPU0043_SCOPE_RELATIVE,
        "scope_sha256": mapping[GPU0043_SCOPE_RELATIVE]["sha256"],
    }


def validate_base(root: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]], dict[str, Any], str, str, dict[str, Any]]:
    manifest, raw, entries = validate_manifest(root)
    mapping = entry_map(entries)
    if not isinstance(manifest.get("release_id"), str) or not manifest["release_id"]:
        fail("base package has no release_id")
    host_record = manifest.get("host_source_provenance")
    if not isinstance(host_record, dict) or host_record.get("path") != HOST_RELATIVE:
        fail("base package does not bind managed host provenance")
    host_path = package_file(root, mapping, HOST_RELATIVE, "base host provenance")
    host = read_json(host_path, "base host provenance")
    if host.get("schema") != HOST_SCHEMA:
        fail(f"base host provenance does not use {HOST_SCHEMA}")
    host_sha = sha256_file(host_path, "base host provenance")
    if host_sha != require_hash(host_record.get("sha256"), "base host provenance manifest hash"):
        fail("base host provenance hash drifted")
    backend_path = package_file(root, mapping, BACKEND_RELATIVE, "base gfxstream backend")
    backend_sha = sha256_file(backend_path, "base gfxstream backend")
    if backend_sha != require_hash(mapping[BACKEND_RELATIVE].get("sha256"), "base backend inventory"):
        fail("base backend inventory hash drifted")
    lineage = validate_gpu0045_lineage(root, manifest, entries, host, backend_sha)
    if GPU0046_LAYER_KEY in host:
        fail("base package already contains a GPU0046 host layer")
    # Keep the actual image and guest provenance anchored.  These are not
    # replaced by this host-only deriver, but their presence is an explicit
    # precondition for preserving the current Android system.
    directory(root / IMAGE_RELATIVE, "base Android image")
    guest_record = manifest.get("guest_source_provenance")
    if not isinstance(guest_record, dict):
        fail("base package has no guest provenance record")
    guest_path = safe_relative(guest_record.get("path"), "base guest provenance path")
    guest_file = package_file(root, mapping, guest_path, "base guest provenance")
    guest_sha = sha256_file(guest_file, "base guest provenance")
    if guest_sha != require_hash(guest_record.get("sha256"), "base guest provenance manifest hash"):
        fail("base guest provenance hash drifted")
    return manifest, raw, entries, host, host_sha, backend_sha, lineage


def validate_build_receipt(path: Path, backend_path: Path, base_backend_sha: str) -> tuple[dict[str, Any], str, int]:
    receipt = read_json(path, "GPU0046 build receipt")
    require_string(receipt, "schema", "GPU0046 receipt", expected=RECEIPT_SCHEMA)
    require_string(receipt, "candidate", "GPU0046 receipt", expected="GPU0046")
    require_string(receipt, "status", "GPU0046 receipt", expected="built_candidate_external_incremental")
    require_string(receipt, "scope_status", "GPU0046 receipt", expected="candidate_only_not_installed")
    for key in (
        "installed", "installation_performed", "runtime_launch", "vm_modified",
        "adb_performed", "gui_performed", "production_rollout_accepted",
        "software_rendering_fallback",
    ):
        if key in receipt:
            require_bool(receipt, key, "GPU0046 receipt", False)
    fingerprint = require_hash(receipt.get("input_fingerprint_sha256"), "GPU0046 receipt.input_fingerprint_sha256")

    baseline = receipt.get("baseline")
    if not isinstance(baseline, dict):
        # The worker may use the older descriptive field name, but the
        # backend binding remains mandatory.
        baseline = receipt.get("baseline_backend")
    if not isinstance(baseline, dict):
        fail("GPU0046 receipt has no baseline backend binding")
    require_string(baseline, "backend_sha256", "GPU0046 receipt baseline", expected=base_backend_sha)

    link = receipt.get("link")
    if not isinstance(link, dict):
        fail("GPU0046 receipt has no link record")
    require_string(link, "status", "GPU0046 receipt link", expected="verified")
    link_path = absolute(require_string(link, "path", "GPU0046 receipt link"), "GPU0046 receipt link path")
    if link_path != backend_path:
        fail("GPU0046 receipt link.path does not equal --backend")
    actual_sha = sha256_file(backend_path, "GPU0046 candidate backend")
    require_string(link, "sha256", "GPU0046 receipt link", expected=actual_sha)
    if link.get("size_bytes") != backend_path.stat().st_size:
        fail("GPU0046 receipt link.size_bytes does not match the backend")
    if actual_sha == base_backend_sha:
        fail("GPU0046 candidate backend must differ from the current backend")

    build = receipt.get("build")
    if not isinstance(build, dict):
        build = receipt.get("source_inputs")
    if not isinstance(build, dict):
        fail("GPU0046 receipt has no build/source input record")
    # The exact source revision is supplied by the frozen worker.  Requiring
    # the identity here prevents a bare copied dylib from entering the
    # managed package while leaving the revision value open to the worker's
    # actual patch line.
    source_project = build.get("source_project", build.get("gfxstream_project"))
    if not isinstance(source_project, str) or not source_project:
        fail("GPU0046 receipt build.source_project is missing")
    source_revision = build.get("source_revision", build.get("source_commit"))
    if not isinstance(source_revision, str) or not source_revision:
        fail("GPU0046 receipt build.source_revision is missing")

    closure = receipt.get("dependency_closure")
    if not isinstance(closure, dict):
        fail("GPU0046 receipt has no dependency_closure")
    affected = closure.get("affected_members")
    reused = closure.get("reused_members")
    count = closure.get("member_count")
    if not isinstance(affected, list) or not isinstance(reused, list) or not isinstance(count, int) or count <= 0:
        fail("GPU0046 dependency_closure is malformed")
    if len(affected) + len(reused) != count or set(affected) & set(reused) or len(set(affected + reused)) != count:
        fail("GPU0046 dependency_closure is not a complete partition")
    if any(not isinstance(member, str) or not member.endswith(".o") for member in affected + reused):
        fail("GPU0046 dependency_closure contains an invalid object member")
    archive = receipt.get("archive")
    if not isinstance(archive, dict) or archive.get("status") != "verified" or archive.get("member_count") != count:
        fail("GPU0046 archive is not verified against the dependency closure")
    archive_members = archive.get("members")
    if not isinstance(archive_members, list) or set(archive_members) != set(affected + reused):
        fail("GPU0046 archive members do not match the dependency closure")
    compile_results = receipt.get("compile_results")
    if not isinstance(compile_results, list) or {item.get("member") for item in compile_results if isinstance(item, dict)} != set(affected + reused):
        fail("GPU0046 compile_results do not cover the dependency closure")
    for result in compile_results:
        if not isinstance(result, dict) or result.get("member") not in set(affected + reused):
            fail("GPU0046 compile_results contains an invalid member")
        if result.get("status") not in {"compiled", "reused_verified"}:
            fail("GPU0046 compile result is not bounded")
        require_hash(result.get("object_sha256"), "GPU0046 compile result object_sha256")
        require_hash(result.get("depfile_sha256"), "GPU0046 compile result depfile_sha256")

    verification = receipt.get("verification")
    if not isinstance(verification, dict):
        fail("GPU0046 receipt has no verification record")
    if verification.get("dynamic_dependency_closure", verification.get("dynamic_depfile_closure")) is not True:
        fail("GPU0046 receipt verification does not prove dynamic dependency closure")
    require_bool(verification, "software_rendering_fallback", "GPU0046 receipt verification", False)
    if "vm_adb_gui_performed" in verification:
        require_bool(verification, "vm_adb_gui_performed", "GPU0046 receipt verification", False)

    return receipt, actual_sha, backend_path.stat().st_size


def apfs_clone(base: Path, staging: Path) -> None:
    if os.path.lexists(staging):
        fail(f"staging path already exists: {staging}")
    reject_symlink_ancestors(staging, "GPU0046 staging output")
    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    result = subprocess.run(
        ["/bin/cp", "-cR", str(base), str(staging)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode != 0:
        fail(f"APFS copy-on-write clone failed: {(result.stderr or result.stdout).strip()}")
    directory(staging, "GPU0046 APFS clone")


def require_preserved_inventory(base_entries: list[dict[str, Any]], candidate_entries: list[dict[str, Any]]) -> None:
    base_map = entry_map(canonical_inventory(base_entries, "base inventory"))
    candidate_map = entry_map(canonical_inventory(candidate_entries, "candidate inventory"))
    allowed = {
        BACKEND_RELATIVE,
        HOST_RELATIVE,
        RECEIPT_RELATIVE,
        DELTA_RELATIVE,
        *GPU0043_MARKER_PATHS,
    }
    missing = sorted(set(base_map) - set(candidate_map))
    if missing:
        fail(f"GPU0046 candidate lost base entries: {missing[:5]}")
    unexpected = sorted(set(candidate_map) - set(base_map) - {RECEIPT_RELATIVE, DELTA_RELATIVE})
    if unexpected:
        fail(f"GPU0046 candidate added unreviewed inventory entries: {unexpected[:5]}")
    for path, entry in base_map.items():
        if path not in allowed and candidate_map[path] != entry:
            fail(f"GPU0046 candidate changed preserved base entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = absolute(args.base_system, "GPU0045 base base package")
    backend = absolute(args.backend, "GPU0046 backend")
    build_receipt = absolute(args.build_receipt, "GPU0046 build receipt")
    output = absolute(args.output, "GPU0046 candidate output")
    if not args.release_id or len(args.release_id) > 256:
        fail("GPU0046 release_id must be a non-empty value no longer than 256 characters")
    directory(base, "GPU0045 base base package")
    regular(backend, "GPU0046 backend")
    regular(build_receipt, "GPU0046 build receipt")
    reject_symlink_ancestors(output, "GPU0046 candidate output")
    if output == base or base in output.parents or output in base.parents or os.path.lexists(output):
        fail("GPU0046 output must be a new package outside the base")

    manifest, manifest_bytes, base_entries, base_host, base_host_sha, base_backend_sha, gpu0045_lineage = validate_base(base)
    receipt, candidate_backend_sha, candidate_backend_size = validate_build_receipt(build_receipt, backend, base_backend_sha)
    base_manifest_sha = sha256_bytes(manifest_bytes)
    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    published = False
    try:
        apfs_clone(base, staging)
        if canonical_inventory(inventory(staging), "cloned inventory") != canonical_inventory(base_entries, "base inventory"):
            fail("APFS clone changed the base inventory before replacement")
        cloned_backend = regular(staging / BACKEND_RELATIVE, "cloned backend")
        shutil.copy2(backend, cloned_backend)
        if sha256_file(cloned_backend, "GPU0046 candidate backend") != candidate_backend_sha:
            fail("GPU0046 backend replacement does not match build receipt")

        marker_hashes: dict[str, dict[str, str]] = {}
        for marker_path in GPU0043_MARKER_PATHS:
            old_marker_sha, new_marker_sha = update_gpu0043_marker_binding(
                base,
                staging,
                marker_path,
                base_backend_sha,
                candidate_backend_sha,
            )
            marker_hashes[marker_path] = {
                "base_sha256": old_marker_sha,
                "candidate_sha256": new_marker_sha,
            }

        # The GPU0043 lineage record identifies the donor markers.  The
        # successor delta also needs the post-rebind marker digests so the
        # loader can verify that both marker files bind the replacement
        # backend.  Keep the donor record intact in the host layer and carry
        # an explicit enriched copy only in the GPU0046 delta.
        preserved_gpu0045_lineage = copy.deepcopy(gpu0045_lineage)
        preserved_gpu0045_lineage["candidate_marker_sha256"] = marker_hashes[GPU0043_MARKER_RELATIVE]["candidate_sha256"]
        preserved_gpu0045_lineage["candidate_scope_sha256"] = marker_hashes[GPU0043_SCOPE_RELATIVE]["candidate_sha256"]

        candidate_receipt_path = staging / RECEIPT_RELATIVE
        if os.path.lexists(candidate_receipt_path):
            fail(f"reserved path already exists: {RECEIPT_RELATIVE}")
        candidate_receipt_path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        shutil.copy2(build_receipt, candidate_receipt_path)
        os.chmod(candidate_receipt_path, 0o600)
        candidate_receipt_sha = sha256_file(candidate_receipt_path, "GPU0046 packaged build receipt")

        host_path = staging / HOST_RELATIVE
        host = copy.deepcopy(base_host)
        layer = {
            "schema": HOST_LAYER_SCHEMA,
            "release_id": args.release_id,
            "base_release_id": manifest["release_id"],
            "base_manifest_sha256": base_manifest_sha,
            "base_host_provenance_sha256": base_host_sha,
            "base_backend_path": BACKEND_RELATIVE,
            "base_backend_sha256": base_backend_sha,
            "derived_backend_path": BACKEND_RELATIVE,
            "derived_backend_sha256": candidate_backend_sha,
            "gpu0045_lineage": gpu0045_lineage,
            "preserved_gpu_model_marker_path": GPU0043_MARKER_RELATIVE,
            "preserved_gpu_model_marker_sha256": gpu0045_lineage["marker_sha256"],
            "candidate_gpu_model_marker_sha256": marker_hashes[GPU0043_MARKER_RELATIVE]["candidate_sha256"],
            "preserved_gpu_model_scope_path": GPU0043_SCOPE_RELATIVE,
            "preserved_gpu_model_scope_sha256": gpu0045_lineage["scope_sha256"],
            "candidate_gpu_model_scope_sha256": marker_hashes[GPU0043_SCOPE_RELATIVE]["candidate_sha256"],
            "candidate_receipt_path": RECEIPT_RELATIVE,
            "candidate_receipt_sha256": candidate_receipt_sha,
            "delta_provenance_path": DELTA_RELATIVE,
            "input_fingerprint_sha256": require_hash(receipt["input_fingerprint_sha256"], "GPU0046 input fingerprint"),
            "host_gpu_required": True,
            "software_rendering_fallback": False,
            "runtime_verified": False,
            "installation_performed": False,
            "runtime_launch": False,
            "guest_preserved": True,
            "qa_only": True,
            "production_rollout_accepted": False,
        }
        host[GPU0046_LAYER_KEY] = layer
        write_json(host_path, host)
        candidate_host_sha = sha256_file(host_path, "GPU0046 host provenance")

        delta = {
            "schema": DELTA_SCHEMA,
            "status": "candidate_only_not_installed",
            "release_id": args.release_id,
            "base_release_id": manifest["release_id"],
            "base_system": {
                "path": str(base),
                "manifest_sha256": base_manifest_sha,
                "host_provenance_sha256": base_host_sha,
                "backend_path": BACKEND_RELATIVE,
                "backend_sha256": base_backend_sha,
                "guest_provenance_path": manifest["guest_source_provenance"]["path"],
                "guest_provenance_sha256": manifest["guest_source_provenance"]["sha256"],
            },
            "candidate_backend": {
                "path": BACKEND_RELATIVE,
                "sha256": candidate_backend_sha,
                "bytes": candidate_backend_size,
            },
            "preserved_gpu0045_lineage": preserved_gpu0045_lineage,
            "updated_gpu0045_marker_bindings": marker_hashes,
            "candidate_host_provenance": {
                "path": HOST_RELATIVE,
                "base_sha256": base_host_sha,
                "candidate_sha256": candidate_host_sha,
            },
            "candidate_receipt": {
                "path": RECEIPT_RELATIVE,
                "sha256": candidate_receipt_sha,
                "schema": RECEIPT_SCHEMA,
                "external_receipt_path": str(build_receipt),
                "input_fingerprint_sha256": layer["input_fingerprint_sha256"],
            },
            "clone": {
                "method": "cp -cR (APFS copy-on-write clone)",
                "base_package_path": str(base),
                "base_manifest_sha256": base_manifest_sha,
                "base_guest_unchanged": True,
                "canonical_package_mutated": False,
            },
            "changed_paths": [
                BACKEND_RELATIVE,
                GPU0043_MARKER_RELATIVE,
                GPU0043_SCOPE_RELATIVE,
                HOST_RELATIVE,
                RECEIPT_RELATIVE,
                DELTA_RELATIVE,
                "system.json",
            ],
            "policy": {
                "canonical_system_mutated": False,
                "canonical_receipts_mutated": False,
                "base_engine_lineage_preserved": True,
                "base_guest_preserved": True,
                "guest_files_changed": False,
                "user_data_changed": False,
                "host_gpu_required": True,
                "software_rendering_fallback": False,
                "production_rollout_accepted": False,
                "installation_performed": False,
                "runtime_launched": False,
                "vm_started": False,
                "adb_used": False,
                "gui_used": False,
            },
            "qa_gate": {
                "production_rollout": False,
                "native_transport_promotion": False,
                "runtime_verified": False,
            },
            "limitations": [
                "GPU0046 is a host-only cached gfxstream backend candidate, not a production release",
                "the Android image, guest provenance, GPU0043 lineage, and userdata were not rebuilt or modified",
                "runtime rendering, installation, host migration, and promotion require separate gates",
            ],
        }
        delta_path = staging / DELTA_RELATIVE
        write_json(delta_path, delta, create_only=True)
        delta_sha = sha256_file(delta_path, "GPU0046 candidate delta")

        candidate_entries = inventory(staging)
        require_preserved_inventory(base_entries, candidate_entries)
        candidate_map = entry_map(candidate_entries)
        expected_hashes = {
            BACKEND_RELATIVE: candidate_backend_sha,
            GPU0043_MARKER_RELATIVE: marker_hashes[GPU0043_MARKER_RELATIVE]["candidate_sha256"],
            GPU0043_SCOPE_RELATIVE: marker_hashes[GPU0043_SCOPE_RELATIVE]["candidate_sha256"],
            HOST_RELATIVE: candidate_host_sha,
            RECEIPT_RELATIVE: candidate_receipt_sha,
            DELTA_RELATIVE: delta_sha,
        }
        for path, expected in expected_hashes.items():
            if candidate_map.get(path, {}).get("sha256", "").casefold() != expected.casefold():
                fail(f"candidate inventory does not bind {path}")

        for marker_path, hashes in marker_hashes.items():
            validate_marker_binding_update(
                base,
                staging,
                marker_path,
                hashes["base_sha256"],
                hashes["candidate_sha256"],
                candidate_backend_sha,
            )

        final_manifest = copy.deepcopy(manifest)
        final_manifest["release_id"] = args.release_id
        final_manifest["host_source_provenance"] = {"path": HOST_RELATIVE, "sha256": candidate_host_sha}
        final_manifest["files"] = candidate_entries
        write_json(staging / "system.json", final_manifest)
        final_manifest_sha = sha256_file(staging / "system.json", "GPU0046 system manifest")
        if canonical_inventory(inventory(staging), "final inventory") != canonical_inventory(candidate_entries, "candidate inventory"):
            fail("GPU0046 inventory changed while writing system.json")
        if os.path.lexists(output):
            fail(f"GPU0046 output appeared while staging: {output}")
        os.replace(staging, output)
        published = True
        return {
            "status": "staged_candidate_only_not_installed",
            "package": str(output),
            "release_id": args.release_id,
            "manifest": str(output / "system.json"),
            "manifest_sha256": final_manifest_sha,
            "base_manifest_sha256": base_manifest_sha,
            "backend": str(output / BACKEND_RELATIVE),
            "candidate_backend_sha256": candidate_backend_sha,
            "base_backend_sha256": base_backend_sha,
            "candidate_receipt": str(output / RECEIPT_RELATIVE),
            "candidate_delta": str(output / DELTA_RELATIVE),
            "inventory_entries": len(candidate_entries),
            "production_rollout_accepted": False,
            "canonical_mutated": False,
            "guest_preserved": True,
        }
    finally:
        if not published and os.path.lexists(staging):
            shutil.rmtree(staging)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", required=True, type=Path)
    parser.add_argument("--backend", required=True, type=Path)
    parser.add_argument("--build-receipt", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--release-id", required=True)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    try:
        args = parse_args(sys.argv[1:] if argv is None else argv)
        print(json.dumps(derive(args), indent=2, sort_keys=True))
        return 0
    except DeriveError as exc:
        print(f"derive-gpu0046-candidate-system.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
