#!/usr/bin/env python3
"""Derive a QA-only managed package for the typed GPU0043 backend.

The input package is an accepted GPU0042 candidate package.  This operation is
create-only: it APFS-clones the donor, replaces the host backend, refreshes
the active model marker, adds the package-scoped identity marker, and records
the new host layer.  The old GPU0042 receipt, delta, guest inventory, image,
and host lineage remain byte-for-byte preserved.

The scope marker is intentionally small and typed.  Runtime target packages
are supplied through ``MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES`` and the
selector scope through ``MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE``; the marker
binds those names and their limits without embedding a mutable package list.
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
from typing import Any, Iterable, NoReturn


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
RECEIPT_SCHEMA = "meomeoplayer.android-engine.gpu0043-candidate-build.v1"
DELTA_SCHEMA = "meomeoplayer.android-engine.gpu0043-candidate-system-delta.v1"
HOST_LAYER_SCHEMA = "meomeoplayer.managed-android-host-gpu0043-candidate-reference.v1"
BASELINE_RECEIPT_SCHEMA = "meomeoplayer.android-engine.gpu0042-candidate-build.v1"
BACKEND_RELATIVE = "emulator/lib64/libgfxstream_backend.dylib"
GPU_MODEL_MARKER_RELATIVE = "emulator/lib64/meomeo-gpu-model.json"
GPU_MODEL_SCOPE_RELATIVE = "emulator/lib64/meomeo-gpu-model-scope.json"
GPU_MODEL_SCHEMA = "meomeoplayer.gpu-model.v1"
GPU_MODEL_SCOPE_SCHEMA = "meomeoplayer.gpu-model-scope.v1"
GPU_MODEL_BACKEND = "gfxstream"
GPU_MODEL_LIBRARY_RELATIVE = "lib64/libgfxstream_backend.dylib"
GPU_MODEL_OVERRIDES = ("GL_RENDERER", "GL_VENDOR")
GPU_SCOPE = "android-package-list"
TARGET_PACKAGES_ENV = "MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES"
IDENTITY_SCOPE_ENV = "MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE"
RENDERER_ENV = "MEOMEOPLAYER_GUEST_GPU_RENDERER"
VENDOR_ENV = "MEOMEOPLAYER_GUEST_GPU_VENDOR"
MAX_TARGET_PACKAGES = 32
MAX_TARGET_PACKAGE_LIST_BYTES = 4096
HOST_RELATIVE = "provenance/host/managed-host-provenance.json"
GPU0042_RECEIPT_RELATIVE = "provenance/host/new0042-gpu-model-candidate-receipt.json"
GPU0042_DELTA_RELATIVE = "provenance/host/new0042-gpu-model-candidate-delta.json"
GPU0043_RECEIPT_RELATIVE = "provenance/host/new0043-gpu-model-candidate-receipt.json"
GPU0043_DELTA_RELATIVE = "provenance/host/new0043-gpu-model-candidate-delta.json"
# GPU0043 changes the host selector boundary, so the donor must carry the
# separately reviewed new0010 guest capability.  Keep this contract in the
# create-only deriver as well as the Swift runtime gate: an old GPU0042/D1d
# guest must be rejected before a host clone can be published.
GUEST_PROVENANCE_RELATIVE = "provenance/guest/managed-guest-provenance.json"
GUEST_SOURCE_INVENTORY_RELATIVE = "provenance/guest/aosp-source.sha256"
GUEST_ARTIFACT_INVENTORY_RELATIVE = "provenance/guest/aosp-artifacts.sha256"
GUEST_PROCESS_RECEIPT_RELATIVE = "provenance/guest/meomeoplayer-gfxstream-process-metadata-patch.json"
GUEST_IMAGE_RELATIVE = "system-images/android-36/meomeo/arm64-v8a"
GUEST_PROVENANCE_SCHEMA = "meomeoplayer.managed-android-guest-provenance.v1"
GUEST_PRODUCT = "MeoMeoPlayer"
GUEST_PRODUCT_ID = "meomeo_arm64"
GUEST_VARIANT = "userdebug"
GUEST_ABI = "arm64-v8a"
GUEST_API_LEVEL = 36
GUEST_SOURCE_TAG = "android-16.0.0_r4"
GUEST_PROCESS_SCHEMA = "meomeoplayer.gfxstream-process-metadata-patch.v1"
GUEST_PROCESS_SOURCE_PROJECT = "hardware/google/gfxstream"
GUEST_PROCESS_SOURCE_REVISION = "7e9d595b097b23f5fa5c114088245c819e29a9af"
GUEST_PROCESS_PATCH_SHA256 = "6221778acbcc3301e1a0b27e4f51ab7504af2dcb8243d2a6d9ce72674bd2b87d"
GUEST_PROCESS_PATCH_SCRIPT_SHA256 = "dbbfca4cee8015715cbce946051fc4e7c02444a725592d86bc0af827dc2586a6"
GUEST_PROCESS_SOURCE_BEFORE_SHA256 = "63f95b3cc56085a35dc1736639dc7aacd7dda2c76d29d727e84a90e941eb08b3"
GUEST_PROCESS_SOURCE_AFTER_SHA256 = "6c849f26d9f20fc1e96af44a0b289a0b6d3450b77012c3d3681685e01acbdb07"
GUEST_PROCESS_SOURCE_FILE = "hardware/google/gfxstream/guest/OpenglSystemCommon/HostConnection.cpp"
GUEST_PROCESS_PATCH_BASENAME = "new0010-gfxstream-process-metadata.patch"
GUEST_PROCESS_RECEIPT_BASENAME = "meomeoplayer-gfxstream-process-metadata-patch.json"
GUEST_PROCESS_SOURCE_PATH_SUFFIXES = {
    "gfxstream-process-metadata-patch": "GuestOS/patches/new0010-gfxstream-process-metadata.patch",
    "gfxstream-process-metadata-patch-script": "GuestOS/patches/apply-gfxstream-process-metadata-patch.py",
    "gfxstream-process-metadata-report": ".meomeoplayer-gfxstream-process-metadata-patch.json",
    "gfxstream-process-metadata-report-export": GUEST_PROCESS_RECEIPT_BASENAME,
}
# The managed packager keeps stable package-facing inventory names under
# ``provenance/guest`` while recording producer-side export names in the
# guest provenance. Bind the producer basename to the semantic input key;
# deriving it from ``effective_path`` would reject a valid renamed export.
GUEST_INPUT_PRODUCER_BASENAMES = {
    "source_hashes": "meomeoplayer-source.sha256",
    "artifact_hashes": "meomeoplayer-artifacts.sha256",
    "gfxstream_process_metadata_report_export": GUEST_PROCESS_RECEIPT_BASENAME,
}
GUEST_PROCESS_RECEIPT_METADATA = {
    "key": "process_name",
    "source": "gfxstream::guest::getProcessName()",
    "max_utf8_bytes": 255,
    "rejects": ["empty", "NUL", "invalid UTF-8", "overlong UTF-8", "surrogates"],
    "packet_order": "after_rcSetPuid_before_first_GL_string_query",
    "puid_zero_remains_failure_sentinel": True,
    "vulkan_device_name_override": False,
}
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")
RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,255}$")
PACKAGE_RE = re.compile(r"^[a-zA-Z0-9_]+(?:\.[a-zA-Z0-9_]+)+$")


class DeriveError(RuntimeError):
    """A candidate package or provenance contract failure."""


def fail(message: str) -> NoReturn:
    raise DeriveError(message)


def reject_symlink_ancestors(path: Path, label: str) -> None:
    """Reject symlinked parent components for create-only output paths.

    This check is intentionally limited to the path's ancestors.  Managed
    packages may contain existing relative symlinks as inventory entries; the
    deriver continues to preserve and validate those entries.  The check only
    prevents ``mkdir -p``/``cp`` from following an attacker-controlled parent
    while creating a new package or a new create-only provenance file.
    """
    current = path.parent
    while True:
        # macOS exposes the conventional temporary directories as stable
        # system links (for example /tmp -> /private/tmp).  They are not
        # caller-controlled package parents; allow those aliases while still
        # rejecting any symlink introduced below them.
        system_alias = current in {Path("/tmp"), Path("/var/tmp")}
        if not system_alias and os.path.lexists(current) and current.is_symlink():
            fail(f"{label} has a symlinked ancestor: {current}")
        parent = current.parent
        if parent == current:
            break
        current = parent


def absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be absolute: {path}")
    if "\x00" in os.fspath(path) or "\\" in os.fspath(path):
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(os.fspath(path)))


def regular(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} must be a non-symlink regular file: {path}")
    return path


def directory(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} must be a non-symlink directory: {path}")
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
    if not isinstance(value, str) or not HEX64.fullmatch(value):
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


def write_json(path: Path, value: dict[str, Any], *, mode: int = 0o644, create_only: bool = False) -> None:
    if create_only:
        reject_symlink_ancestors(path, "create-only JSON output")
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    if create_only and os.path.lexists(path):
        fail(f"refusing to overwrite existing file: {path}")
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    try:
        temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    except OSError as exc:
        try:
            temporary.unlink()
        except OSError:
            pass
        fail(f"could not write JSON {path}: {exc}")


def ensure_internal_symlink(path: Path, root: Path) -> str:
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


def relative_path(path: Path, root: Path) -> str:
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
            relative = relative_path(path, root)
            if relative == "system.json":
                continue
            if path.is_symlink():
                target = ensure_internal_symlink(path, root)
                payload = target.encode("utf-8")
                entries.append({"path": relative, "kind": "symlink", "size": len(payload), "sha256": sha256_bytes(payload), "target": target})
            elif path.is_file():
                entries.append({"path": relative, "kind": "regular", "size": path.stat().st_size, "sha256": sha256_file(path), "target": None})
            elif path.is_dir():
                continue
            else:
                fail(f"package contains an unsupported special file: {path}")
    return sorted(entries, key=lambda entry: entry["path"])


def entry_map(entries: Iterable[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {str(entry["path"]): entry for entry in entries}


def canonical_inventory(entries: Iterable[dict[str, Any]], label: str) -> list[dict[str, Any]]:
    """Compare inventory records without rewriting their source metadata.

    The managed-system schema treats ``target`` as optional for regular files:
    the packager omits it, while the filesystem inventory reconstructed here
    represents the absence as ``None``.  Keep that distinction at the JSON
    boundary (the caller's bytes and hashes remain untouched), but canonicalize
    both representations for integrity comparisons.  A non-null regular-file
    target is never equivalent and is rejected explicitly.  Symlink targets
    stay mandatory and are compared byte-for-byte.
    """
    canonical: list[dict[str, Any]] = []
    for index, raw in enumerate(entries):
        if not isinstance(raw, dict):
            fail(f"{label}[{index}] is not an inventory object")
        entry = dict(raw)
        kind = entry.get("kind")
        if kind == "regular":
            if "target" in entry and entry["target"] is not None:
                fail(f"{label}[{index}] regular entry has an unexpected non-null target")
            # This is an in-memory comparison form only.  Do not write it back
            # to the manifest and do not alter any manifest/inventory digest.
            entry["target"] = None
        elif kind == "symlink":
            target = entry.get("target")
            if not isinstance(target, str) or not target:
                fail(f"{label}[{index}] symlink entry has an invalid target")
        canonical.append(entry)
    return canonical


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


def require_relative_package_path(value: Any, label: str) -> str:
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


def require_recorded_path(value: Any, basename: str, label: str) -> str:
    parts = value.split("/") if isinstance(value, str) else []
    if (
        not isinstance(value, str)
        or not value
        or not value.startswith("/")
        or "\\" in value
        or "\x00" in value
        or any(character.isspace() for character in value)
        or any(part in {".", ".."} for part in parts[1:])
        or Path(value).name != basename
    ):
        fail(f"{label} is not a safe absolute producer path")
    return value


def require_source_record_path(role: str, path: Any) -> str:
    parts = path.split("/") if isinstance(path, str) else []
    if not isinstance(path, str) or not path or "\\" in path or "\x00" in path:
        fail(f"guest source inventory path for {role} is unsafe")
    if any(ord(character) <= 0x20 or ord(character) == 0x7F for character in path):
        fail(f"guest source inventory path for {role} contains whitespace")
    if any(part in {".", ".."} for part in parts):
        fail(f"guest source inventory path for {role} contains traversal")
    suffix = GUEST_PROCESS_SOURCE_PATH_SUFFIXES.get(role)
    if suffix is None:
        # The managed source inventory contains unrelated packager-owned rows
        # in addition to the four gfxstream rows consumed by this capability.
        # Preserve those rows and validate only their producer path safety;
        # binding an unrelated role to a gfxstream suffix would reject a
        # valid full inventory before the four reviewed rows are checked.
        return path
    if not (path == suffix or path.endswith("/" + suffix)):
        fail(f"guest source inventory path for {role} is not the reviewed path")
    return path


def json_equivalent(lhs: Any, rhs: Any) -> bool:
    # Python's dict equality intentionally ignores key order, just as the
    # Swift JSONSerialization sorted-key comparison in the runtime validator.
    return lhs == rhs


def package_file(
    root: Path,
    entries: dict[str, dict[str, Any]],
    relative: str,
    label: str,
) -> Path:
    relative = require_relative_package_path(relative, f"{label} path")
    entry = entries.get(relative)
    if not isinstance(entry, dict) or entry.get("kind") != "regular":
        fail(f"{label} is not a regular file bound by the managed inventory")
    path = root / relative
    regular(path, label)
    if path.stat().st_size != entry.get("size"):
        fail(f"{label} size does not match the managed inventory")
    if sha256_file(path, label) != require_hash(entry.get("sha256"), f"{label} inventory"):
        fail(f"{label} hash does not match the managed inventory")
    return path


def parse_source_inventory(path: Path) -> dict[str, str]:
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        fail(f"could not read guest source inventory {path}: {exc}")
    result: dict[str, str] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) != 3:
            fail("guest source inventory has a malformed record")
        role, digest, recorded = parts
        if role in result:
            fail(f"guest source inventory contains duplicate {role} record")
        result[role] = require_hash(digest, f"guest source inventory {role}")
        require_source_record_path(role, recorded)
    return result


def parse_artifact_inventory(path: Path) -> dict[str, str]:
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        fail(f"could not read guest artifact inventory {path}: {exc}")
    result: dict[str, str] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) != 2:
            fail("guest artifact inventory has a malformed record")
        digest, recorded_name = parts
        # The packager records producer-side absolute paths here.  The
        # managed artifact gate binds the exported artifact by basename, as
        # the Swift consumer does, so a valid absolute producer path must not
        # become an unreachable full-path dictionary key.
        name = Path(recorded_name).name
        if not name:
            fail("guest artifact inventory contains an empty recorded name")
        if name in result:
            fail(f"guest artifact inventory contains duplicate {name} record")
        result[name] = require_hash(digest, f"guest artifact inventory {name}")
    return result


def require_guest_binding(guest: dict[str, Any], key: str, effective_path: str, label: str) -> dict[str, str]:
    bindings = guest.get("input_bindings")
    if not isinstance(bindings, dict):
        fail("guest provenance has no bound input inventory")
    binding = bindings.get(key)
    if not isinstance(binding, dict):
        fail(f"{label} binding is missing or malformed")
    effective = binding.get("effective_path")
    recorded = binding.get("recorded_path")
    digest = require_hash(binding.get("sha256"), f"{label}.sha256")
    if effective != effective_path:
        fail(f"{label}.effective_path does not identify the reviewed input")
    require_relative_package_path(effective, f"{label}.effective_path")
    producer_basename = GUEST_INPUT_PRODUCER_BASENAMES.get(key)
    if producer_basename is None:
        fail(f"{label} uses an unsupported input binding key")
    require_recorded_path(recorded, producer_basename, f"{label}.recorded_path")
    return {"effective_path": effective, "recorded_path": recorded, "sha256": digest}


def validate_guest_process_metadata_capability(
    root: Path,
    manifest: dict[str, Any],
    entries: list[dict[str, Any]],
) -> dict[str, Any]:
    """Validate the exact new0010 guest build capability required by GPU0043.

    This deliberately mirrors ``GuestGPUProcessMetadataCapability``.  It is a
    packaging-time preflight and does not claim that the patched guest has
    booted or that runtime metadata has been observed.
    """
    image = root / GUEST_IMAGE_RELATIVE
    directory(image, "reviewed managed Android image")
    guest_record = manifest.get("guest_source_provenance")
    if not isinstance(guest_record, dict):
        fail("GPU0043 donor has no bound guest provenance record")
    guest_path = require_relative_package_path(guest_record.get("path"), "guest provenance path")
    guest_sha = require_hash(guest_record.get("sha256"), "guest provenance hash")
    mapping = entry_map(entries)
    guest_url = package_file(root, mapping, guest_path, "guest provenance")
    if sha256_file(guest_url, "guest provenance") != guest_sha:
        fail("bound guest provenance hash does not match the package inventory")
    guest = read_json(guest_url, "guest provenance")
    if (
        (
            guest.get("schema"),
            guest.get("product"),
            guest.get("product_id"),
            guest.get("variant"),
            guest.get("abi"),
            guest.get("api_level"),
            guest.get("source_tag"),
        )
        != (
            GUEST_PROVENANCE_SCHEMA,
            GUEST_PRODUCT,
            GUEST_PRODUCT_ID,
            GUEST_VARIANT,
            GUEST_ABI,
            GUEST_API_LEVEL,
            GUEST_SOURCE_TAG,
        )
        or not isinstance(guest.get("input_bindings"), dict)
    ):
        fail("guest provenance identity is incompatible with the reviewed Android image")

    source_binding = require_guest_binding(
        guest, "source_hashes", GUEST_SOURCE_INVENTORY_RELATIVE, "guest source hashes"
    )
    artifact_binding = require_guest_binding(
        guest, "artifact_hashes", GUEST_ARTIFACT_INVENTORY_RELATIVE, "guest artifact hashes"
    )
    receipt_binding = require_guest_binding(
        guest, "gfxstream_process_metadata_report_export", GUEST_PROCESS_RECEIPT_RELATIVE, "process metadata receipt"
    )
    if guest.get("source_hashes_path") != GUEST_SOURCE_INVENTORY_RELATIVE or guest.get("artifact_hashes_path") != GUEST_ARTIFACT_INVENTORY_RELATIVE:
        fail("guest inventory path fields do not identify the reviewed process metadata inputs")
    source_url = package_file(root, mapping, GUEST_SOURCE_INVENTORY_RELATIVE, "guest source hashes")
    artifact_url = package_file(root, mapping, GUEST_ARTIFACT_INVENTORY_RELATIVE, "guest artifact hashes")
    receipt_url = package_file(root, mapping, GUEST_PROCESS_RECEIPT_RELATIVE, "process metadata receipt")
    source_sha = sha256_file(source_url, "guest source hashes")
    artifact_sha = sha256_file(artifact_url, "guest artifact hashes")
    receipt_sha = sha256_file(receipt_url, "process metadata receipt")
    if source_sha != source_binding["sha256"] or artifact_sha != artifact_binding["sha256"] or receipt_sha != receipt_binding["sha256"]:
        fail("guest process metadata inventory binding is stale or tampered")
    if guest.get("source_hashes_sha256") != source_sha or guest.get("artifact_hashes_sha256") != artifact_sha:
        fail("guest process metadata inventory digest fields are stale")

    process_patch = guest.get("gfxstream_process_metadata_patch")
    if not isinstance(process_patch, dict) or set(process_patch) != {"receipt_path", "receipt_sha256", "source_hashes"}:
        fail("guest process metadata patch record is missing or incompatible")
    if process_patch.get("receipt_path") != GUEST_PROCESS_RECEIPT_RELATIVE:
        fail("guest process metadata receipt path does not identify the managed receipt")
    if require_hash(process_patch.get("receipt_sha256"), "guest process metadata receipt hash") != receipt_sha:
        fail("guest process metadata receipt hash does not match the managed receipt")
    nested_source_hashes = process_patch.get("source_hashes")
    if not isinstance(nested_source_hashes, dict) or set(nested_source_hashes) != set(GUEST_PROCESS_SOURCE_PATH_SUFFIXES):
        fail("guest process metadata source hash record is incomplete or incompatible")

    source_records = parse_source_inventory(source_url)
    expected_source_records = {
        "gfxstream-process-metadata-patch": GUEST_PROCESS_PATCH_SHA256,
        "gfxstream-process-metadata-patch-script": GUEST_PROCESS_PATCH_SCRIPT_SHA256,
        "gfxstream-process-metadata-report": receipt_sha,
        "gfxstream-process-metadata-report-export": receipt_sha,
    }
    for role, expected in expected_source_records.items():
        if require_hash(nested_source_hashes.get(role), f"guest process metadata source hash {role}") != expected:
            fail(f"guest process metadata source hash does not match the reviewed {role} input")
        if source_records.get(role) != expected:
            fail(f"guest source inventory does not match the reviewed {role} input")
    artifact_records = parse_artifact_inventory(artifact_url)
    if artifact_records.get(GUEST_PROCESS_RECEIPT_BASENAME) != receipt_sha:
        fail("guest artifact inventory does not bind the process metadata receipt")

    receipt = read_json(receipt_url, "process metadata receipt")
    expected_receipt_keys = {
        "schema", "status", "patch", "source_project", "source_revision",
        "expected_source_revision", "source_revision_match", "changed_files",
        "metadata", "verification",
    }
    status = receipt.get("status")
    if set(receipt) != expected_receipt_keys or receipt.get("schema") != GUEST_PROCESS_SCHEMA or status not in {"applied", "already_applied"}:
        fail("guest process metadata receipt has an incompatible schema or status")
    if receipt.get("source_project") != GUEST_PROCESS_SOURCE_PROJECT or receipt.get("source_revision") != GUEST_PROCESS_SOURCE_REVISION or receipt.get("expected_source_revision") != GUEST_PROCESS_SOURCE_REVISION or receipt.get("source_revision_match") is not True:
        fail("guest process metadata receipt source revision is not the reviewed revision")
    patch = receipt.get("patch")
    if not isinstance(patch, dict) or set(patch) != {"path", "sha256"} or patch.get("sha256") != GUEST_PROCESS_PATCH_SHA256:
        fail("guest process metadata receipt does not bind the reviewed patch")
    require_recorded_path(patch.get("path"), GUEST_PROCESS_PATCH_BASENAME, "process metadata receipt patch")
    if receipt.get("changed_files") != [{"path": GUEST_PROCESS_SOURCE_FILE, "before_sha256": GUEST_PROCESS_SOURCE_BEFORE_SHA256, "after_sha256": GUEST_PROCESS_SOURCE_AFTER_SHA256}]:
        fail("guest process metadata receipt changed source does not match the reviewed boundary")
    if not json_equivalent(receipt.get("metadata"), GUEST_PROCESS_RECEIPT_METADATA):
        fail("guest process metadata receipt metadata does not match the reviewed contract")
    if receipt.get("verification") != {"source_sha256": GUEST_PROCESS_SOURCE_AFTER_SHA256, "structural_checks": "passed", "runtime_verified": False}:
        fail("guest process metadata receipt verification is not the reviewed result")
    return {
        "guest_provenance_path": guest_path,
        "receipt_path": GUEST_PROCESS_RECEIPT_RELATIVE,
        "receipt_sha256": receipt_sha,
        "source_inventory_path": GUEST_SOURCE_INVENTORY_RELATIVE,
        "artifact_inventory_path": GUEST_ARTIFACT_INVENTORY_RELATIVE,
        "source_revision": GUEST_PROCESS_SOURCE_REVISION,
        "runtime_verified": False,
    }


def validate_marker(root: Path, expected_backend_sha: str, *, label: str) -> tuple[dict[str, Any], str]:
    marker_path = root / GPU_MODEL_MARKER_RELATIVE
    marker = read_json(marker_path, label)
    if marker.get("schema") != GPU_MODEL_SCHEMA or marker.get("backend") != GPU_MODEL_BACKEND:
        fail(f"{label} has an unexpected schema/backend")
    if marker.get("overrides") != list(GPU_MODEL_OVERRIDES):
        fail(f"{label}.overrides must be {list(GPU_MODEL_OVERRIDES)!r}")
    library = marker.get("library")
    if not isinstance(library, dict) or library.get("path") != GPU_MODEL_LIBRARY_RELATIVE:
        fail(f"{label}.library.path is invalid")
    if require_hash(library.get("sha256"), f"{label}.library.sha256") != expected_backend_sha:
        fail(f"{label}.library.sha256 does not match the backend")
    return marker, sha256_file(marker_path, label)


def scope_marker(target_packages: list[str], backend_sha: str) -> dict[str, Any]:
    if not target_packages or len(target_packages) > MAX_TARGET_PACKAGES:
        fail(f"scope target packages must contain 1..{MAX_TARGET_PACKAGES} packages")
    if len(":".join(target_packages).encode("utf-8")) > MAX_TARGET_PACKAGE_LIST_BYTES:
        fail(f"scope target package list exceeds {MAX_TARGET_PACKAGE_LIST_BYTES} bytes")
    for package in target_packages:
        if not PACKAGE_RE.fullmatch(package):
            fail(f"invalid Android package name in target scope: {package!r}")
    return {
        "schema": GPU_MODEL_SCOPE_SCHEMA,
        "backend": GPU_MODEL_BACKEND,
        "scope": GPU_SCOPE,
        "target_packages_environment": TARGET_PACKAGES_ENV,
        "identity_scope_environment": IDENTITY_SCOPE_ENV,
        "renderer_environment": RENDERER_ENV,
        "vendor_environment": VENDOR_ENV,
        "max_target_packages": MAX_TARGET_PACKAGES,
        "max_target_package_list_bytes": MAX_TARGET_PACKAGE_LIST_BYTES,
        "library": {"path": GPU_MODEL_LIBRARY_RELATIVE, "sha256": backend_sha},
    }


def validate_scope_marker(marker: dict[str, Any], expected_backend_sha: str, *, label: str = "GPU0043 scope marker") -> None:
    """Validate the marker's typed environment contract before publication."""
    if marker.get("schema") != GPU_MODEL_SCOPE_SCHEMA or marker.get("backend") != GPU_MODEL_BACKEND:
        fail(f"{label} has an unexpected schema/backend")
    if marker.get("scope") != GPU_SCOPE:
        fail(f"{label}.scope is invalid")
    if marker.get("target_packages_environment") != TARGET_PACKAGES_ENV:
        fail(f"{label}.target_packages_environment is invalid")
    if marker.get("identity_scope_environment") != IDENTITY_SCOPE_ENV:
        fail(f"{label}.identity_scope_environment is invalid")
    if marker.get("renderer_environment") != RENDERER_ENV or marker.get("vendor_environment") != VENDOR_ENV:
        fail(f"{label} renderer/vendor environment bindings are invalid")
    if marker.get("max_target_packages") != MAX_TARGET_PACKAGES or marker.get("max_target_package_list_bytes") != MAX_TARGET_PACKAGE_LIST_BYTES:
        fail(f"{label} limits are invalid")
    library = marker.get("library")
    if not isinstance(library, dict) or library.get("path") != GPU_MODEL_LIBRARY_RELATIVE:
        fail(f"{label}.library.path is invalid")
    if require_hash(library.get("sha256"), f"{label}.library.sha256") != expected_backend_sha:
        fail(f"{label}.library.sha256 does not match the backend")


def validate_gpu0042_donor(root: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]], dict[str, Any], str, str, str]:
    manifest, raw, entries = validate_manifest(root)
    release = manifest.get("release_id")
    if not isinstance(release, str) or not release.startswith("gpu0042-"):
        fail("base package release_id must use the reviewed gpu0042- prefix")
    # GPU0043's process-scoped native identity is meaningful only when the
    # donor already contains the reviewed new0010 guest build capability.  Do
    # this before host/backend validation so an old D1d/GPU0042 guest cannot
    # reach cloning through a host-only lineage claim.
    validate_guest_process_metadata_capability(root, manifest, entries)
    mapping = entry_map(entries)
    backend_entry = mapping.get(BACKEND_RELATIVE)
    if not isinstance(backend_entry, dict) or backend_entry.get("kind") != "regular":
        fail("GPU0042 donor does not inventory the gfxstream backend")
    backend_sha = sha256_file(root / BACKEND_RELATIVE, "GPU0042 donor backend")
    if backend_sha != require_hash(backend_entry.get("sha256"), "GPU0042 backend inventory"):
        fail("GPU0042 backend inventory hash drifted")
    _, marker_sha = validate_marker(root, backend_sha, label="GPU0042 GPU model marker")
    for path in (GPU0042_RECEIPT_RELATIVE, GPU0042_DELTA_RELATIVE):
        entry = mapping.get(path)
        if not isinstance(entry, dict) or entry.get("kind") != "regular":
            fail(f"GPU0042 lineage file is missing: {path}")
        require_hash(entry.get("sha256"), f"GPU0042 lineage inventory {path}")
        if sha256_file(root / path, path) != entry["sha256"]:
            fail(f"GPU0042 lineage file hash drifted: {path}")
    host_record = manifest.get("host_source_provenance")
    if not isinstance(host_record, dict) or host_record.get("path") != HOST_RELATIVE:
        fail("GPU0042 donor does not bind managed host provenance")
    host_path = root / HOST_RELATIVE
    host = read_json(host_path, "GPU0042 host provenance")
    if host.get("schema") != HOST_SCHEMA:
        fail("GPU0042 host provenance has an unexpected schema")
    host_sha = sha256_file(host_path, "GPU0042 host provenance")
    if host_sha != require_hash(host_record.get("sha256"), "GPU0042 host provenance inventory"):
        fail("GPU0042 host provenance inventory hash drifted")
    layer = host.get("derived_gpu_model_0042_layer")
    if not isinstance(layer, dict) or layer.get("production_rollout_accepted") is not False:
        fail("GPU0042 donor has no non-production GPU0042 layer")
    if layer.get("derived_backend_sha256") != backend_sha:
        fail("GPU0042 host layer backend hash differs from the donor")
    return manifest, raw, entries, host, backend_sha, marker_sha, host_sha


def validate_receipt(path: Path, base_backend_sha: str) -> tuple[dict[str, Any], Path, str, dict[str, Any]]:
    receipt = read_json(path, "GPU0043 candidate receipt")
    if receipt.get("schema") != RECEIPT_SCHEMA or receipt.get("candidate") != "GPU0043":
        fail("GPU0043 receipt schema/candidate is invalid")
    if receipt.get("status") != "built_candidate_external_incremental" or receipt.get("scope_status") != "candidate_only_not_installed":
        fail("GPU0043 receipt is not a candidate-only external incremental build")
    for key in ("installed", "installation_performed", "runtime_launch", "vm_modified", "adb_performed", "gui_performed", "production_rollout_accepted", "software_rendering_fallback"):
        if receipt.get(key) not in (None, False):
            fail(f"GPU0043 receipt.{key} must be false")
    baseline = receipt.get("baseline_gpu0042")
    if not isinstance(baseline, dict) or baseline.get("backend_sha256") != base_backend_sha:
        fail("GPU0043 receipt does not bind the GPU0042 donor backend")
    source_inputs = receipt.get("source_inputs")
    if not isinstance(source_inputs, dict):
        fail("GPU0043 receipt has no source_inputs")
    patch = receipt.get("patch")
    if not isinstance(patch, dict) or patch.get("source_commit") != "04d0287b04f72d908c621a919fa2ea5c563b1a66":
        fail("GPU0043 receipt does not bind the gfxstream source commit")
    closure = receipt.get("dependency_closure")
    if not isinstance(closure, dict):
        fail("GPU0043 receipt has no dependency_closure")
    affected = closure.get("affected_members")
    reused = closure.get("reused_members")
    member_count = closure.get("member_count")
    if not isinstance(affected, list) or not isinstance(reused, list) or not isinstance(member_count, int) or member_count <= 0:
        fail("GPU0043 dependency closure is malformed")
    if len(affected) + len(reused) != member_count or set(affected).intersection(reused) or len(set(affected + reused)) != member_count:
        fail("GPU0043 dependency closure is not a complete disjoint member partition")
    if any(not isinstance(member, str) or not member.endswith(".o") for member in affected + reused):
        fail("GPU0043 dependency closure contains an invalid object member")
    archive = receipt.get("archive")
    archive_members = archive.get("members") if isinstance(archive, dict) else None
    if (
        not isinstance(archive, dict)
        or archive.get("member_count") != member_count
        or not isinstance(archive_members, list)
        or any(not isinstance(member, str) for member in archive_members)
        or set(archive_members) != set(affected + reused)
    ):
        fail("GPU0043 archive does not match the dynamic closure member set")
    link = receipt.get("link")
    if not isinstance(link, dict) or link.get("status") != "verified" or not isinstance(link.get("path"), str):
        fail("GPU0043 receipt link is not verified")
    backend = absolute(link["path"], "GPU0043 receipt backend")
    regular(backend, "GPU0043 receipt backend")
    backend_sha = sha256_file(backend, "GPU0043 receipt backend")
    if backend_sha != require_hash(link.get("sha256"), "GPU0043 receipt link.sha256"):
        fail("GPU0043 receipt backend hash drifted")
    if backend_sha == base_backend_sha:
        fail("GPU0043 backend must differ from GPU0042 backend")
    compile_results = receipt.get("compile_results")
    if not isinstance(compile_results, list) or {item.get("member") for item in compile_results if isinstance(item, dict)} != set(affected + reused):
        fail("GPU0043 compile_results do not cover the dynamic member partition")
    for result in compile_results:
        if not isinstance(result, dict) or result.get("member") not in set(affected + reused):
            fail("GPU0043 compile_results contains a malformed member")
        if result.get("status") not in {"compiled", "reused_verified"}:
            fail(f"GPU0043 compile result status is not bounded: {result.get('member')}")
        require_hash(result.get("object_sha256"), f"GPU0043 compile result {result.get('member')}.object_sha256")
        require_hash(result.get("depfile_sha256"), f"GPU0043 compile result {result.get('member')}.depfile_sha256")
        if result.get("member") in set(affected):
            postimage_dependencies = result.get("postimage_dependencies")
            if not isinstance(postimage_dependencies, list) or not postimage_dependencies:
                fail(f"GPU0043 affected compile result has no postimage dependency evidence: {result.get('member')}")
    reuse = receipt.get("reuse_proof")
    if not isinstance(reuse, dict) or reuse.get("eligible") is not True or reuse.get("full_engine_build") is not False:
        fail("GPU0043 reuse proof is not eligible for bounded incremental derivation")
    if not isinstance(reuse.get("failures"), list) or reuse.get("failures"):
        fail("GPU0043 reuse proof contains failures")
    if set(reuse.get("reused_members", [])) != set(reused):
        fail("GPU0043 reuse proof does not match the dynamic closure")
    identity = receipt.get("native_identity_lineage")
    if not isinstance(identity, dict):
        fail("GPU0043 receipt has no native_identity_lineage")
    if (
        identity.get("scope") != GPU_SCOPE
        or identity.get("scope_value") != GPU_SCOPE
        or identity.get("target_packages_environment") != TARGET_PACKAGES_ENV
        or identity.get("scope_environment") != IDENTITY_SCOPE_ENV
        or identity.get("renderer_environment") != RENDERER_ENV
        or identity.get("vendor_environment") != VENDOR_ENV
    ):
        fail("GPU0043 native identity lineage does not bind the package-list scope")
    require_hash(receipt.get("input_fingerprint_sha256"), "GPU0043 receipt.input_fingerprint_sha256")
    evidence = receipt.get("postimage_dependency_evidence")
    patch_paths = (receipt.get("patch") or {}).get("paths") if isinstance(receipt.get("patch"), dict) else None
    if not isinstance(evidence, list) or not all(isinstance(path, str) for path in evidence):
        fail("GPU0043 receipt.postimage_dependency_evidence is malformed")
    if not isinstance(patch_paths, list) or sorted(set(evidence)) != sorted(set(patch_paths)):
        fail("GPU0043 receipt postimage dependency evidence does not cover the patch paths")
    return receipt, backend, backend_sha, closure


def apfs_clone(base: Path, staging: Path) -> None:
    if os.path.lexists(staging):
        fail(f"staging path already exists: {staging}")
    reject_symlink_ancestors(staging, "GPU0043 staging output")
    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    result = subprocess.run(["/bin/cp", "-cR", str(base), str(staging)], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    if result.returncode != 0:
        fail(f"APFS copy-on-write clone failed: {(result.stderr or result.stdout).strip()}")
    directory(staging, "GPU0043 APFS clone")


def require_preserved_inventory(base_entries: list[dict[str, Any]], candidate_entries: list[dict[str, Any]]) -> None:
    base_map = entry_map(canonical_inventory(base_entries, "base inventory"))
    candidate_map = entry_map(canonical_inventory(candidate_entries, "candidate inventory"))
    allowed = {BACKEND_RELATIVE, GPU_MODEL_MARKER_RELATIVE, GPU_MODEL_SCOPE_RELATIVE, HOST_RELATIVE, GPU0043_RECEIPT_RELATIVE, GPU0043_DELTA_RELATIVE}
    missing = sorted(set(base_map) - set(candidate_map))
    if missing:
        fail(f"GPU0043 candidate lost donor entries: {missing[:5]}")
    unexpected = sorted(
        set(candidate_map) - set(base_map) - {
            GPU0043_RECEIPT_RELATIVE,
            GPU0043_DELTA_RELATIVE,
            GPU_MODEL_SCOPE_RELATIVE,
        }
    )
    if unexpected:
        fail(f"GPU0043 candidate added unreviewed inventory entries: {unexpected[:5]}")
    for path, entry in base_map.items():
        if path not in allowed and candidate_map[path] != entry:
            fail(f"GPU0043 candidate changed preserved donor entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = absolute(args.base_system, "GPU0042 base package")
    receipt_path = absolute(args.candidate_receipt, "GPU0043 candidate receipt")
    output = absolute(args.output, "GPU0043 candidate output")
    if not RELEASE_RE.fullmatch(args.release_id):
        fail(f"release ID contains unsafe characters: {args.release_id!r}")
    directory(base, "GPU0042 base package")
    regular(receipt_path, "GPU0043 candidate receipt")
    reject_symlink_ancestors(output, "GPU0043 candidate output")
    if output == base or base in output.parents or output in base.parents or os.path.lexists(output):
        fail("GPU0043 output must be a new package outside the donor")
    target_packages = list(dict.fromkeys(args.target_package or []))
    manifest, manifest_bytes, base_entries, base_host, base_backend_sha, base_marker_sha, base_host_sha = validate_gpu0042_donor(base)
    receipt, staged_backend, candidate_backend_sha, closure = validate_receipt(receipt_path, base_backend_sha)
    base_manifest_sha = sha256_bytes(manifest_bytes)
    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    published = False
    try:
        apfs_clone(base, staging)
        if canonical_inventory(inventory(staging), "cloned inventory") != canonical_inventory(base_entries, "donor inventory"):
            fail("APFS clone changed donor inventory before replacement")
        cloned_backend = regular(staging / BACKEND_RELATIVE, "cloned GPU0042 backend")
        shutil.copy2(staged_backend, cloned_backend)
        if sha256_file(cloned_backend, "GPU0043 candidate backend") != candidate_backend_sha:
            fail("GPU0043 backend replacement does not match the receipt")
        marker, _ = validate_marker(staging, base_backend_sha, label="cloned GPU model marker")
        marker["library"]["sha256"] = candidate_backend_sha
        write_json(staging / GPU_MODEL_MARKER_RELATIVE, marker)
        _, candidate_marker_sha = validate_marker(staging, candidate_backend_sha, label="GPU0043 GPU model marker")
        scope = scope_marker(target_packages, candidate_backend_sha)
        scope_path = staging / GPU_MODEL_SCOPE_RELATIVE
        write_json(scope_path, scope, create_only=True)
        validate_scope_marker(read_json(scope_path, "GPU0043 GPU model scope marker"), candidate_backend_sha)
        scope_sha = sha256_file(scope_path, "GPU0043 GPU model scope marker")

        candidate_receipt_path = staging / GPU0043_RECEIPT_RELATIVE
        if os.path.lexists(candidate_receipt_path):
            fail(f"reserved path already exists: {GPU0043_RECEIPT_RELATIVE}")
        shutil.copy2(receipt_path, candidate_receipt_path)
        os.chmod(candidate_receipt_path, 0o600)
        candidate_receipt_sha = sha256_file(candidate_receipt_path, "GPU0043 candidate receipt")

        host_path = staging / HOST_RELATIVE
        host = copy.deepcopy(base_host)
        identity = receipt["native_identity_lineage"]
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
            "base_gpu_model_marker_path": GPU_MODEL_MARKER_RELATIVE,
            "base_gpu_model_marker_sha256": base_marker_sha,
            "derived_gpu_model_marker_path": GPU_MODEL_MARKER_RELATIVE,
            "derived_gpu_model_marker_sha256": candidate_marker_sha,
            "derived_gpu_model_marker_library_sha256": candidate_backend_sha,
            "gpu_model_scope_marker_path": GPU_MODEL_SCOPE_RELATIVE,
            "gpu_model_scope_marker_sha256": scope_sha,
            "gpu_model_scope_marker_schema": GPU_MODEL_SCOPE_SCHEMA,
            "gpu_model_scope": GPU_SCOPE,
            "target_packages": target_packages,
            "target_packages_environment": TARGET_PACKAGES_ENV,
            "identity_scope_environment": IDENTITY_SCOPE_ENV,
            "native_identity_lineage": identity,
            "candidate_receipt_path": GPU0043_RECEIPT_RELATIVE,
            "candidate_receipt_sha256": candidate_receipt_sha,
            "delta_provenance_path": GPU0043_DELTA_RELATIVE,
            "input_fingerprint_sha256": require_hash(receipt.get("input_fingerprint_sha256"), "GPU0043 input fingerprint"),
            "host_gpu_required": True,
            "software_rendering_fallback": False,
            "runtime_verified": False,
            "installation_performed": False,
            "runtime_launch": False,
            "guest_preserved": True,
            "qa_only": True,
            "production_rollout_accepted": False,
        }
        host["derived_gpu_model_0043_layer"] = layer
        write_json(host_path, host)
        candidate_host_sha = sha256_file(host_path, "GPU0043 host provenance")

        old_receipt_sha = sha256_file(base / GPU0042_RECEIPT_RELATIVE, "GPU0042 receipt")
        old_delta_sha = sha256_file(base / GPU0042_DELTA_RELATIVE, "GPU0042 delta")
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
                "gpu0042_receipt_path": GPU0042_RECEIPT_RELATIVE,
                "gpu0042_receipt_sha256": old_receipt_sha,
                "gpu0042_delta_path": GPU0042_DELTA_RELATIVE,
                "gpu0042_delta_sha256": old_delta_sha,
            },
            "candidate_backend": {"path": BACKEND_RELATIVE, "sha256": candidate_backend_sha, "bytes": cloned_backend.stat().st_size},
            "candidate_gpu_model_marker": {
                "path": GPU_MODEL_MARKER_RELATIVE,
                "schema": GPU_MODEL_SCHEMA,
                "backend": GPU_MODEL_BACKEND,
                "overrides": list(GPU_MODEL_OVERRIDES),
                "library_path": GPU_MODEL_LIBRARY_RELATIVE,
                "library_sha256": candidate_backend_sha,
                "sha256": candidate_marker_sha,
                "base_sha256": base_marker_sha,
            },
            "candidate_gpu_model_scope_marker": {
                "path": GPU_MODEL_SCOPE_RELATIVE,
                "schema": GPU_MODEL_SCOPE_SCHEMA,
                "scope": GPU_SCOPE,
                "sha256": scope_sha,
                "library_path": GPU_MODEL_LIBRARY_RELATIVE,
                "library_sha256": candidate_backend_sha,
                "target_packages_environment": TARGET_PACKAGES_ENV,
                "identity_scope_environment": IDENTITY_SCOPE_ENV,
                "renderer_environment": RENDERER_ENV,
                "vendor_environment": VENDOR_ENV,
                "max_target_packages": MAX_TARGET_PACKAGES,
                "max_target_package_list_bytes": MAX_TARGET_PACKAGE_LIST_BYTES,
                "target_packages": target_packages,
            },
            "native_identity_lineage": identity,
            "candidate_receipt": {
                "path": GPU0043_RECEIPT_RELATIVE,
                "sha256": candidate_receipt_sha,
                "schema": RECEIPT_SCHEMA,
                "external_receipt_path": str(receipt_path),
                "candidate_root": receipt.get("candidate_root"),
                "input_fingerprint_sha256": layer["input_fingerprint_sha256"],
            },
            "clone": {
                "method": "cp -cR (APFS copy-on-write clone)",
                "base_package_path": str(base),
                "base_manifest_sha256": base_manifest_sha,
                "base_guest_unchanged": True,
                "canonical_package_mutated": False,
            },
            "preserved_gpu0042_lineage": {
                "receipt_path": GPU0042_RECEIPT_RELATIVE,
                "receipt_sha256": old_receipt_sha,
                "delta_path": GPU0042_DELTA_RELATIVE,
                "delta_sha256": old_delta_sha,
            },
            "changed_paths": [BACKEND_RELATIVE, GPU_MODEL_MARKER_RELATIVE, GPU_MODEL_SCOPE_RELATIVE, HOST_RELATIVE, GPU0043_RECEIPT_RELATIVE, GPU0043_DELTA_RELATIVE, "system.json"],
            "candidate_host_provenance": {"path": HOST_RELATIVE, "base_sha256": base_host_sha, "candidate_sha256": candidate_host_sha},
            "policy": {
                "canonical_system_mutated": False,
                "canonical_receipts_mutated": False,
                "base_engine_lineage_preserved": True,
                "base_guest_preserved": True,
                "guest_files_changed": False,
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
                "scope": GPU_SCOPE,
                "target_packages_environment": TARGET_PACKAGES_ENV,
                "identity_scope_environment": IDENTITY_SCOPE_ENV,
                "target_packages": target_packages,
            },
            "limitations": [
                "GPU0043 is an external incremental host backend candidate, not a production release",
                "the guest and preserved GPU0042 lineage were not rebuilt or modified",
                "runtime rendering, VM launch, ADB, installation, and promotion require separate gates",
            ],
        }
        delta_path = staging / GPU0043_DELTA_RELATIVE
        write_json(delta_path, delta, create_only=True)
        delta_sha = sha256_file(delta_path, "GPU0043 candidate delta")

        candidate_entries = inventory(staging)
        require_preserved_inventory(base_entries, candidate_entries)
        candidate_map = entry_map(candidate_entries)
        for path, expected in {
            BACKEND_RELATIVE: candidate_backend_sha,
            GPU_MODEL_MARKER_RELATIVE: candidate_marker_sha,
            GPU_MODEL_SCOPE_RELATIVE: scope_sha,
            HOST_RELATIVE: candidate_host_sha,
            GPU0043_RECEIPT_RELATIVE: candidate_receipt_sha,
            GPU0043_DELTA_RELATIVE: delta_sha,
        }.items():
            if candidate_map.get(path, {}).get("sha256") != expected:
                fail(f"candidate inventory does not bind {path}")
        final_manifest = copy.deepcopy(manifest)
        final_manifest["release_id"] = args.release_id
        final_manifest["host_source_provenance"] = {"path": HOST_RELATIVE, "sha256": candidate_host_sha}
        final_manifest["files"] = candidate_entries
        write_json(staging / "system.json", final_manifest)
        final_manifest_sha = sha256_file(staging / "system.json", "GPU0043 system manifest")
        if canonical_inventory(inventory(staging), "final inventory") != canonical_inventory(candidate_entries, "candidate inventory"):
            fail("GPU0043 inventory changed while writing system.json")
        if os.path.lexists(output):
            fail(f"GPU0043 output appeared while staging: {output}")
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
            "gpu_model_marker": str(output / GPU_MODEL_MARKER_RELATIVE),
            "gpu_model_scope_marker": str(output / GPU_MODEL_SCOPE_RELATIVE),
            "candidate_receipt": str(output / GPU0043_RECEIPT_RELATIVE),
            "candidate_delta": str(output / GPU0043_DELTA_RELATIVE),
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
    parser.add_argument("--candidate-receipt", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--release-id", required=True)
    parser.add_argument("--target-package", action="append", default=[])
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    try:
        args = parse_args(sys.argv[1:] if argv is None else argv)
        print(json.dumps(derive(args), indent=2, sort_keys=True))
        return 0
    except DeriveError as exc:
        print(f"derive-gpu0043-candidate-system.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
