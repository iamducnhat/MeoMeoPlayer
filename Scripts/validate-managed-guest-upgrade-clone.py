#!/usr/bin/env python3
"""Validate a managed guest update in a disposable APFS clone.

This command is a validation harness, not a managed-system installer.  It
requires the caller to name the old package, the exact candidate package, the
host package whose emulator binaries are to be preserved, and the complete
offline instance to clone.  It never calls the production installer and it
never writes to any of those inputs.

The safe sequence is deliberately small:

* validate the package inventories and the candidate's Android-family,
  kernel/ramdisk and prebaked-GMS continuity;
* require an independently produced fresh-guest boot receipt (the existing
  fullguest HardwareSoak report or the final native Swift lifecycle report);
* require a hash-bound runtime-app baseline captured from the live D53 before
  shutdown, then require the clone's retained Google APK set to match it;
* APFS-clone the host package and the complete instance into a new run root;
* copy candidate guest files into the package clone, omitting candidate
  ``userdata.img`` so the D53 data partition remains the cloned D53 state;
* boot only the clone on private console/gRPC/ADB ports and collect bounded
  boot, root, SELinux, HOME, Root UI, Store and signer evidence;
* kill every process owned by the run, then verify source receipts again.

The fresh boot receipt is an external prerequisite because the GPU/full-guest
regression harness and the native Swift lifecycle test own those proofs.
``--fresh-boot-companion-receipt`` is optional and native-only: it adds raw
fullguest Store/Home/root assertions without allowing that disposable clone's
package hashes to replace the primary native candidate binding.
``--preflight-only`` performs the offline checks and writes no clone; it is not
an upgrade approval.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from typing import Any, Iterable, Mapping, Sequence


ROOT = Path(__file__).resolve().parents[1]
MANAGED_SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
GUEST_PROVENANCE_REL = "provenance/guest/managed-guest-provenance.json"
HOST_PROVENANCE_REL = "provenance/host/managed-host-provenance.json"
GUEST_PREFIXES = ("system-images/", "provenance/guest/")
IMAGE_ROOT = Path("system-images/android-36/meomeo/arm64-v8a")
IMAGE_REL = {name: (IMAGE_ROOT / filename).as_posix() for name, filename in {
    "kernel": "kernel-ranchu",
    "ramdisk": "ramdisk.img",
    "system": "system.img",
    "vendor": "vendor.img",
    "userdata": "userdata.img",
}.items()}
CORE_PACKAGES = (
    "dev.meomeoplayer.home",
    "dev.meomeoplayer.root",
    "com.android.vending",
    "com.google.android.gms",
    "com.google.android.gsf",
)
AOSP_ONLY_DISTRIBUTION_MODE = "AOSP_ONLY"
AOSP_ONLY_GOOGLE_BUNDLE_STATUS = "EXCLUDED_FROM_BUILD"
AOSP_ONLY_AUDIT_SCHEMA = "meomeoplayer.aosp-only-distribution-audit.v1"
AOSP_ONLY_AUDIT_REL = "provenance/guest/aosp-only-distribution-audit.json"
AOSP_IMAGE_ROOT = IMAGE_ROOT.as_posix() + "/"
AOSP_REQUIRED_IMAGE_NAMES = frozenset(
    {
        "kernel-ranchu",
        "kernel_cmdline.txt",
        "ramdisk.img",
        "vendor.img",
        "system.img",
        "userdata.img",
        "VerifiedBootParams.textproto",
        "advancedFeatures.ini",
        "encryptionkey.img",
        "build.prop",
        "NOTICE.txt",
    }
)
AOSP_INPUT_BINDINGS = (
    (
        "raw_build_provenance_path",
        "raw_build_provenance_sha256",
        "provenance/guest/aosp-build-provenance.txt",
        "raw_build_provenance_sha256",
    ),
    (
        "source_hashes_path",
        "source_hashes_sha256",
        "provenance/guest/aosp-source.sha256",
        "source_hashes_sha256",
    ),
    (
        "artifact_hashes_path",
        "artifact_hashes_sha256",
        "provenance/guest/aosp-artifacts.sha256",
        "artifact_hashes_sha256",
    ),
)
ROOT_PROTOCOL_FILES = (
    "protocol/meomeo_root_protocol.h",
    "rootd/meomeorootd.cpp",
    "su/meomeo-su.cpp",
    "root-shell/meomeo-root-shell.cpp",
)
ROOT_PROTOCOL_HEADER = "protocol/meomeo_root_protocol.h"
ROOT_PROTOCOL_VERSION_RE = re.compile(r"kProtocolVersion\s*=\s*(\d+)")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
PACKAGE_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+$")
SIGNER_RE = re.compile(r"certificate SHA-256 digest:\s*([0-9a-fA-F]{64})")
# ``apksigner --verbose`` includes the scheme label in current build-tools
# releases (``Verified using v3 scheme (APK Signature Scheme v3): true``),
# while older releases omitted the parenthesized label.  Match both exact
# v3 forms and keep v3.1 separate.
V3_VERIFIED_RE = re.compile(
    r"Verified using v3 scheme(?: \(APK Signature Scheme v3\))?:\s*true\b",
    re.IGNORECASE,
)
UID_RE = re.compile(r"(?:^|\s)uid=(\d+)(?:\(|\s|$)")
VERSION_CODE_RE = re.compile(r"\bversionCode=(\d+)\b")
BOOT_ID_RE = re.compile(r"^[0-9a-fA-F-]{16,}$")
SCHEMA = "meomeoplayer.managed-guest-upgrade-clone-validation.v1"
# This is the report schema emitted by Scripts/full-guest-shutdown-regression.py
# through the shared HardwareSoak reporter.  The full helper does not emit a
# top-level pass/status field; acceptance is derived from its actual soak,
# shutdown, and cleanup records below.
FULL_GUEST_PROOF_SCHEMA = "meomeoplayer.host-gpu-validation.v1"
# This is the report schema emitted by the native Swift
# AndroidRuntime+DisplayBridge lifecycle test.  It is an alternate fresh-boot
# prerequisite, not a replacement for the existing HardwareSoak proof.
NATIVE_LIFECYCLE_PROOF_SCHEMA = "meomeoplayer.managed-android-long-lifecycle.v1"
NATIVE_LIFECYCLE_PROOF_SHAPE = "native-swift-managed-android-long-lifecycle"
# A native lifecycle report is allowed to replace the redundant fresh-guest
# boot run only after it has exercised the actual Home/Settings workload for
# the same 900-second minimum used by the full-guest gate.
MIN_NATIVE_WORKLOAD_SECONDS = 900.0
# A raw full-guest receipt may be supplied as an optional companion to a
# native receipt when Store/Home/root evidence is needed.  It has its own
# bounded minimum because it is a supplemental assertion, not the primary
# native lifecycle proof.
MIN_COMPANION_RECEIPT_SECONDS = 120.0
# Keep the old constant name as a source-compatible alias for focused callers.
RECEIPT_SCHEMA = FULL_GUEST_PROOF_SCHEMA
RUNTIME_BASELINE_SCHEMA = "meomeoplayer.runtime-app-baseline.v1"
MIN_FRESH_BOOT_SECONDS = 900.0
RUNTIME_BASELINE_REQUIRED_PACKAGES = (
    "com.android.vending",
    "com.google.android.gms",
    "com.google.android.gsf",
)
MAX_MANIFEST_BYTES = 4 * 1024 * 1024
MAX_COMMAND_OUTPUT = 4 * 1024 * 1024
MAX_DIAGNOSTIC = 32 * 1024
QEMU_IMAGE_FORMATS = {"qcow2", "raw"}
NETSIM_WORK_DIRECTORY_NAME = "privatevalidationwork"
_NETSIM_NAMESPACE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,96}$")


class UpgradeValidationError(RuntimeError):
    """A required upgrade-validation invariant could not be established."""


def fail(message: str) -> "NoReturn":
    raise UpgradeValidationError(message)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def read_json(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        fail(f"cannot read JSON object {path}: {error}")
    if not isinstance(value, dict):
        fail(f"JSON value is not an object: {path}")
    return value


def write_json_atomic(path: Path, value: Mapping[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        with temporary.open("w", encoding="utf-8") as stream:
            json.dump(value, stream, indent=2, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def require_real_dir(path: Path, label: str) -> Path:
    value = path.expanduser()
    if value.is_symlink() or not value.is_dir():
        fail(f"{label} must be an existing real directory: {value}")
    return value.resolve(strict=True)


def _require_private_directory(path: Path, label: str) -> Path:
    """Require a non-symlink directory with private 0700 permissions."""

    if path.is_symlink() or not path.is_dir():
        fail(f"{label} must be a real directory: {path}")
    try:
        os.chmod(path, 0o700)
    except OSError as error:
        fail(f"cannot set private permissions on {label}: {path}: {error}")
    if path.is_symlink() or not path.is_dir() or path.stat().st_mode & 0o777 != 0o700:
        fail(f"{label} failed private-directory validation: {path}")
    return path.resolve(strict=True)


def create_private_netsim_tmpdir(runtime_root: Path, *, namespace: str | None = None) -> Path:
    """Create a disposable clone-owned TMPDIR inherited by ``netsimd``."""

    runtime = _require_private_directory(Path(runtime_root), "netsim runtime root")
    private_root = runtime / NETSIM_WORK_DIRECTORY_NAME
    if private_root.exists() or private_root.is_symlink():
        _require_private_directory(private_root, "private netsim work root")
    else:
        try:
            private_root.mkdir(mode=0o700)
        except OSError as error:
            fail(f"cannot create private netsim work root: {private_root}: {error}")
        _require_private_directory(private_root, "private netsim work root")

    name = namespace or f"netsim-{uuid.uuid4().hex}"
    if not _NETSIM_NAMESPACE_RE.fullmatch(name):
        fail(f"invalid private netsim namespace name: {name!r}")
    target = private_root / name
    if os.path.lexists(target):
        fail(f"private netsim namespace already exists: {target}")
    try:
        target.mkdir(mode=0o700)
    except OSError as error:
        fail(f"cannot create private netsim namespace: {target}: {error}")
    return _require_private_directory(target, "private netsim TMPDIR")


def verified_private_netsim_tmpdir(path: Path, runtime_root: Path) -> str:
    """Return a validated trailing-slash TMPDIR for the clone launch."""

    runtime = _require_private_directory(Path(runtime_root), "netsim runtime root")
    private_root = _require_private_directory(runtime / NETSIM_WORK_DIRECTORY_NAME, "private netsim work root")
    candidate = Path(path)
    if candidate.is_symlink() or candidate.parent != private_root:
        fail(f"private netsim TMPDIR is outside its owned namespace: {candidate}")
    verified = _require_private_directory(candidate, "private netsim TMPDIR")
    value = str(verified)
    return value if value.endswith(os.sep) else value + os.sep


def require_regular(path: Path, label: str) -> Path:
    value = path.expanduser()
    if value.is_symlink() or not value.is_file():
        fail(f"{label} must be an existing regular file: {value}")
    return value.resolve(strict=True)


def path_is_within(path: Path, parent: Path) -> bool:
    try:
        path.resolve(strict=False).relative_to(parent.resolve(strict=False))
        return True
    except ValueError:
        return False


def _safe_symlink_target(path: Path, root: Path) -> str:
    target = os.readlink(path)
    if os.path.isabs(target):
        fail(f"absolute package symlink is forbidden: {path}")
    resolved = (path.parent / target).resolve(strict=False)
    if not path_is_within(resolved, root) or not os.path.lexists(resolved):
        fail(f"package symlink escapes or has no target: {path} -> {target}")
    return target


def inventory(root: Path) -> list[dict[str, Any]]:
    """Regenerate the managed-package inventory, excluding system.json."""

    result: list[dict[str, Any]] = []
    for current, directories, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        directories[:] = sorted(directories)
        files[:] = sorted(files)
        for name in [*directories, *files]:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if relative == "system.json":
                continue
            if path.is_symlink():
                target = _safe_symlink_target(path, root)
                payload = target.encode("utf-8")
                result.append({
                    "path": relative,
                    "kind": "symlink",
                    "size": len(payload),
                    "sha256": sha256_bytes(payload),
                    "target": target,
                })
            elif path.is_file():
                result.append({
                    "path": relative,
                    "kind": "regular",
                    "size": path.stat().st_size,
                    "sha256": sha256(path),
                })
            elif path.is_dir():
                continue
            else:
                fail(f"unsupported special file in package: {path}")
    return sorted(result, key=lambda entry: entry["path"])


def canonical_inventory(entries: Iterable[Mapping[str, Any]], label: str) -> list[dict[str, Any]]:
    """Return an in-memory comparison form for managed package inventories.

    The package schema permits ``target`` to be omitted for regular files.
    ``inventory`` represents that omission by leaving the key out, while
    package producers may serialize it as explicit JSON ``null``.  Those two
    forms have the same meaning for a regular file and are equivalent only
    for this comparison; the source manifest and the returned filesystem
    inventory are never rewritten.

    All other fields remain untouched, so unknown fields, duplicate rows,
    ordering, paths, kinds, sizes, and hashes remain strict.  Symlink targets
    are required and are compared byte-for-byte with the reconstructed
    inventory.
    """

    canonical: list[dict[str, Any]] = []
    for index, raw in enumerate(entries):
        if not isinstance(raw, Mapping):
            fail(f"{label}[{index}] is not an inventory object")
        entry = dict(raw)
        kind = entry.get("kind")
        if kind == "regular":
            if "target" in entry and entry["target"] is not None:
                fail(f"{label}[{index}] regular entry has an unexpected non-null target")
            # Comparison-only representation.  Do not alter manifest bytes or
            # the inventory returned by inventory().
            entry["target"] = None
        elif kind == "symlink":
            target = entry.get("target")
            if not isinstance(target, str) or not target:
                fail(f"{label}[{index}] symlink entry has an invalid target")
        canonical.append(entry)
    return canonical


def tree_identity(root: Path, *, include_content: bool = False) -> dict[str, Any]:
    """Return a bounded identity receipt for a source tree.

    Package trees are content-hashed through ``system.json``.  Instance trees
    can contain multi-gigabyte sparse disks, so the default offline receipt
    binds every path, type, size and allocated-block count and hashes ordinary
    control files.  ``--hash-large-state`` asks for content hashes for every
    file as a stronger, slower receipt.
    """

    rows: list[dict[str, Any]] = []
    for current, directories, files in os.walk(root, topdown=True, followlinks=False):
        directories[:] = sorted(directories)
        files[:] = sorted(files)
        for name in [*directories, *files]:
            path = Path(current) / name
            rel = path.relative_to(root).as_posix()
            if path.is_symlink():
                target = _safe_symlink_target(path, root)
                rows.append({"path": rel, "kind": "symlink", "target": target})
            elif path.is_file():
                stat = path.stat()
                row: dict[str, Any] = {
                    "path": rel,
                    "kind": "regular",
                    "size": stat.st_size,
                    "blocks": getattr(stat, "st_blocks", None),
                }
                if include_content or stat.st_size <= 64 * 1024 * 1024:
                    row["sha256"] = sha256(path)
                else:
                    row["content_hash"] = "omitted_large_file"
                rows.append(row)
            elif path.is_dir():
                continue
            else:
                fail(f"unsupported special file in tree: {path}")
    rows.sort(key=lambda row: row["path"])
    canonical = json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()
    return {
        "root": str(root),
        "entry_count": len(rows),
        "content_hash_mode": "all" if include_content else "control-files-and-metadata",
        "entries_sha256": sha256_bytes(canonical),
        "entries": rows,
    }


def package_file(package: Path, relative: str, label: str) -> Path:
    path = package / relative
    return require_regular(path, f"{label} ({relative})")


def _bound_provenance(manifest: Mapping[str, Any], package: Path, label: str) -> tuple[Path, dict[str, Any]]:
    key = f"{label}_source_provenance"
    record = manifest.get(key)
    if not isinstance(record, dict) or not isinstance(record.get("path"), str):
        fail(f"{label} provenance record is missing from system.json")
    relative = record["path"]
    if Path(relative).is_absolute() or any(part in ("", ".", "..") for part in Path(relative).parts):
        fail(f"{label} provenance path is unsafe: {relative!r}")
    path = package_file(package, relative, f"{label} provenance")
    actual = sha256(path)
    if record.get("sha256") != actual:
        fail(f"{label} provenance digest is not bound to package bytes")
    return path, read_json(path)


def _provenance_image_digest(guest: Mapping[str, Any], image_name: str, package: Path) -> tuple[str, Path]:
    images = guest.get("images")
    if not isinstance(images, dict) or not isinstance(images.get(image_name), dict):
        fail(f"guest provenance has no image record for {image_name}")
    record = images[image_name]
    relative = record.get("package_path")
    expected = record.get("sha256")
    if not isinstance(relative, str) or not isinstance(expected, str):
        fail(f"guest provenance image record is malformed for {image_name}")
    if relative != IMAGE_REL[image_name] or not SHA256_RE.fullmatch(expected):
        fail(f"guest provenance image path/digest is invalid for {image_name}")
    path = package_file(package, relative, f"guest image {image_name}")
    actual = sha256(path)
    if actual != expected:
        fail(f"guest image hash mismatch for {image_name}: {actual} != {expected}")
    return actual, path


def _require_aosp_digest(value: Any, label: str) -> str:
    if not isinstance(value, str) or not SHA256_RE.fullmatch(value.lower()):
        fail(f"{label} must be a SHA-256 digest")
    return value.lower()


def _validate_aosp_only_distribution(
    package: Path,
    guest: Mapping[str, Any],
    inventory_by_path: Mapping[str, Mapping[str, Any]],
    label: str,
) -> dict[str, Any]:
    """Validate the package-side AOSP-only proof produced by the packager.

    The Linux audit owns APK parsing and userdata inspection.  This validator
    binds that audit to the copied packager inputs and to every packaged image
    payload, matching the host loader's AOSP-only contract without attempting
    to inspect opaque ext4 image contents itself.
    """

    if guest.get("distribution_mode") != AOSP_ONLY_DISTRIBUTION_MODE:
        fail(f"{label} AOSP-only guest provenance must set distribution_mode={AOSP_ONLY_DISTRIBUTION_MODE}")
    if "google_bundle_sha256" not in guest or guest.get("google_bundle_sha256") is not None:
        fail(f"{label} AOSP-only guest provenance must set google_bundle_sha256 to null")
    if guest.get("development_without_google") is not False:
        fail(f"{label} AOSP-only guest provenance cannot use the engineering-only Google-free mode")
    if guest.get("play_store") is not False or guest.get("play_integrity") is not False:
        fail(f"{label} AOSP-only guest provenance must disable Google Play fields")
    root_route = guest.get("root_route")
    if not isinstance(root_route, str) or not root_route.startswith("meomeorootd broker with su"):
        fail(f"{label} AOSP-only guest provenance has an invalid root route")

    audit_relative = guest.get("distribution_audit_path")
    if audit_relative != AOSP_ONLY_AUDIT_REL:
        fail(f"{label} AOSP-only guest provenance must bind distribution_audit_path to {AOSP_ONLY_AUDIT_REL}")
    audit_sha = _require_aosp_digest(
        guest.get("distribution_audit_sha256"),
        f"{label} distribution_audit_sha256",
    )
    audit_entry = inventory_by_path.get(AOSP_ONLY_AUDIT_REL)
    if not isinstance(audit_entry, Mapping) or audit_entry.get("kind") != "regular":
        fail(f"{label} AOSP-only distribution audit is missing from the package inventory")
    if str(audit_entry.get("sha256", "")).lower() != audit_sha:
        fail(f"{label} AOSP-only distribution audit hash is not bound to package bytes")
    audit_path = package_file(package, AOSP_ONLY_AUDIT_REL, f"{label} AOSP-only distribution audit")
    if sha256(audit_path) != audit_sha:
        fail(f"{label} AOSP-only distribution audit hash does not match the file")
    audit = read_json(audit_path)

    if audit.get("schema") != AOSP_ONLY_AUDIT_SCHEMA:
        fail(f"{label} AOSP-only distribution audit has an unsupported schema")
    if audit.get("status") != "PASSED":
        fail(f"{label} AOSP-only distribution audit status must be PASSED")
    if audit.get("distribution_mode") != AOSP_ONLY_DISTRIBUTION_MODE:
        fail(f"{label} AOSP-only distribution audit distribution_mode must be AOSP_ONLY")
    if audit.get("google_bundle_status") != AOSP_ONLY_GOOGLE_BUNDLE_STATUS:
        fail(f"{label} AOSP-only distribution audit google_bundle_status must be EXCLUDED_FROM_BUILD")
    if "google_bundle_sha256" not in audit or audit.get("google_bundle_sha256") is not None:
        fail(f"{label} AOSP-only distribution audit google_bundle_sha256 must be null")
    for field in (
        "clean_source_checkout",
        "no_google_apks",
        "no_google_userdata",
        "no_userdata_accounts",
    ):
        if audit.get(field) is not True:
            fail(f"{label} AOSP-only distribution audit {field} must be true")
    for field in ("google_apk_count", "userdata_account_count"):
        value = audit.get(field)
        if isinstance(value, bool) or not isinstance(value, int) or value != 0:
            fail(f"{label} AOSP-only distribution audit {field} must be zero")
    google_packages = audit.get("google_package_names")
    if not isinstance(google_packages, list) or google_packages:
        fail(f"{label} AOSP-only distribution audit google_package_names must be an empty list")
    source_revision = audit.get("source_revision")
    if not isinstance(source_revision, str) or not source_revision or len(source_revision.encode("utf-8")) > 256:
        fail(f"{label} AOSP-only distribution audit source_revision must be a non-empty string")
    _require_aosp_digest(audit.get("source_tree_sha256"), f"{label} AOSP-only distribution audit source_tree_sha256")

    for path_key, hash_key, expected_relative, audit_key in AOSP_INPUT_BINDINGS:
        if guest.get(path_key) != expected_relative:
            fail(f"{label} AOSP-only guest provenance {path_key} must bind {expected_relative}")
        digest = _require_aosp_digest(guest.get(hash_key), f"{label} guest provenance {hash_key}")
        input_path = package_file(package, expected_relative, f"{label} {expected_relative}")
        if sha256(input_path) != digest:
            fail(f"{label} guest provenance {hash_key} is not bound to {expected_relative}")
        if _require_aosp_digest(audit.get(audit_key), f"{label} AOSP-only distribution audit {audit_key}") != digest:
            fail(f"{label} AOSP-only distribution audit {audit_key} is not bound to guest provenance")

    emulator_path_key = "emulator_inputs_path"
    emulator_hash_key = "emulator_inputs_sha256"
    emulator_relative = "provenance/guest/aosp-emulator-inputs.sha256"
    if guest.get(emulator_path_key) != emulator_relative:
        fail(f"{label} AOSP-only guest provenance {emulator_path_key} must bind {emulator_relative}")
    emulator_digest = _require_aosp_digest(
        guest.get(emulator_hash_key),
        f"{label} guest provenance {emulator_hash_key}",
    )
    emulator_path = package_file(package, emulator_relative, f"{label} {emulator_relative}")
    if sha256(emulator_path) != emulator_digest:
        fail(f"{label} guest provenance {emulator_hash_key} is not bound to {emulator_relative}")
    if _require_aosp_digest(
        audit.get("emulator_inputs_sha256"),
        f"{label} AOSP-only distribution audit emulator_inputs_sha256",
    ) != emulator_digest:
        fail(f"{label} AOSP-only distribution audit emulator_inputs_sha256 is not bound to guest provenance")

    raw_image_files = audit.get("guest_image_files")
    if not isinstance(raw_image_files, list) or not raw_image_files:
        fail(f"{label} AOSP-only distribution audit guest_image_files must be a non-empty list")
    audited_image_paths: dict[str, str] = {}
    source_properties = AOSP_IMAGE_ROOT + "source.properties"
    for index, record in enumerate(raw_image_files):
        if not isinstance(record, Mapping):
            fail(f"{label} AOSP-only distribution audit guest_image_files[{index}] is invalid")
        image_path = record.get("path")
        if not isinstance(image_path, str) or not image_path.startswith(AOSP_IMAGE_ROOT) or image_path == source_properties:
            fail(f"{label} AOSP-only distribution audit guest_image_files has an invalid image path")
        path_object = Path(image_path)
        if path_object.is_absolute() or any(part in ("", ".", "..") for part in path_object.parts):
            fail(f"{label} AOSP-only distribution audit guest_image_files has an unsafe image path")
        image_digest = _require_aosp_digest(
            record.get("sha256"),
            f"{label} AOSP-only distribution audit guest_image_files[{image_path}].sha256",
        )
        if image_path in audited_image_paths:
            fail(f"{label} AOSP-only distribution audit guest_image_files contains a duplicate path: {image_path}")
        entry = inventory_by_path.get(image_path)
        if not isinstance(entry, Mapping) or entry.get("kind") != "regular":
            fail(f"{label} AOSP-only distribution audit guest_image_files references a missing image file {image_path}")
        if str(entry.get("sha256", "")).lower() != image_digest:
            fail(f"{label} AOSP-only distribution audit guest_image_files hash is not bound to the package inventory for {image_path}")
        audited_image_paths[image_path] = image_digest

    package_image_paths = {
        path: str(entry.get("sha256", "")).lower()
        for path, entry in inventory_by_path.items()
        if path.startswith(AOSP_IMAGE_ROOT)
        and path != source_properties
        and entry.get("kind") == "regular"
    }
    if set(audited_image_paths) != set(package_image_paths):
        missing = sorted(set(package_image_paths) - set(audited_image_paths))
        unexpected = sorted(set(audited_image_paths) - set(package_image_paths))
        detail = []
        if missing:
            detail.append("missing " + ", ".join(missing[:4]))
        if unexpected:
            detail.append("unexpected " + ", ".join(unexpected[:4]))
        fail(f"{label} AOSP-only distribution audit guest_image_files must cover every packaged image payload ({'; '.join(detail)})")
    for image_path, image_digest in audited_image_paths.items():
        if package_image_paths[image_path] != image_digest:
            fail(f"{label} AOSP-only distribution audit guest_image_files hash changed for {image_path}")
    missing_names = sorted(
        AOSP_IMAGE_ROOT + name
        for name in AOSP_REQUIRED_IMAGE_NAMES
        if AOSP_IMAGE_ROOT + name not in audited_image_paths
    )
    if missing_names:
        fail(f"{label} AOSP-only distribution audit guest_image_files is missing: {', '.join(missing_names)}")

    return {
        "distribution_mode": AOSP_ONLY_DISTRIBUTION_MODE,
        "aosp_audit_path": str(audit_path),
        "aosp_audit_sha256": audit_sha,
        "aosp_image_paths": sorted(audited_image_paths),
    }


def validate_package(package_input: Path, label: str) -> dict[str, Any]:
    package = require_real_dir(package_input, label)
    manifest_path = package / "system.json"
    if manifest_path.is_symlink() or not manifest_path.is_file():
        fail(f"{label} has no regular system.json: {manifest_path}")
    if manifest_path.stat().st_size > MAX_MANIFEST_BYTES:
        fail(f"{label} system.json exceeds {MAX_MANIFEST_BYTES} bytes")
    manifest = read_json(manifest_path)
    if manifest.get("schema") != MANAGED_SYSTEM_SCHEMA:
        fail(f"{label} has unsupported managed-system schema: {manifest.get('schema')!r}")
    expected_fields = ("product", "product_id", "variant", "abi", "api_level", "release_id", "files")
    missing = [field for field in expected_fields if field not in manifest]
    if missing:
        fail(f"{label} system.json is missing fields: {missing}")
    if not isinstance(manifest["files"], list) or not manifest["files"]:
        fail(f"{label} system.json has no file inventory")
    actual_inventory = inventory(package)
    if canonical_inventory(actual_inventory, f"{label} reconstructed inventory") != canonical_inventory(
        manifest["files"], f"{label} system.json files"
    ):
        fail(f"{label} package inventory does not match system.json")
    inventory_by_path = {entry["path"]: entry for entry in actual_inventory}
    guest_path, guest = _bound_provenance(manifest, package, "guest")
    host_path, host = _bound_provenance(manifest, package, "host")
    if manifest.get("guest_source_provenance", {}).get("path") != GUEST_PROVENANCE_REL:
        fail(f"{label} guest provenance must use {GUEST_PROVENANCE_REL}")
    if manifest.get("host_source_provenance", {}).get("path") != HOST_PROVENANCE_REL:
        fail(f"{label} host provenance must use {HOST_PROVENANCE_REL}")
    if guest.get("schema") != "meomeoplayer.managed-android-guest-provenance.v1":
        fail(f"{label} guest provenance schema is invalid")
    if host.get("schema") != "meomeoplayer.managed-android-host-provenance.v1":
        fail(f"{label} host provenance schema is invalid")
    identity = {
        field: manifest.get(field)
        for field in ("product", "product_id", "variant", "abi", "api_level", "release_id")
    }
    for field in ("product", "product_id", "variant", "abi", "api_level"):
        if guest.get(field) not in (None, identity[field]):
            fail(f"{label} guest provenance {field} disagrees with system.json")
    image_hashes: dict[str, str] = {}
    image_paths: dict[str, str] = {}
    for name in IMAGE_REL:
        digest, path = _provenance_image_digest(guest, name, package)
        image_hashes[name] = digest
        image_paths[name] = str(path)
    host_engine = host.get("engine_path")
    if not isinstance(host_engine, str):
        fail(f"{label} host provenance has no engine_path")
    package_file(package, host_engine, f"{label} host engine")
    source_tag = guest.get("source_tag")
    manifest_commit = guest.get("manifest_commit")
    goldfish_commit = guest.get("goldfish_commit")
    for name, value in (("source_tag", source_tag), ("manifest_commit", manifest_commit), ("goldfish_commit", goldfish_commit)):
        if not isinstance(value, str) or not value:
            fail(f"{label} guest provenance has no {name}")
    google_status = guest.get("google_bundle_status")
    google_sha = guest.get("google_bundle_sha256")
    if guest.get("root_service") != "meomeorootd" or guest.get("root_client") != "su":
        fail(f"{label} root route is not the managed meomeorootd/su route")
    distribution: dict[str, Any]
    if google_status == AOSP_ONLY_GOOGLE_BUNDLE_STATUS:
        distribution = _validate_aosp_only_distribution(
            package,
            guest,
            inventory_by_path,
            label,
        )
    elif google_status == "PREBAKED_IN_GUEST" and isinstance(google_sha, str) and SHA256_RE.fullmatch(google_sha):
        # Keep the historical Google-containing package contract unchanged.
        distribution = {"distribution_mode": "GOOGLE_PREBAKED"}
    else:
        fail(f"{label} does not declare a valid prebaked Google bundle or explicit AOSP-only export")
    return {
        "label": label,
        "path": str(package),
        "manifest_path": str(manifest_path),
        "manifest_sha256": sha256(manifest_path),
        "manifest": manifest,
        "manifest_release_id": manifest["release_id"],
        "identity": identity,
        "guest_path": str(guest_path),
        "guest_provenance": guest,
        "guest_provenance_sha256": sha256(guest_path),
        "host_path": str(host_path),
        "host_provenance": host,
        "host_provenance_sha256": sha256(host_path),
        "inventory": actual_inventory,
        "inventory_by_path": inventory_by_path,
        "image_hashes": image_hashes,
        "image_paths": image_paths,
        "google_bundle_sha256": google_sha,
        **distribution,
        "source_tag": source_tag,
        "manifest_commit": manifest_commit,
        "goldfish_commit": goldfish_commit,
        "root_service": guest["root_service"],
        "root_client": guest["root_client"],
    }


def _image_inventory_sha256(entries: Sequence[Mapping[str, Any]]) -> str:
    """Match Swift's AndroidRuntime image-inventory identity calculation.

    The native lifecycle receipt records this digest in its canonical package
    snapshots.  It is intentionally the ordered manifest inventory identity,
    rather than a second read of multi-gigabyte image contents.
    """

    prefix = IMAGE_ROOT.as_posix()
    image_entries = [
        entry
        for entry in entries
        if isinstance(entry, Mapping)
        and isinstance(entry.get("path"), str)
        and (entry["path"] == prefix or entry["path"].startswith(prefix + "/"))
    ]
    records: list[str] = []
    for entry in sorted(image_entries, key=lambda row: str(row["path"])):
        path = entry.get("path")
        kind = entry.get("kind")
        size = entry.get("size")
        digest = entry.get("sha256")
        target = entry.get("target") or ""
        if (
            not isinstance(path, str)
            or not isinstance(kind, str)
            or isinstance(size, bool)
            or not isinstance(size, (int, float))
            or not isinstance(digest, str)
            or not isinstance(target, str)
        ):
            fail("candidate image inventory contains a malformed identity row")
        if isinstance(size, float) and not size.is_integer():
            fail("candidate image inventory has a non-integral file size")
        records.append("\x1f".join((path, kind, str(int(size)), digest.lower(), target)))
    return sha256_bytes("\n".join(records).encode("utf-8"))


def native_candidate_fingerprint(candidate: Mapping[str, Any]) -> dict[str, Any]:
    """Return the package identity that a native lifecycle receipt must bind.

    ``candidate`` normally comes directly from :func:`validate_package`; the
    package files are re-read here so a caller cannot pass a stale derived
    hash into the native receipt gate.
    """

    raw_path = candidate.get("path")
    if not isinstance(raw_path, str) or not raw_path:
        fail("candidate package has no path for native lifecycle binding")
    package = require_real_dir(Path(raw_path), "candidate package")
    manifest_path = package / "system.json"
    engine_relative = "emulator/emulator"
    adb_relative = "platform-tools/adb"
    host_provenance = candidate.get("host_provenance")
    if isinstance(host_provenance, Mapping) and isinstance(host_provenance.get("engine_path"), str):
        engine_relative = host_provenance["engine_path"]
    if Path(engine_relative).is_absolute() or any(part in ("", ".", "..") for part in Path(engine_relative).parts):
        fail("candidate host engine path is unsafe for native lifecycle binding")
    engine_path = package_file(package, engine_relative, "candidate host engine")
    adb_path = package_file(package, adb_relative, "candidate ADB")
    raw_inventory = candidate.get("inventory")
    if not isinstance(raw_inventory, list) or not raw_inventory:
        fail("candidate package has no validated inventory for native lifecycle binding")
    inventory_rows = [row for row in raw_inventory if isinstance(row, Mapping)]
    if len(inventory_rows) != len(raw_inventory):
        fail("candidate package inventory contains a malformed native lifecycle row")

    image_digests = candidate.get("image_hashes")
    if not isinstance(image_digests, Mapping):
        fail("candidate package has no validated guest image inventory")
    normalized_images: dict[str, str] = {}
    for image_name in IMAGE_REL:
        digest = image_digests.get(image_name)
        if not isinstance(digest, str) or not SHA256_RE.fullmatch(digest.lower()):
            fail(f"candidate package has no validated digest for image {image_name}")
        normalized_images[image_name] = digest.lower()

    fingerprint = {
        "root": str(package),
        "manifest_sha256": sha256(manifest_path),
        "engine_path": str(engine_path),
        "engine_sha256": sha256(engine_path),
        "adb_path": str(adb_path),
        "adb_sha256": sha256(adb_path),
        "image_path": str(package / IMAGE_ROOT),
        "image_sha256": _image_inventory_sha256(inventory_rows),
        "image_digests": normalized_images,
        "inventory_count": len(inventory_rows),
        "release_id": candidate.get("manifest_release_id"),
    }
    if not isinstance(fingerprint["release_id"], str) or not fingerprint["release_id"]:
        fail("candidate package has no release_id for native lifecycle binding")

    # The optional raw full-guest companion names the QEMU binary separately;
    # expose its candidate digest when the package inventory has that path.
    qemu_relative = "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"
    qemu_path = package / qemu_relative
    if qemu_path.is_file() and not qemu_path.is_symlink():
        fingerprint["qemu_path"] = str(qemu_path)
        fingerprint["qemu_sha256"] = sha256(qemu_path)
    return fingerprint


def _external_input_digest(source_input: Path) -> tuple[str, int, str]:
    """Match validate-meomeo-gms-bundle.py's directory input digest."""

    source = require_real_dir(source_input, "GMS bundle")
    records: list[dict[str, Any]] = []
    for current, directories, files in os.walk(source, topdown=True, followlinks=False):
        directories[:] = sorted(directories)
        files[:] = sorted(files)
        for name in [*directories, *files]:
            path = Path(current) / name
            relative = path.relative_to(source).as_posix()
            if path.is_symlink():
                target = _safe_symlink_target(path, source)
                payload = target.encode("utf-8")
                records.append({"path": relative, "kind": "symlink", "size": len(payload), "sha256": sha256_bytes(payload), "target": target})
            elif path.is_file():
                records.append({"path": relative, "kind": "regular", "size": path.stat().st_size, "sha256": sha256(path)})
            elif path.is_dir():
                continue
            else:
                fail(f"GMS bundle has an unsupported special file: {path}")
    payload = json.dumps(sorted(records, key=lambda row: row["path"]), sort_keys=True, separators=(",", ":")).encode()
    return sha256_bytes(payload), len(records), "directory"


def validate_gms_bundle(bundle_input: Path) -> dict[str, Any]:
    bundle = require_real_dir(bundle_input, "GMS bundle")
    contract = read_json(bundle / "bundle.json")
    if contract.get("schema") != 1 or contract.get("distribution") != "operator-provided":
        fail("GMS bundle.json must be the operator-provided schema=1 contract")
    packages = contract.get("packages")
    if not isinstance(packages, dict):
        fail("GMS bundle.json has no packages object")
    digest, entry_count, source_kind = _external_input_digest(bundle)
    expected_source = contract.get("source_sha256") or contract.get("source_image_sha256")
    # The prepared bundle's contract records the source image hash, while the
    # guest provenance records the complete operator-input digest.  Bind both
    # when present, but do not mistake the source image hash for the input
    # directory digest.
    roles: dict[str, dict[str, Any]] = {}
    for role in ("play_store", "gms_core", "gsf"):
        record = packages.get(role)
        if not isinstance(record, dict):
            fail(f"GMS bundle is missing role {role}")
        apk_name = record.get("apk")
        package_name = record.get("package")
        apk_hash = record.get("sha256")
        signer = record.get("signer_cert_sha256")
        if not all(isinstance(value, str) and value for value in (apk_name, package_name, apk_hash, signer)):
            fail(f"GMS bundle role {role} is missing apk/package/hash/signer")
        if not SHA256_RE.fullmatch(apk_hash) or not SHA256_RE.fullmatch(signer):
            fail(f"GMS bundle role {role} has an invalid digest")
        apk = require_regular(bundle / apk_name, f"GMS {role} APK")
        if sha256(apk) != apk_hash:
            fail(f"GMS {role} APK hash does not match bundle.json")
        roles[role] = {
            "package": package_name,
            "apk": apk_name,
            "sha256": apk_hash,
            "signer_cert_sha256": signer.lower(),
        }
    return {
        "path": str(bundle),
        "contract": contract,
        "source_sha256": digest,
        "source_sha256_in_contract": expected_source,
        "entry_count": entry_count,
        "source_kind": source_kind,
        "packages": roles,
    }


def read_protocol_contract(protocol_root_input: Path) -> dict[str, Any]:
    root = require_real_dir(protocol_root_input, "root protocol source")
    paths: dict[str, str] = {}
    for relative in ROOT_PROTOCOL_FILES:
        path = require_regular(root / relative, f"root protocol source {relative}")
        paths[relative] = sha256(path)
    header = (root / ROOT_PROTOCOL_HEADER).read_text(encoding="utf-8", errors="strict")
    version_match = ROOT_PROTOCOL_VERSION_RE.search(header)
    if version_match is None:
        fail("root protocol header has no kProtocolVersion")
    version = int(version_match.group(1))
    magic_ok = "MMRP" in header or all(letter in header for letter in ("'M'", "'R'", "'P'"))
    if version != 1 or "kMagic" not in header or not magic_ok:
        fail(f"unsupported managed root protocol source contract: version={version}")
    return {"root": str(root), "version": version, "files_sha256": paths, "source_only": True}


def _guest_tree_matches(expected: Mapping[str, Any], actual: Mapping[str, Any]) -> bool:
    """Return whether two validated packages have the same guest tree."""

    expected_entries = {
        row["path"]: row
        for row in expected["inventory"]
        if any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)
    }
    actual_entries = {
        row["path"]: row
        for row in actual["inventory"]
        if any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)
    }
    return expected_entries == actual_entries


def validate_offline_pair(
    base: Mapping[str, Any],
    candidate: Mapping[str, Any],
    host: Mapping[str, Any],
    gms: Mapping[str, Any] | None,
    protocol: Mapping[str, Any],
) -> dict[str, Any]:
    for field in ("product", "product_id", "variant", "abi", "api_level"):
        values = {base["identity"][field], candidate["identity"][field], host["identity"][field]}
        if len(values) != 1:
            fail(f"managed package family mismatch for {field}: {sorted(values, key=str)}")
    for field in ("source_tag", "manifest_commit", "goldfish_commit"):
        if base[field] != candidate[field]:
            fail(f"candidate changes pinned Android source identity {field}: {base[field]!r} -> {candidate[field]!r}")
    for image in ("kernel", "ramdisk"):
        if base["image_hashes"][image] != candidate["image_hashes"][image]:
            fail(f"candidate changes protected {image}; guest upgrade requires same kernel/ramdisk")
    if base["root_service"] != candidate["root_service"] or base["root_client"] != candidate["root_client"]:
        fail("candidate changes the managed root route")
    distribution_mode = base["distribution_mode"]
    if candidate["distribution_mode"] != distribution_mode or host["distribution_mode"] != distribution_mode:
        fail(
            "base, candidate, and protected host must use one distribution mode; "
            f"got {base['distribution_mode']!r}, {candidate['distribution_mode']!r}, {host['distribution_mode']!r}"
        )
    if distribution_mode == AOSP_ONLY_DISTRIBUTION_MODE:
        if gms is not None:
            fail("AOSP-only upgrade validation forbids a Google bundle input")
        distribution = {
            "mode": AOSP_ONLY_DISTRIBUTION_MODE,
            "audit_sha256": candidate.get("aosp_audit_sha256"),
            "google_bundle_source_sha256": None,
        }
    else:
        if gms is None:
            fail("Google-prebaked upgrade validation requires a Google bundle input")
        expected_gms = str(gms["source_sha256"])
        if base["google_bundle_sha256"] != expected_gms or candidate["google_bundle_sha256"] != expected_gms:
            fail("base/candidate GMS input is not the exact supplied bundle digest")
        if base["guest_provenance"].get("google_bundle_status") != "PREBAKED_IN_GUEST" or candidate["guest_provenance"].get("google_bundle_status") != "PREBAKED_IN_GUEST":
            fail("GMS continuity requires PREBAKED_IN_GUEST on both packages")
        distribution = {
            "mode": "GOOGLE_PREBAKED",
            "audit_sha256": None,
            "google_bundle_source_sha256": expected_gms,
        }
    # The ordinary upgrade path clones a host package that carries the
    # canonical base guest, then stages the candidate guest into that clone.
    # The combined-v4 validation path intentionally supplies the candidate as
    # both host and candidate so its new QEMU and guest are exercised together.
    # Accept exactly those two guest identities and reject every other host
    # guest tree; this keeps the compatibility baseline binding while making
    # the requested host+guest combination explicit.
    host_guest_source = next(
        (
            label
            for label, package in (("base", base), ("candidate", candidate))
            if _guest_tree_matches(package, host)
        ),
        None,
    )
    if host_guest_source is None:
        base_entries = {
            row["path"]: row
            for row in base["inventory"]
            if any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)
        }
        host_entries = {
            row["path"]: row
            for row in host["inventory"]
            if any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)
        }
        changed = sorted(set(base_entries) | set(host_entries))
        changed = [path for path in changed if base_entries.get(path) != host_entries.get(path)]
        fail(
            "protected host package guest does not match the canonical base or exact candidate "
            f"guest ({changed[:8]})"
        )
    if base["image_hashes"]["userdata"] == candidate["image_hashes"]["userdata"]:
        userdata_change = "unchanged"
    else:
        userdata_change = "candidate-present-but-never-copied"
    return {
        "family": {field: base["identity"][field] for field in ("product", "product_id", "variant", "abi", "api_level")},
        "source": {field: base[field] for field in ("source_tag", "manifest_commit", "goldfish_commit")},
        "kernel_sha256": base["image_hashes"]["kernel"],
        "ramdisk_sha256": base["image_hashes"]["ramdisk"],
        "vendor": {
            "base_sha256": base["image_hashes"]["vendor"],
            "candidate_sha256": candidate["image_hashes"]["vendor"],
            "same": base["image_hashes"]["vendor"] == candidate["image_hashes"]["vendor"],
            "policy": "candidate-vendor-is-bound-and-booted-from-the-clone; equality-with-base-is-recorded-not-required",
        },
        "userdata": {
            "base_sha256": base["image_hashes"]["userdata"],
            "candidate_sha256": candidate["image_hashes"]["userdata"],
            "policy": userdata_change,
            "candidate_copy_forbidden": True,
        },
        "distribution": distribution,
        "gms": (
            {
                "bundle_source_sha256": distribution["google_bundle_source_sha256"],
                "base_guest_sha256": base["google_bundle_sha256"],
                "candidate_guest_sha256": candidate["google_bundle_sha256"],
                "roles": gms["packages"],
            }
            if gms is not None
            else None
        ),
        "root_protocol": dict(protocol),
        "protected_host_guest_match": True,
        "protected_host_guest_source": host_guest_source,
    }


def _native_finite_number(value: Any, label: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        fail(f"native lifecycle proof {label} is not numeric")
    number = float(value)
    if not math.isfinite(number):
        fail(f"native lifecycle proof {label} is not finite")
    return number


def _native_integer(value: Any, label: str, *, minimum: int | None = None) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        fail(f"native lifecycle proof {label} must be an integer")
    if minimum is not None and value < minimum:
        fail(f"native lifecycle proof {label} must be at least {minimum}")
    return value


def _native_require_path(value: Any, expected: str, label: str) -> None:
    if not isinstance(value, str) or not value:
        fail(f"native lifecycle proof has no {label}")
    if Path(value).expanduser().resolve() != Path(expected).resolve():
        fail(f"native lifecycle proof {label} does not match the exact candidate package")


def _native_require_fingerprint(
    record: Mapping[str, Any],
    expected: Mapping[str, Any],
    label: str,
    *,
    required_fields: Sequence[str] = (
        "manifest_sha256",
        "engine_sha256",
        "adb_sha256",
        "image_sha256",
        "inventory_count",
    ),
) -> None:
    """Require every package fingerprint field emitted by the native test."""

    for field in required_fields:
        actual = record.get(field)
        expected_value = expected[field]
        if isinstance(expected_value, str):
            if not isinstance(actual, str) or actual.lower() != expected_value.lower():
                fail(f"native lifecycle proof {label}.{field} does not match the candidate package")
        elif actual != expected_value:
            fail(f"native lifecycle proof {label}.{field} does not match the candidate package")

    image_digests = record.get("image_digests")
    if image_digests is not None:
        if not isinstance(image_digests, Mapping) or {
            str(name): str(value).lower() for name, value in image_digests.items()
        } != expected["image_digests"]:
            fail(f"native lifecycle proof {label}.image_digests does not match the candidate package")


def _native_require_frame_progress(record: Mapping[str, Any], label: str) -> dict[str, Any]:
    """Require positive, internally consistent DisplayBridge frame progress."""

    published = _native_integer(record.get("published_frame_count"), f"{label}.published_frame_count", minimum=1)
    sequence_start = _native_integer(record.get("sequence_start"), f"{label}.sequence_start", minimum=0)
    sequence_end = _native_integer(record.get("sequence_end"), f"{label}.sequence_end", minimum=1)
    sequence_delta = _native_integer(record.get("sequence_delta"), f"{label}.sequence_delta", minimum=1)
    if sequence_end <= sequence_start or sequence_end - sequence_start != sequence_delta:
        fail(f"native lifecycle proof {label} sequence did not progress consistently")
    sequence_gaps = _native_integer(record.get("sequence_gap_count"), f"{label}.sequence_gap_count", minimum=0)
    if sequence_gaps != sequence_delta - published:
        fail(f"native lifecycle proof {label} published frame/gap counts disagree with sequence delta")
    interval_count = _native_integer(record.get("interval_sample_count"), f"{label}.interval_sample_count", minimum=1)
    first_arrival = _native_finite_number(record.get("first_arrival_uptime"), f"{label}.first_arrival_uptime")
    last_arrival = _native_finite_number(record.get("last_arrival_uptime"), f"{label}.last_arrival_uptime")
    if first_arrival <= 0 or last_arrival < first_arrival:
        fail(f"native lifecycle proof {label} frame arrival timestamps did not progress")
    return {
        "published_frame_count": published,
        "sequence_start": sequence_start,
        "sequence_end": sequence_end,
        "sequence_delta": sequence_delta,
        "sequence_gap_count": sequence_gaps,
        "interval_sample_count": interval_count,
        "first_arrival_uptime": first_arrival,
        "last_arrival_uptime": last_arrival,
    }


def validate_native_lifecycle_proof(proof_input: Path, candidate: Mapping[str, Any]) -> dict[str, Any]:
    """Validate the complete native Swift AndroidRuntime/DisplayBridge receipt.

    This gate deliberately consumes the final report only.  A report written
    while the XCTest is still in ``starting`` or ``home_settings_workload`` is
    useful for diagnostics but cannot authorize the clone validation.
    """

    proof_path = require_regular(proof_input, "native lifecycle proof")
    proof = read_json(proof_path)
    if proof.get("schema") != NATIVE_LIFECYCLE_PROOF_SCHEMA:
        fail(f"native lifecycle proof has unsupported schema: {proof.get('schema')!r}")
    if proof.get("status") != "passed" or proof.get("stage") != "complete":
        fail("native lifecycle proof is not a final passed/complete report")
    if proof.get("errors") not in (None, []):
        fail("native lifecycle proof contains errors")
    if "error" in proof and proof.get("error") not in (None, ""):
        fail("native lifecycle proof contains an error receipt")

    expected = native_candidate_fingerprint(candidate)
    package_path = proof.get("package_path")
    _native_require_path(package_path, expected["root"], "package_path")
    managed = proof.get("managed_system")
    if not isinstance(managed, Mapping):
        fail("native lifecycle proof has no managed_system receipt")
    _native_require_path(managed.get("engine_path"), expected["engine_path"], "managed_system.engine_path")
    _native_require_path(managed.get("image_path"), expected["image_path"], "managed_system.image_path")
    if managed.get("adb_path") is not None:
        _native_require_path(managed.get("adb_path"), expected["adb_path"], "managed_system.adb_path")
    if managed.get("release_id") != expected["release_id"]:
        fail("native lifecycle proof managed_system.release_id does not match the candidate package")
    # The current native report puts the complete image/ADB inventory
    # fingerprint in canonical_before/after.  managed_system predates that
    # projection and is required to carry the manifest/engine identity only;
    # any optional fields it emits are still checked when present.
    _native_require_fingerprint(
        managed,
        expected,
        "managed_system",
        required_fields=("manifest_sha256", "engine_sha256"),
    )

    canonical_before = proof.get("canonical_before")
    canonical_after = proof.get("canonical_after")
    if not isinstance(canonical_before, Mapping) or not isinstance(canonical_after, Mapping):
        fail("native lifecycle proof lacks complete canonical before/after snapshots")
    for label, snapshot in (("canonical_before", canonical_before), ("canonical_after", canonical_after)):
        _native_require_path(snapshot.get("root"), expected["root"], f"{label}.root")
        _native_require_fingerprint(snapshot, expected, label)
    if canonical_before != canonical_after:
        fail("native lifecycle proof canonical before/after fingerprints differ")

    claims = proof.get("claims")
    if not isinstance(claims, Mapping):
        fail("native lifecycle proof has no claims object")
    required_claims = (
        "managed_package_verified",
        "canonical_package_unchanged",
        "boot_fence_verified",
        "root_uid_zero",
        "frame_sequence_progressed",
        "angle_metal_hardware_verified",
        "no_software_renderer_observed",
        "runtime_exit_status_zero",
        "netsim_process_gone",
        "netsim_ini_removed",
    )
    for claim in required_claims:
        if claims.get(claim) is not True:
            fail(f"native lifecycle proof claim {claim} is not true")

    root = proof.get("root")
    if not isinstance(root, Mapping) or root.get("adb_uid") != 0 or root.get("is_root") is not True:
        fail("native lifecycle proof does not confirm ADB UID 0")

    configuration = proof.get("configuration")
    if not isinstance(configuration, Mapping):
        fail("native lifecycle proof has no configuration receipt")
    if configuration.get("graphics") != "host":
        fail("native lifecycle proof did not use the host graphics path")
    width = _native_integer(configuration.get("display_width"), "configuration.display_width", minimum=1)
    height = _native_integer(configuration.get("display_height"), "configuration.display_height", minimum=1)

    display = proof.get("display")
    if not isinstance(display, Mapping):
        fail("native lifecycle proof has no display receipt")
    display_transport = display.get("transport")
    if display_transport == "mmap":
        if display.get("uses_shared_memory") is not True:
            fail("native lifecycle proof does not confirm DisplayBridge MMAP/shared-memory transport")
        if claims.get("display_mmap_verified") is not True:
            fail("native lifecycle proof claim display_mmap_verified is not true")
    elif display_transport == "iosurface":
        if display.get("uses_iosurface") is not True:
            fail("native lifecycle proof does not confirm the native IOSurface transport")
        if claims.get("display_iosurface_verified") is not True:
            fail("native lifecycle proof claim display_iosurface_verified is not true")
    else:
        fail(
            f"native lifecycle proof has unsupported display transport: {display_transport!r}; "
            "expected MMAP/shared-memory or native IOSurface"
        )
    if display.get("width") != width or display.get("height") != height:
        fail("native lifecycle proof display dimensions disagree with its configuration")
    _native_integer(display.get("frame_sequence"), "display.frame_sequence", minimum=1)
    if _native_finite_number(display.get("fps"), "display.fps") <= 0:
        fail("native lifecycle proof display fps must be positive")
    if _native_finite_number(display.get("last_frame_arrival_uptime"), "display.last_frame_arrival_uptime") <= 0:
        fail("native lifecycle proof display has no frame arrival")

    graphics = proof.get("graphics_declaration")
    if not isinstance(graphics, Mapping) or graphics.get("backend") != "angle-metal":
        fail("native lifecycle proof does not declare ANGLE/Metal")
    environment = graphics.get("environment")
    if not isinstance(environment, Mapping):
        fail("native lifecycle proof has no ANGLE/Metal environment receipt")
    if environment.get("ANGLE_DEFAULT_PLATFORM") != "metal" or environment.get("ANDROID_EGL_ON_EGL") != "1":
        fail("native lifecycle proof did not select the ANGLE/Metal environment")

    renderer = proof.get("renderer_proof")
    if not isinstance(renderer, Mapping):
        fail("native lifecycle proof has no renderer proof")
    for field in ("hardware_evidence", "angle_evidence", "metal_evidence"):
        if renderer.get(field) is not True:
            fail(f"native lifecycle proof renderer {field} is not true")
    if renderer.get("software_markers") != []:
        fail("native lifecycle proof observed a software renderer marker")

    requested = _native_finite_number(proof.get("duration_requested_seconds"), "duration_requested_seconds")
    if requested < MIN_NATIVE_WORKLOAD_SECONDS:
        fail(f"native lifecycle proof requested duration must be at least {MIN_NATIVE_WORKLOAD_SECONDS:.0f} seconds")
    elapsed_total = proof.get("elapsed_seconds")
    if elapsed_total is not None and _native_finite_number(elapsed_total, "elapsed_seconds") < requested:
        fail("native lifecycle proof total elapsed time is shorter than its requested duration")

    workload = proof.get("workload")
    if not isinstance(workload, Mapping):
        fail("native lifecycle proof has no completed workload receipt")
    workload_requested = _native_finite_number(workload.get("requested_duration_seconds"), "workload.requested_duration_seconds")
    workload_elapsed = _native_finite_number(workload.get("duration_seconds"), "workload.duration_seconds")
    if workload_requested < MIN_NATIVE_WORKLOAD_SECONDS or workload_elapsed < MIN_NATIVE_WORKLOAD_SECONDS:
        fail(f"native lifecycle proof actual workload must be at least {MIN_NATIVE_WORKLOAD_SECONDS:.0f} seconds")
    if workload_elapsed < workload_requested or workload_requested < requested:
        fail("native lifecycle proof workload duration is shorter than its requested duration")
    expected_workload_transport = {
        "mmap": "native DisplayBridge MMAP",
        "iosurface": "native DisplayBridge IOSurface",
    }[display_transport]
    if workload.get("transport") != expected_workload_transport or workload.get("online_games") is not False:
        fail(f"native lifecycle proof workload does not confirm the native {display_transport} Home/Settings path")
    contexts = workload.get("contexts")
    if not isinstance(contexts, list) or not {item.get("name") for item in contexts if isinstance(item, Mapping)}.issuperset({"home", "settings"}):
        fail("native lifecycle proof workload did not visit both Home and Settings")
    workload_frames = workload.get("frame_arrival")
    if not isinstance(workload_frames, Mapping):
        fail("native lifecycle proof workload has no frame-arrival receipt")
    normalized_workload_frames = _native_require_frame_progress(workload_frames, "workload.frame_arrival")
    if display_transport == "iosurface":
        pixel_probe = workload.get("pixel_probe")
        if not isinstance(pixel_probe, Mapping):
            fail("native lifecycle proof IOSurface workload has no bounded pixel probe")
        sample_count = _native_integer(pixel_probe.get("sample_count"), "workload.pixel_probe.sample_count", minimum=1)
        nonzero_count = _native_integer(
            pixel_probe.get("nonzero_sample_count"),
            "workload.pixel_probe.nonzero_sample_count",
            minimum=1,
        )
        if nonzero_count > sample_count:
            fail("native lifecycle proof IOSurface pixel probe counts are inconsistent")

    progress = proof.get("progress")
    if not isinstance(progress, Mapping):
        fail("native lifecycle proof has no progress receipt")
    progress_elapsed = _native_finite_number(progress.get("elapsed_seconds"), "progress.elapsed_seconds")
    progress_requested = _native_finite_number(progress.get("requested_duration_seconds"), "progress.requested_duration_seconds")
    if progress_elapsed < MIN_NATIVE_WORKLOAD_SECONDS or progress_requested < MIN_NATIVE_WORKLOAD_SECONDS:
        fail(f"native lifecycle proof progress must cover at least {MIN_NATIVE_WORKLOAD_SECONDS:.0f} seconds")
    # Progress snapshots are emitted every 30 seconds while the native test
    # is running.  The final workload receipt is authoritative, so the last
    # progress snapshot may legitimately precede the requested endpoint.
    if progress_elapsed > workload_elapsed:
        fail("native lifecycle proof progress elapsed time exceeds completed workload")
    if progress.get("online_games") is not False:
        fail("native lifecycle proof progress does not identify the bounded offline workload")
    progress_frames = progress.get("frame_arrival")
    if not isinstance(progress_frames, Mapping):
        fail("native lifecycle proof progress has no frame-arrival receipt")
    normalized_progress_frames = _native_require_frame_progress(progress_frames, "progress.frame_arrival")

    cleanup = proof.get("cleanup")
    if not isinstance(cleanup, Mapping):
        fail("native lifecycle proof has no cleanup receipt")
    if cleanup.get("errors") != []:
        fail("native lifecycle proof cleanup contains errors")
    for field in ("runtime_stopped", "runtime_reset", "runtime_removed", "runtime_log_preserved"):
        if cleanup.get(field) is not True:
            fail(f"native lifecycle proof cleanup.{field} is not true")
    if isinstance(cleanup.get("runtime_exit_status"), bool) or cleanup.get("runtime_exit_status") != 0:
        fail("native lifecycle proof cleanup runtime exit status is not integer 0")
    netsim = cleanup.get("netsim_cleanup")
    if not isinstance(netsim, Mapping) or netsim.get("observed") is not True:
        fail("native lifecycle proof has no observed netsim cleanup receipt")
    if netsim.get("process_gone") is not True or netsim.get("ini_removed") is not True:
        fail("native lifecycle proof netsim cleanup did not remove the owned process and ini")
    if netsim.get("forced") is not False:
        fail("native lifecycle proof netsim cleanup was not cleanly observed")
    if not isinstance(netsim.get("ini_path"), str) or not netsim.get("ini_path"):
        fail("native lifecycle proof netsim cleanup has no ini path")

    diagnostics = proof.get("diagnostics_after_stop")
    if not isinstance(diagnostics, Mapping):
        fail("native lifecycle proof has no post-stop diagnostics receipt")
    # The native test separates engine/runtime diagnostics from unrelated
    # host crash reports.  The upgrade gate proves the former are empty and
    # does not turn an unrelated host report into an emulator-crash claim.
    for field in ("new_engine_reports", "new_runtime_artifacts"):
        if diagnostics.get(field) != []:
            fail(f"native lifecycle proof reports new engine/runtime diagnostics in {field}")

    return {
        "path": str(proof_path),
        "manifest_sha256": expected["manifest_sha256"],
        "package_path": expected["root"],
        "status": "passed",
        "schema": proof["schema"],
        "shape": NATIVE_LIFECYCLE_PROOF_SHAPE,
        "managed_package": {
            "fingerprint": {
                key: expected[key]
                for key in ("manifest_sha256", "engine_sha256", "adb_sha256", "image_sha256", "inventory_count")
            },
            "image_digests": expected["image_digests"],
            "canonical_unchanged": True,
        },
        "workload": {
            "requested_seconds": workload_requested,
            "elapsed_seconds": workload_elapsed,
            "frame_arrival": normalized_workload_frames,
            "progress_frame_arrival": normalized_progress_frames,
        },
        "cleanup": {
            "runtime_exit_status": 0,
            "netsim_process_gone": True,
            "netsim_ini_removed": True,
            "new_engine_reports": [],
        },
    }


def _validate_full_guest_proof(
    proof_input: Path,
    candidate: Mapping[str, Any],
    *,
    companion: bool = False,
    minimum_seconds: float = MIN_FRESH_BOOT_SECONDS,
) -> dict[str, Any]:
    proof_path = require_regular(proof_input, "fresh-boot proof")
    proof = read_json(proof_path)
    if proof.get("schema") != FULL_GUEST_PROOF_SCHEMA:
        fail(f"fresh-boot proof has unsupported schema: {proof.get('schema')!r}")

    # The full helper reports observations rather than a synthetic status
    # field.  Require the complete report shape so a boot-only or interrupted
    # report cannot be mistaken for a passed 900-second proof.
    if proof.get("errors") != []:
        fail("full-guest proof contains errors or lacks an empty errors list")
    managed_package = proof.get("managed_package")
    if not isinstance(managed_package, Mapping):
        fail("full-guest proof has no managed_package receipt")
    guest_assertions = proof.get("guest_assertions")
    if not isinstance(guest_assertions, Mapping) or guest_assertions.get("boot_completed") is not True:
        fail("full-guest proof does not confirm boot completion")

    def finite_number(value: Any, label: str) -> float:
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            fail(f"full-guest proof {label} is not numeric")
        number = float(value)
        if not math.isfinite(number):
            fail(f"full-guest proof {label} is not finite")
        return number

    def require_zero_exit(value: Any, label: str) -> None:
        if isinstance(value, bool) or not isinstance(value, int) or value != 0:
            fail(f"full-guest proof {label} must be integer 0")

    requested_seconds = finite_number(proof.get("duration_requested_seconds"), "duration_requested_seconds")
    if requested_seconds < minimum_seconds:
        fail(f"full-guest proof requested duration must be at least {minimum_seconds:.0f} seconds")

    soak = proof.get("soak")
    if not isinstance(soak, Mapping):
        fail("full-guest proof has no soak receipt")
    if soak.get("completed") is not True:
        fail("full-guest proof soak is not completed")
    target_seconds = finite_number(soak.get("target_seconds"), "soak.target_seconds")
    elapsed_seconds = finite_number(soak.get("elapsed_seconds"), "soak.elapsed_seconds")
    if target_seconds < minimum_seconds:
        fail(f"full-guest proof soak target must be at least {minimum_seconds:.0f} seconds")
    if elapsed_seconds < minimum_seconds or elapsed_seconds < target_seconds or elapsed_seconds < requested_seconds:
        fail(
            f"full-guest proof soak elapsed_seconds is shorter than the requested/target {minimum_seconds:.0f}-second run: "
            f"elapsed={elapsed_seconds:g}, target={target_seconds:g}, requested={requested_seconds:g}"
        )

    counters = proof.get("counters")
    if not isinstance(counters, Mapping):
        fail("full-guest proof has no counters receipt")
    frames = finite_number(soak.get("frames"), "soak.frames")
    rgb_frames = finite_number(soak.get("nonzero_rgb_frames"), "soak.nonzero_rgb_frames")
    if frames <= 0:
        fail("full-guest proof soak frames must be positive")
    if rgb_frames <= 0:
        fail("full-guest proof soak nonzero_rgb_frames must be positive")
    counter_frames = finite_number(counters.get("frames"), "counters.frames")
    counter_rgb_frames = finite_number(counters.get("nonzero_rgb_frames"), "counters.nonzero_rgb_frames")
    if counter_frames != frames or counter_rgb_frames != rgb_frames:
        fail("full-guest proof soak and counters frame receipts disagree")
    rpc_errors = finite_number(soak.get("rpc_errors"), "soak.rpc_errors")
    counter_rpc_errors = finite_number(counters.get("rpc_errors"), "counters.rpc_errors")
    if rpc_errors != 0 or counter_rpc_errors != 0:
        fail("full-guest proof reports gRPC errors during the soak")
    if counter_rpc_errors != rpc_errors:
        fail("full-guest proof soak and counters RPC error receipts disagree")

    shutdown = proof.get("shutdown")
    if not isinstance(shutdown, Mapping):
        fail("full-guest proof has no shutdown receipt")
    require_zero_exit(shutdown.get("engine_exit_code"), "shutdown.engine_exit_code")
    if shutdown.get("clean_exit_zero") is not True:
        fail("full-guest proof does not confirm a clean zero-exit shutdown")

    cleanup = proof.get("cleanup")
    if not isinstance(cleanup, Mapping):
        fail("full-guest proof has no cleanup completion receipt")
    completed_at = cleanup.get("completed_at")
    if not isinstance(completed_at, str) or not completed_at.strip():
        fail("full-guest proof cleanup receipt has no completed_at timestamp")
    require_zero_exit(cleanup.get("engine_exit_code"), "cleanup.engine_exit_code")
    if cleanup.get("canonical_mutated") is not False or cleanup.get("owned_avd_mutated") is not False:
        fail("full-guest proof cleanup reports canonical or owned AVD mutation")

    candidate_manifest_sha = managed_package.get("manifest_sha256")
    if not companion and candidate_manifest_sha != candidate["manifest_sha256"]:
        fail("fresh-boot proof is not bound to the exact candidate system.json")
    candidate_path = managed_package.get("package")
    if not isinstance(candidate_path, str) or not candidate_path:
        fail("full-guest proof has no managed package path")
    if not companion and Path(candidate_path).expanduser().resolve() != Path(candidate["path"]).resolve():
        fail("fresh-boot proof names a different candidate package")
    canonical_check = proof.get("canonical_immutability_check") if isinstance(proof.get("canonical_immutability_check"), Mapping) else {}
    canonical_mutated = proof.get("canonical_mutated") is True or cleanup.get("canonical_mutated") is True
    if not canonical_check:
        fail("existing full-guest proof has no canonical immutability receipt")
    canonical_stable = (
        canonical_check.get("canonical_manifest_unchanged") is True
        and canonical_check.get("canonical_qemu_unchanged") is True
    )
    if managed_package.get("installed") is not False:
        fail("full-guest proof does not confirm installed=false")
    installed = proof.get("installed") is True or managed_package.get("installed") is True
    if canonical_mutated or not canonical_stable or installed:
        fail("fresh-boot proof reports canonical mutation or installation")
    return {
        "path": str(proof_path),
        "manifest_sha256": candidate["manifest_sha256"] if companion else candidate_manifest_sha,
        # This is the validator's derived result; the external full-helper
        # report deliberately has no status field.
        "status": "passed",
        "schema": proof.get("schema"),
        "shape": "full-guest-shutdown-regression-companion" if companion else "full-guest-shutdown-regression",
        "canonical_immutability_checked": True,
        "soak": {
            "requested_seconds": requested_seconds,
            "target_seconds": target_seconds,
            "elapsed_seconds": elapsed_seconds,
            "frames": frames,
            "nonzero_rgb_frames": rgb_frames,
            "rpc_errors": rpc_errors,
        },
        "shutdown": {"engine_exit_code": 0, "clean_exit_zero": True},
        "cleanup": {"completed_at": completed_at, "engine_exit_code": 0},
    }


def validate_fresh_boot_proof(proof_input: Path, candidate: Mapping[str, Any]) -> dict[str, Any]:
    """Accept the original fullguest proof or the complete native receipt."""

    proof_path = require_regular(proof_input, "fresh-boot proof")
    proof = read_json(proof_path)
    if proof.get("schema") == NATIVE_LIFECYCLE_PROOF_SCHEMA:
        return validate_native_lifecycle_proof(proof_path, candidate)
    return _validate_full_guest_proof(proof_path, candidate)


def validate_fresh_boot_companion_receipt(
    proof_input: Path,
    candidate: Mapping[str, Any],
) -> dict[str, Any]:
    """Validate an optional raw fullguest Store/Home/root companion.

    The fullguest helper runs from a disposable package clone.  Its
    ``managed_package`` manifest and QEMU hashes therefore describe that raw
    clone and are intentionally allowed to differ from the candidate package.
    The receipt must still bind its ``source`` package and manifest, including
    the candidate's image inventory and host engine inventory, to the exact
    candidate supplied to this validator.
    """

    proof_path = require_regular(proof_input, "fresh-boot companion receipt")
    proof = read_json(proof_path)
    if proof.get("schema") != FULL_GUEST_PROOF_SCHEMA:
        fail("fresh-boot companion receipt must use the full-guest proof schema")
    result = _validate_full_guest_proof(
        proof_path,
        candidate,
        companion=True,
        minimum_seconds=MIN_COMPANION_RECEIPT_SECONDS,
    )
    expected = native_candidate_fingerprint(candidate)

    source = proof.get("source")
    if not isinstance(source, Mapping):
        fail("fresh-boot companion receipt has no source package binding")
    _native_require_path(source.get("system"), expected["root"], "companion source.system")
    _native_require_path(source.get("manifest"), str(Path(expected["root"]) / "system.json"), "companion source.manifest")
    if source.get("manifest_sha256") != expected["manifest_sha256"]:
        fail("fresh-boot companion receipt source manifest does not match the candidate")
    if source.get("file_count") != expected["inventory_count"]:
        fail("fresh-boot companion receipt source inventory count does not match the candidate")
    if source.get("read_only") is not True or source.get("guest_entries_unchanged") is not True:
        fail("fresh-boot companion receipt does not prove an unchanged candidate guest")

    # The raw helper records the candidate's QEMU hash in source and the
    # disposable clone's hash in managed_package.  Bind only the source hash;
    # a clone codesign/header hash difference is expected and is covered by
    # the candidate manifest plus the fullguest canonical immutability proof.
    if "qemu" in source or "qemu_sha256" in source:
        if "qemu_sha256" not in expected:
            fail("fresh-boot companion receipt names a QEMU binary absent from the candidate inventory")
        _native_require_path(source.get("qemu"), expected["qemu_path"], "companion source.qemu")
        if source.get("qemu_sha256") != expected["qemu_sha256"]:
            fail("fresh-boot companion receipt source QEMU does not match the candidate")
        if proof.get("managed_package", {}).get("source_qemu_sha256") != expected["qemu_sha256"]:
            fail("fresh-boot companion receipt source_qemu_sha256 does not match the candidate")
    source_engine = source.get("engine") or source.get("engine_path")
    if source_engine is not None:
        _native_require_path(source_engine, expected["engine_path"], "companion source.engine")
    if source.get("engine_sha256") is not None and source.get("engine_sha256") != expected["engine_sha256"]:
        fail("fresh-boot companion receipt source engine does not match the candidate")

    # If a producer supplies explicit image inventory rows, validate them.  The
    # raw fullguest shape currently relies on source.manifest_sha256 for this
    # binding, so absence of this optional projection remains compatible with
    # that producer while a mismatching projection fails closed.
    source_images = source.get("images")
    if source_images is not None:
        if not isinstance(source_images, Mapping):
            fail("fresh-boot companion receipt source images are malformed")
        for image_name, expected_digest in expected["image_digests"].items():
            record = source_images.get(image_name)
            if not isinstance(record, Mapping):
                fail(f"fresh-boot companion receipt is missing source image {image_name}")
            package_record = record.get("package") if isinstance(record.get("package"), Mapping) else record
            if package_record.get("sha256") != expected_digest:
                fail(f"fresh-boot companion receipt source image {image_name} does not match the candidate")

    guest_assertions = proof.get("guest_assertions")
    if not isinstance(guest_assertions, Mapping):
        fail("fresh-boot companion receipt has no guest assertions")
    if guest_assertions.get("uid0") is not True:
        fail("fresh-boot companion receipt does not confirm root UID 0")
    if guest_assertions.get("play_store_present") is not True:
        fail("fresh-boot companion receipt does not confirm Store presence")
    play_store_paths = guest_assertions.get("play_store_paths")
    if not isinstance(play_store_paths, str) or not play_store_paths.strip():
        fail("fresh-boot companion receipt has no Store package path")
    if guest_assertions.get("default_home_component") != "dev.meomeoplayer.home/.MainActivity":
        fail("fresh-boot companion receipt does not confirm the managed Home component")
    if isinstance(guest_assertions.get("default_home_exit"), bool) or guest_assertions.get("default_home_exit") != 0:
        fail("fresh-boot companion receipt Home assertion did not exit zero")
    identity = guest_assertions.get("id")
    if not isinstance(identity, str) or UID_RE.search(identity) is None or parse_uid(identity) != 0:
        fail("fresh-boot companion receipt identity is not UID 0")

    shutdown = proof.get("shutdown")
    if not isinstance(shutdown, Mapping):
        fail("fresh-boot companion receipt has no shutdown diagnostics")
    for field in ("engine_related_diagnostic_reports", "new_diagnostic_reports"):
        if shutdown.get(field) != []:
            fail(f"fresh-boot companion receipt reports engine diagnostics in {field}")
    if shutdown.get("no_engine_related_ips") is not True or shutdown.get("no_new_ips") is not True:
        fail("fresh-boot companion receipt does not prove a crash-free shutdown")

    result["companion_store_home_root_asserted"] = True
    result["candidate_source_bound"] = {
        "manifest_sha256": expected["manifest_sha256"],
        "engine_sha256": expected["engine_sha256"],
        "image_digests": expected["image_digests"],
        "qemu_sha256": expected.get("qemu_sha256"),
    }
    return result


def assert_private_ports(ports: Sequence[int]) -> None:
    if len(set(ports)) != len(ports):
        fail("console, gRPC, ADB and ADB-server ports must be distinct")
    for port in ports:
        if not 1024 <= port <= 65535:
            fail(f"private port is outside 1024..65535: {port}")


def port_available(port: int) -> bool:
    import socket
    for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        sock = socket.socket(socket.AF_INET, kind)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("127.0.0.1", port))
        except OSError:
            return False
        finally:
            sock.close()
    return True


def clone_with_apfs(source_input: Path, destination_input: Path) -> Path:
    """Clone one complete tree with APFS copy-on-write and atomic publish."""

    if platform.system() != "Darwin":
        fail("real clone validation requires macOS/APFS; refusing a non-APFS copy")
    source = require_real_dir(source_input, "APFS clone source")
    destination = Path(os.path.abspath(os.fspath(destination_input.expanduser())))
    if os.path.lexists(destination):
        fail(f"clone destination already exists or is a symlink: {destination}")
    if path_is_within(source, destination) or path_is_within(destination, source):
        fail(f"clone source/destination overlap: {source} -> {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging_parent = destination.parent / f".{destination.name}.{uuid.uuid4().hex}.staging"
    staging_parent.mkdir(mode=0o700)
    try:
        result = subprocess.run(["/bin/cp", "-cR", str(source), str(staging_parent)], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode != 0:
            fail(f"cp -cR APFS clone failed: {result.stdout[-2000:]}")
        staged = staging_parent / source.name
        if not staged.is_dir() or staged.is_symlink():
            fail("cp -cR did not produce the expected clone directory")
        os.replace(staged, destination)
        return destination
    except Exception:
        shutil.rmtree(staging_parent, ignore_errors=True)
        raise
    finally:
        shutil.rmtree(staging_parent, ignore_errors=True)


def copy_apfs_file(source: Path, destination: Path) -> None:
    """Copy one candidate file into a staged package without mutating source."""

    if platform.system() != "Darwin":
        fail("candidate guest replacement requires macOS/APFS copy-on-write")
    source = require_regular(source, "candidate guest file")
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.unlink(missing_ok=True)
    result = subprocess.run(["/bin/cp", "-cP", str(source), str(destination)], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode != 0:
        fail(f"candidate APFS file copy failed for {source}: {result.stdout[-2000:]}")


def _remove_guest_files(package: Path, paths: Iterable[str]) -> None:
    for relative in paths:
        path = package / relative
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.is_dir():
            shutil.rmtree(path)


def stage_candidate_guest(host_package: Path, candidate_package: Path, destination: Path, base: Mapping[str, Any], candidate: Mapping[str, Any]) -> dict[str, Any]:
    """Replace only guest content in a cloned host package.

    Candidate ``userdata.img`` is intentionally rejected as a copy source.
    The host package's seed userdata remains present for completeness, but the
    cloned AVD's ``disk.dataPartition.path`` always points at cloned D53 data.
    """

    host_entries = {row["path"]: row for row in inventory(destination)}
    candidate_guest_entries = {row["path"]: row for row in candidate["inventory"] if any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)}
    host_guest_paths = {path for path in host_entries if any(path.startswith(prefix) for prefix in GUEST_PREFIXES)}
    candidate_userdata = IMAGE_REL["userdata"]
    skipped: list[str] = []
    removed: list[str] = []
    copied: list[str] = []
    for relative in sorted(host_guest_paths - set(candidate_guest_entries)):
        if relative == candidate_userdata:
            continue
        _remove_guest_files(destination, [relative])
        removed.append(relative)
    for relative, entry in sorted(candidate_guest_entries.items()):
        if relative == candidate_userdata:
            skipped.append(relative)
            continue
        source = candidate_package / relative
        destination_file = destination / relative
        if entry.get("kind") == "symlink":
            target = _safe_symlink_target(source, candidate_package)
            destination_file.unlink(missing_ok=True)
            destination_file.parent.mkdir(parents=True, exist_ok=True)
            destination_file.symlink_to(target)
        elif entry.get("kind") == "regular":
            copy_apfs_file(source, destination_file)
        else:
            fail(f"unsupported candidate guest inventory kind for {relative}")
        copied.append(relative)
    if candidate_userdata not in host_guest_paths:
        fail("protected host package has no seed userdata image to leave in place")
    stage_receipt = {
        "schema": "meomeoplayer.managed-guest-upgrade-staged.v1",
        "base_manifest_sha256": base["manifest_sha256"],
        "candidate_manifest_sha256": candidate["manifest_sha256"],
        "host_package_path": str(host_package),
        "candidate_package_path": str(candidate_package),
        "copied_guest_paths": copied,
        "removed_guest_paths": removed,
        "skipped_candidate_paths": skipped,
        "candidate_userdata_copy_forbidden": True,
        "candidate_vendor_sha256": candidate["image_hashes"]["vendor"],
        "staged_vendor_sha256": sha256(destination / IMAGE_REL["vendor"]),
        "staged_userdata_sha256": sha256(destination / candidate_userdata),
        "staged_userdata_source": "protected-host-seed-only",
    }
    if stage_receipt["staged_vendor_sha256"] != stage_receipt["candidate_vendor_sha256"]:
        fail("staged vendor image does not match candidate vendor provenance")
    if skipped != [candidate_userdata]:
        fail(f"candidate userdata was not explicitly skipped: {skipped}")
    return stage_receipt


def rewrite_key_value_file(path: Path, values: Mapping[str, str], separator: str = "=") -> None:
    original = path.read_text(encoding="utf-8", errors="replace") if path.exists() else ""
    found: set[str] = set()
    lines: list[str] = []
    for line in original.splitlines():
        match = re.match(r"^\s*([^#=]+?)\s*=", line)
        key = match.group(1).strip() if match else None
        if key in values:
            lines.append(f"{key}{separator}{values[key]}")
            found.add(key)
        else:
            lines.append(line)
    for key, value in values.items():
        if key not in found:
            lines.append(f"{key}{separator}{value}")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def prepare_avd_clone(instance_clone: Path, package_clone: Path, console_port: int, grpc_port: int) -> dict[str, Any]:
    avd_home = instance_clone / "avd-home"
    if not avd_home.is_dir():
        fail(f"cloned instance has no avd-home: {avd_home}")
    avds = sorted(path for path in avd_home.glob("*.avd") if path.is_dir() and not path.is_symlink())
    if len(avds) != 1:
        fail(f"expected exactly one cloned AVD, found {len(avds)}")
    avd = avds[0]
    for lock in sorted(avd.rglob("*.lock")):
        if lock.is_symlink() or lock.is_file():
            lock.unlink()
        elif lock.is_dir():
            shutil.rmtree(lock)
    name = f"upgrade_{uuid.uuid4().hex[:16]}"
    image_root = package_clone / IMAGE_ROOT
    values = {
        "AvdId": name,
        "avd.name": name,
        "avd.id": name,
        "avd.ini.displayname": "MeoMeo guest upgrade clone",
        "disk.dataPartition.path": str(avd / "userdata-qemu.img"),
        "disk.cachePartition.path": str(avd / "cache.img"),
        "disk.encryptionKeyPartition.path": str(avd / "encryptionkey.img"),
        "android.sdk.root": str(package_clone),
        "android.avd.home": str(avd_home),
        "image.sysdir.1": f"{IMAGE_ROOT.as_posix()}/",
        "kernel.path": str(image_root / "kernel-ranchu"),
        "disk.ramdisk.path": str(image_root / "ramdisk.img"),
        "disk.systemPartition.initPath": str(image_root / "system.img"),
        "disk.vendorPartition.initPath": str(image_root / "vendor.img"),
    }
    rewrite_key_value_file(avd / "config.ini", values, "=")
    rewrite_key_value_file(avd / "hardware-qemu.ini", values, " = ")
    for old in avd_home.glob("*.ini"):
        old.unlink(missing_ok=True)
    (avd_home / f"{name}.ini").write_text(f"avd.ini.encoding=UTF-8\npath={avd}\ntarget=android-36\n", encoding="utf-8")
    return {"avd_home": str(avd_home), "avd": str(avd), "avd_name": name, "console_port": console_port, "grpc_port": grpc_port}


def run_command(args: Sequence[str], *, env: Mapping[str, str] | None = None, timeout: float = 30.0, check: bool = False) -> subprocess.CompletedProcess[str]:
    try:
        result = subprocess.run(list(args), env=dict(env) if env else None, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        if check:
            fail(f"command failed to run: {' '.join(args)}: {error}")
        raise
    if check and result.returncode != 0:
        fail(f"command failed ({result.returncode}): {' '.join(args)}\n{result.stdout[-2000:]}")
    return result


def require_executable(path_input: Path | str, label: str) -> Path:
    """Resolve an executable without treating a Homebrew symlink as input."""

    candidate = Path(path_input).expanduser()
    if not candidate.is_absolute():
        located = shutil.which(str(candidate))
        if located is None:
            fail(f"{label} is not on PATH: {candidate}")
        candidate = Path(located)
    try:
        resolved = candidate.resolve(strict=True)
    except OSError as error:
        fail(f"cannot resolve {label}: {candidate}: {error}")
    if not resolved.is_file() or not os.access(resolved, os.X_OK):
        fail(f"{label} must be an executable file: {resolved}")
    return resolved


def choose_rebase_format_flag(help_output: str) -> str:
    """Select the flag advertised by this qemu-img build for rebase format."""

    usage = "\n".join(line for line in help_output.splitlines() if "rebase" in line.lower())
    if re.search(r"(?:^|[\s\[])-F(?:\s|\]|,)", usage):
        return "-F"
    if re.search(r"(?:^|[\s\[])-B(?:\s|\]|,)", usage) or "--backing-format" in help_output:
        # QEMU 10+ renamed the short spelling from -F to -B while retaining
        # this long spelling.  Prefer the long option so the command remains
        # explicit without depending on that short-option transition.
        return "--backing-format"
    fail("qemu-img rebase help advertises no backing-format option")


def qemu_rebase_format_flag(qemu_img: Path) -> str:
    executable = require_executable(qemu_img, "qemu-img")
    result = run_command([str(executable), "rebase", "--help"], timeout=30.0, check=False)
    if result.returncode != 0:
        fail(f"cannot inspect qemu-img rebase options: {clip(result.stdout)}")
    return choose_rebase_format_flag(result.stdout)


def find_instance_avd(instance_input: Path) -> Path:
    instance = require_real_dir(instance_input, "offline instance")
    avd_home = instance / "avd-home"
    if not avd_home.is_dir() or avd_home.is_symlink():
        fail(f"offline instance has no real avd-home: {avd_home}")
    avds = sorted(path for path in avd_home.glob("*.avd") if path.is_dir() and not path.is_symlink())
    if len(avds) != 1:
        fail(f"offline instance must contain exactly one AVD for backing-chain proof, found {len(avds)}")
    return avds[0].resolve(strict=True)


def _chain_path(value: str, base: Path) -> Path:
    raw = Path(value).expanduser()
    return (raw if raw.is_absolute() else base / raw).resolve(strict=False)


def _chain_path_before_resolve(value: str, base: Path) -> Path:
    raw = Path(value).expanduser()
    return raw if raw.is_absolute() else base / raw


def normalize_backing_chain(
    raw_chain: Any,
    image_input: Path,
    avd_root_input: Path,
    *,
    allowed_external_roots: Sequence[Path] = (),
    allowed_name_prefixes: Sequence[str] = ("userdata",),
) -> dict[str, Any]:
    """Validate and normalize qemu-img's JSON chain without writing an image.

    The root image must live in the AVD and every backing must either resolve
    inside that same AVD or, during the disposable clone's pre-rebase check,
    inside the corresponding protected source AVD.  Any other chain is
    rejected before QEMU can be launched.
    """

    image = require_regular(image_input, "userdata qcow2 image")
    avd_root = require_real_dir(avd_root_input, "AVD root")
    external_roots = tuple(require_real_dir(root, "allowed backing root") for root in allowed_external_roots)
    if not isinstance(raw_chain, list) or not raw_chain:
        fail(f"qemu-img backing-chain output is not a non-empty array for {image}")
    normalized: list[dict[str, Any]] = []
    expected_current = image.resolve(strict=True)
    seen: set[Path] = set()
    for index, item in enumerate(raw_chain):
        if not isinstance(item, Mapping) or not isinstance(item.get("filename"), str):
            fail(f"qemu-img backing-chain entry {index} has no filename: {image}")
        current_unresolved = _chain_path_before_resolve(item["filename"], image.parent)
        if current_unresolved.is_symlink():
            fail(f"userdata chain image may not be a symlink: {current_unresolved}")
        current = current_unresolved.resolve(strict=False)
        if current != expected_current:
            fail(f"qemu-img backing chain is discontinuous at {image}: expected {expected_current}, got {current}")
        if current in seen:
            fail(f"qemu-img backing chain contains a cycle: {current}")
        seen.add(current)
        if not path_is_within(current, avd_root) or current.is_symlink() or not current.is_file():
            fail(f"userdata chain image escapes the AVD or is not regular: {current}")
        if not any(current.name.startswith(prefix) for prefix in allowed_name_prefixes):
            fail(f"unexpected backing filename for {allowed_name_prefixes}: {current.name}")
        image_format = item.get("format")
        if image_format not in QEMU_IMAGE_FORMATS:
            fail(f"unsupported userdata backing format {image_format!r}: {current}")
        if index == 0 and image_format != "qcow2":
            fail(f"userdata*.qcow2 root is not reported as qcow2: {current}")

        backing_raw = item.get("backing-filename")
        full_backing_raw = item.get("full-backing-filename")
        if backing_raw is None and full_backing_raw is None:
            backing = None
        else:
            if backing_raw is not None and not isinstance(backing_raw, str):
                fail(f"malformed backing-filename at {current}")
            if full_backing_raw is not None and not isinstance(full_backing_raw, str):
                fail(f"malformed full-backing-filename at {current}")
            backing_value = full_backing_raw if isinstance(full_backing_raw, str) else str(backing_raw)
            backing_unresolved = _chain_path_before_resolve(backing_value, current.parent)
            if backing_unresolved.is_symlink():
                fail(f"userdata backing file may not be a symlink: {backing_unresolved}")
            backing = backing_unresolved.resolve(strict=False)
            if not backing.is_file():
                fail(f"userdata backing file is missing: {backing}")
            inside_avd = path_is_within(backing, avd_root)
            inside_allowed_external = any(path_is_within(backing, root) for root in external_roots)
            if not inside_avd and not inside_allowed_external:
                fail(f"userdata backing path is external to the protected AVD: {backing}")
            if not any(backing.name.startswith(prefix) for prefix in allowed_name_prefixes):
                fail(f"unexpected backing filename for {allowed_name_prefixes}: {backing.name}")
            backing_format = item.get("backing-filename-format")
            if backing_format not in QEMU_IMAGE_FORMATS:
                fail(f"userdata backing has no explicit supported format: {backing}")
        normalized_entry = {
            "path": str(current),
            "relative_path": current.relative_to(avd_root).as_posix(),
            "format": image_format,
            "backing_filename": backing_raw,
            "backing_filename_is_absolute": isinstance(backing_raw, str) and Path(backing_raw).expanduser().is_absolute(),
            "full_backing_filename": full_backing_raw,
            "backing_path": str(backing) if backing is not None else None,
            "backing_relative_path": backing.relative_to(avd_root).as_posix() if backing is not None and path_is_within(backing, avd_root) else None,
            "backing_external": backing is not None and not path_is_within(backing, avd_root),
            "backing_format": item.get("backing-filename-format"),
        }
        normalized.append(normalized_entry)
        expected_current = backing
        if expected_current is None:
            if index != len(raw_chain) - 1:
                fail(f"qemu-img backing chain has entries after a terminal image: {image}")
            break
    if normalized[-1]["backing_path"] is not None:
        fail(f"qemu-img backing chain did not terminate in a standalone image: {image}")
    return {
        "image": str(image),
        "relative_image": image.relative_to(avd_root).as_posix(),
        "chain_length": len(normalized),
        "chain": normalized,
    }


def inspect_qcow_backing_chain(
    image_input: Path,
    qemu_img: Path,
    avd_root: Path,
    *,
    allowed_external_roots: Sequence[Path] = (),
    allowed_name_prefixes: Sequence[str] = ("userdata",),
) -> dict[str, Any]:
    """Read one qcow2 chain with qemu-img; this function never mutates it."""

    image = require_regular(image_input, "userdata qcow2 image")
    executable = require_executable(qemu_img, "qemu-img")
    result = run_command([str(executable), "info", "--backing-chain", "--output=json", str(image)], timeout=60.0, check=False)
    if result.returncode != 0:
        fail(f"qemu-img info --backing-chain failed for {image}: {clip(result.stdout)}")
    try:
        raw = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"qemu-img returned invalid backing-chain JSON for {image}: {error}")
    normalized = normalize_backing_chain(
        raw,
        image,
        avd_root,
        allowed_external_roots=allowed_external_roots,
        allowed_name_prefixes=allowed_name_prefixes,
    )
    normalized["qemu_img"] = str(executable)
    normalized["raw_chain"] = raw
    return normalized


def userdata_file_receipts(instance_input: Path, *, include_content: bool = True) -> dict[str, Any]:
    """Hash the stopped instance's userdata image files for source proof."""

    avd = find_instance_avd(instance_input)
    paths = sorted(path for path in avd.glob("userdata*") if path.is_file() and not path.is_symlink() and path.suffix in {".img", ".qcow2"})
    if not paths:
        fail(f"offline instance has no userdata image files: {avd}")
    rows: list[dict[str, Any]] = []
    for path in paths:
        stat = path.stat()
        row: dict[str, Any] = {
            "path": str(path),
            "relative_path": path.relative_to(avd).as_posix(),
            "size": stat.st_size,
            "blocks": getattr(stat, "st_blocks", None),
        }
        if include_content:
            row["sha256"] = sha256(path)
        else:
            row["sha256"] = "omitted_by_policy"
        rows.append(row)
    return {"avd": str(avd), "content_hash_mode": "all" if include_content else "metadata-only", "files": rows}


def _backing_chain_file_rows(
    backing_receipt: Mapping[str, Any],
    avd: Path,
    *,
    role: str,
    include_content: bool,
) -> list[dict[str, Any]]:
    """Materialize every file named by one normalized qemu backing receipt.

    The native adoption gate compares the userdata receipt's file set with the
    flattened primary and auxiliary chain entries.  This helper deliberately
    derives the set from those entries instead of globbing the AVD, so an
    unrelated image cannot silently become part of the adoption proof.
    """

    raw_images = backing_receipt.get("images")
    if not isinstance(raw_images, list):
        fail(f"{role} backing receipt has no images list")
    rows: list[dict[str, Any]] = []
    for image_index, image in enumerate(raw_images):
        if not isinstance(image, Mapping):
            fail(f"{role} backing receipt image {image_index} is not an object")
        relative_image = image.get("relative_image")
        raw_chain = image.get("chain")
        if not isinstance(relative_image, str) or not relative_image:
            fail(f"{role} backing receipt image {image_index} has no relative_image")
        if not isinstance(raw_chain, list) or not raw_chain:
            fail(f"{role} backing receipt image {relative_image} has no chain")
        for chain_index, entry in enumerate(raw_chain):
            if not isinstance(entry, Mapping):
                fail(f"{role} backing receipt chain entry {chain_index} is not an object")
            relative_path = entry.get("relative_path")
            if not isinstance(relative_path, str) or not relative_path or Path(relative_path).is_absolute():
                fail(f"{role} backing receipt has unsafe relative path: {relative_path!r}")
            relative = Path(relative_path)
            if ".." in relative.parts:
                fail(f"{role} backing receipt has escaping relative path: {relative_path}")
            path = (avd / relative).resolve(strict=False)
            if not path_is_within(path, avd):
                fail(f"{role} backing receipt escapes its AVD: {relative_path}")
            path = require_regular(path, f"{role} backing chain file")
            stat = path.stat()
            row: dict[str, Any] = {
                "path": str(path),
                "relative_path": relative.as_posix(),
                "size": stat.st_size,
                "blocks": getattr(stat, "st_blocks", None),
                "role": role,
                "chain_image": relative_image,
                "chain_index": chain_index,
                "format": entry.get("format"),
                "backing_filename": entry.get("backing_filename"),
                "backing_filename_is_absolute": entry.get("backing_filename_is_absolute", False),
                "backing_path": entry.get("backing_path"),
                "backing_relative_path": entry.get("backing_relative_path"),
                "backing_external": entry.get("backing_external", False),
                "backing_format": entry.get("backing_format"),
            }
            row["sha256"] = sha256(path) if include_content else "omitted_by_policy"
            rows.append(row)
    return rows


def complete_backing_file_receipts(
    instance_input: Path,
    primary_backing: Mapping[str, Any],
    auxiliary_backing: Mapping[str, Any],
    *,
    include_content: bool = True,
) -> dict[str, Any]:
    """Receipt for the exact primary plus auxiliary qemu chain file set.

    ``source_userdata_receipt_before`` is a long-standing field consumed by
    the native adoption parser.  Its historical name is retained, while its
    ``files`` now covers every primary userdata, cache, and encryption chain
    member.  ``primary_files`` and ``auxiliary_files`` preserve the older fact
    distinction for reviewers and callers that only need userdata.
    """

    avd = find_instance_avd(instance_input)
    for label, backing_receipt in (("primary", primary_backing), ("auxiliary", auxiliary_backing)):
        recorded_avd = backing_receipt.get("avd")
        if isinstance(recorded_avd, str) and Path(recorded_avd).expanduser().resolve(strict=False) != avd:
            fail(f"{label} backing receipt names a different AVD: {recorded_avd}")
    primary_rows = _backing_chain_file_rows(
        primary_backing,
        avd,
        role="primary_userdata",
        include_content=include_content,
    )
    auxiliary_rows: list[dict[str, Any]] = []
    raw_categories = auxiliary_backing.get("categories")
    if isinstance(raw_categories, Mapping):
        for category in sorted(raw_categories):
            group = raw_categories[category]
            if isinstance(group, list):
                group_receipt: Mapping[str, Any] = {"images": group}
            elif isinstance(group, Mapping):
                group_receipt = group
            else:
                fail(f"auxiliary {category} backing receipt is not an image list or object")
            auxiliary_rows.extend(
                _backing_chain_file_rows(
                    group_receipt,
                    avd,
                    role=f"auxiliary_{category}",
                    include_content=include_content,
                )
            )
        if not auxiliary_rows and isinstance(auxiliary_backing.get("images"), list) and auxiliary_backing.get("images"):
            auxiliary_rows = _backing_chain_file_rows(
                auxiliary_backing,
                avd,
                role="auxiliary",
                include_content=include_content,
            )
    else:
        # Older receipts did not include category groups.  The flat image list
        # remains sufficient for the file-set proof, with one neutral role.
        auxiliary_rows = _backing_chain_file_rows(
            auxiliary_backing,
            avd,
            role="auxiliary",
            include_content=include_content,
        )

    files = primary_rows + auxiliary_rows
    relative_paths = [row["relative_path"] for row in files]
    if len(set(relative_paths)) != len(relative_paths):
        fail("primary and auxiliary backing receipts contain duplicate chain files")
    if not files:
        fail("backing receipts contain no chain files")
    identity = [
        {
            "relative_path": row["relative_path"],
            "size": row["size"],
            "sha256": row["sha256"],
            "role": row["role"],
            "chain_image": row["chain_image"],
            "chain_index": row["chain_index"],
            "format": row["format"],
            "backing_relative_path": row["backing_relative_path"],
            "backing_external": row["backing_external"],
            "backing_format": row["backing_format"],
        }
        for row in files
    ]
    file_set_sha256 = sha256_bytes(json.dumps(identity, sort_keys=True, separators=(",", ":")).encode("utf-8"))
    return {
        "avd": str(avd),
        "scope": "userdata-and-auxiliary-backing-chain-files",
        "content_hash_mode": "all" if include_content else "metadata-only",
        "files": files,
        "primary_files": primary_rows,
        "auxiliary_files": auxiliary_rows,
        "file_set_sha256": file_set_sha256,
    }


def primary_userdata_receipt_from_complete(receipt: Mapping[str, Any]) -> dict[str, Any]:
    """Project the complete receipt back to the historical primary-only view."""

    raw_rows = receipt.get("primary_files")
    if not isinstance(raw_rows, list) or not raw_rows:
        fail("complete backing receipt has no primary userdata files")
    files: list[dict[str, Any]] = []
    for raw_row in raw_rows:
        if not isinstance(raw_row, Mapping):
            fail("complete backing receipt has a malformed primary file row")
        files.append({
            key: raw_row[key]
            for key in ("path", "relative_path", "size", "blocks", "sha256")
            if key in raw_row
        })
    return {
        "avd": receipt.get("avd"),
        "content_hash_mode": receipt.get("content_hash_mode"),
        "files": files,
    }


def userdata_receipts_match(left: Mapping[str, Any], right: Mapping[str, Any]) -> bool:
    """Compare receipted chain files by content identity, independent of path."""

    def identity_rows(receipt: Mapping[str, Any]) -> list[tuple[Any, ...]]:
        rows = receipt.get("files")
        if not isinstance(rows, list):
            return []
        return sorted(
            (
                row.get("relative_path"),
                row.get("size"),
                row.get("sha256"),
            )
            for row in rows
            if isinstance(row, Mapping)
        )

    return bool(identity_rows(left)) and identity_rows(left) == identity_rows(right)


def inspect_userdata_backing_chains(
    instance_input: Path,
    qemu_img: Path,
    *,
    allowed_external_roots: Sequence[Path] = (),
) -> dict[str, Any]:
    avd = find_instance_avd(instance_input)
    images = sorted(path for path in avd.glob("userdata*.qcow2") if path.is_file() and not path.is_symlink())
    if not images:
        fail(f"offline instance has no userdata*.qcow2 chain: {avd}")
    chains = [inspect_qcow_backing_chain(path, qemu_img, avd, allowed_external_roots=allowed_external_roots) for path in images]
    return {"avd": str(avd), "images": chains, "image_count": len(chains)}


def inspect_auxiliary_backing_chains(
    instance_input: Path,
    qemu_img: Path,
    *,
    allowed_external_roots: Sequence[Path] = (),
) -> dict[str, Any]:
    """Inspect cache and encryption qcow chains with their own name policy."""

    avd = find_instance_avd(instance_input)
    categories = {
        "cache": ("cache*.qcow2", ("cache",)),
        "encryption": ("encryption*.qcow2", ("encryption",)),
    }
    images: list[dict[str, Any]] = []
    by_category: dict[str, list[dict[str, Any]]] = {}
    for category, (pattern, prefixes) in categories.items():
        paths = sorted(path for path in avd.glob(pattern) if path.is_file() and not path.is_symlink())
        rows = [
            inspect_qcow_backing_chain(
                path,
                qemu_img,
                avd,
                allowed_external_roots=allowed_external_roots,
                allowed_name_prefixes=prefixes,
            )
            for path in paths
        ]
        by_category[category] = rows
        images.extend(rows)
    known = {Path(row["image"]).resolve() for row in images}
    # The userdata category is inspected by inspect_userdata_backing_chains;
    # it remains a known, separately receipted family here.
    known.update(path.resolve() for path in avd.glob("userdata*.qcow2") if path.is_file() and not path.is_symlink())
    unknown = sorted(path for path in avd.glob("*.qcow2") if path.resolve() not in known)
    if unknown:
        fail(f"unexpected qcow2 image(s) in AVD: {unknown}")
    return {"avd": str(avd), "categories": by_category, "images": images, "image_count": len(images)}


def rebase_disposable_backing_chains(
    source_receipt: Mapping[str, Any],
    clone_receipt: Mapping[str, Any],
    source_avd_input: Path,
    clone_avd_input: Path,
    qemu_img: Path,
) -> list[dict[str, Any]]:
    """Rebase only clone qcow headers whose source used an absolute ref."""

    source_avd = require_real_dir(source_avd_input, "source AVD root")
    clone_avd = require_real_dir(clone_avd_input, "clone AVD root")
    source_by_rel = {row["relative_image"]: row for row in source_receipt.get("images", [])}
    clone_by_rel = {row["relative_image"]: row for row in clone_receipt.get("images", [])}
    if set(source_by_rel) != set(clone_by_rel):
        fail(f"clone userdata qcow inventory differs from source: {sorted(set(source_by_rel) ^ set(clone_by_rel))}")
    operations: list[dict[str, Any]] = []
    executable = require_executable(qemu_img, "qemu-img")
    format_flag = qemu_rebase_format_flag(executable)
    for relative_image in sorted(source_by_rel):
        source_chain = source_by_rel[relative_image]["chain"]
        clone_chain = clone_by_rel[relative_image]["chain"]
        if len(source_chain) != len(clone_chain):
            fail(f"clone userdata backing depth changed for {relative_image}")
        for index, (source_entry, clone_entry) in enumerate(zip(source_chain, clone_chain)):
            source_backing = source_entry.get("backing_path")
            clone_backing = clone_entry.get("backing_path")
            if source_backing is None:
                if clone_backing is not None:
                    fail(f"clone userdata chain gained a backing at {relative_image} entry {index}")
                continue
            source_backing_path = Path(source_backing).resolve(strict=True)
            if not path_is_within(source_backing_path, source_avd):
                fail(f"source userdata backing escaped its AVD: {source_backing_path}")
            relative_backing = source_backing_path.relative_to(source_avd)
            expected_clone_backing = (clone_avd / relative_backing).resolve(strict=True)
            if not expected_clone_backing.is_file() or expected_clone_backing.is_symlink():
                fail(f"clone userdata backing is missing: {expected_clone_backing}")
            if clone_backing is None:
                fail(f"clone userdata chain lost its backing at {relative_image} entry {index}")
            clone_backing_path = Path(clone_backing).resolve(strict=False)
            if clone_backing_path == expected_clone_backing:
                continue
            if not clone_entry.get("backing_filename_is_absolute"):
                fail(f"relative clone userdata backing resolves unexpectedly: {clone_backing_path} != {expected_clone_backing}")
            backing_format = source_entry.get("backing_format")
            if backing_format not in QEMU_IMAGE_FORMATS:
                fail(f"cannot safely rebase userdata chain without backing format: {relative_image} entry {index}")
            overlay = Path(clone_entry["path"]).resolve(strict=True)
            if not path_is_within(overlay, clone_avd) or overlay.is_symlink():
                fail(f"clone userdata overlay is outside the clone AVD: {overlay}")
            command = [str(executable), "rebase", "-u", "-b", str(expected_clone_backing), format_flag, str(backing_format), str(overlay)]
            result = run_command(command, timeout=60.0, check=False)
            if result.returncode != 0:
                fail(f"qemu-img rebase failed for disposable clone {overlay}: {clip(result.stdout)}")
            operations.append({
                "overlay": str(overlay),
                "old_backing": str(clone_backing_path),
                "new_backing": str(expected_clone_backing),
                "backing_format": backing_format,
                "format_flag": format_flag,
                "command": command,
                "source_untouched": True,
            })
    return operations


def clip(value: str, limit: int = MAX_DIAGNOSTIC) -> str:
    encoded = value.encode("utf-8", errors="replace")
    if len(encoded) <= limit:
        return value
    suffix = b"\n[diagnostic output truncated]"
    return (encoded[: max(0, limit - len(suffix))] + suffix).decode("utf-8", errors="replace")


def parse_uid(identity: str) -> int | None:
    match = UID_RE.search(identity)
    return int(match.group(1)) if match else None


def parse_root_status(payload: str) -> dict[str, Any]:
    try:
        value = json.loads(payload.strip())
    except json.JSONDecodeError as error:
        fail(f"rootctl status is not JSON: {error}")
    if not isinstance(value, dict) or value.get("daemon") != "meomeorootd":
        fail("rootctl status does not identify meomeorootd")
    if value.get("root_only") is not True or value.get("root_visible") is not True:
        fail("rootctl status does not confirm the managed root-only/visible contract")
    if type(value.get("enabled")) is not bool or not isinstance(value.get("granted_uids"), list):
        fail("rootctl status has malformed enabled/granted_uids fields")
    return value


def parse_signer_output(output: str) -> str | None:
    match = SIGNER_RE.search(output)
    return match.group(1).lower() if match else None


def parse_v3_verification(output: str) -> bool:
    """Return whether apksigner explicitly verified the APK with v3."""

    return bool(V3_VERIFIED_RE.search(output))


def normalize_version_code(value: Any, label: str) -> str:
    """Normalize the decimal version-code representation used in receipts."""

    if isinstance(value, bool):
        fail(f"{label} version_code must be a decimal integer")
    if isinstance(value, int):
        if value < 0:
            fail(f"{label} version_code must be non-negative")
        return str(value)
    if isinstance(value, str) and re.fullmatch(r"\d+", value):
        return value
    fail(f"{label} version_code must be a decimal integer")


def normalize_device_apk_paths(value: Any, label: str) -> list[str]:
    """Validate the absolute paths emitted by ``pm path``/the baseline."""

    if not isinstance(value, list) or not value:
        fail(f"{label} paths must be a non-empty list")
    paths: list[str] = []
    for raw in value:
        if not isinstance(raw, str) or not raw.startswith("/") or "\x00" in raw or "\n" in raw or "\r" in raw:
            fail(f"{label} has an invalid APK path: {raw!r}")
        if ".." in Path(raw).parts:
            fail(f"{label} APK path contains a parent traversal: {raw!r}")
        if raw in paths:
            fail(f"{label} contains a duplicate APK path: {raw}")
        paths.append(raw)
    return sorted(paths)


def base_apk_path(paths: Sequence[str], label: str, *, require_base: bool = False) -> str | None:
    """Choose the package base APK, rejecting an ambiguous baseline."""

    candidates = [path for path in paths if path.endswith("/base.apk") or path == "base.apk"]
    if len(candidates) > 1:
        fail(f"{label} has more than one base.apk path")
    if candidates:
        return candidates[0]
    if require_base:
        fail(f"{label} has no base.apk path")
    if len(paths) != 1:
        fail(f"{label} has no base.apk path and multiple APK paths")
    return paths[0] if paths else None


def validate_runtime_baseline(baseline_input: Path) -> dict[str, Any]:
    """Validate a hash-bound capture made from the stopped D53 runtime.

    The capture is intentionally independent of the candidate package.  It
    records the APK bytes and active signer that already exist in the
    preserved data partition, allowing Google packages updated in ``/data``
    to be checked for exact continuity in the disposable clone.  The
    prebaked candidate GMS bundle remains checked separately by the offline
    package gate.
    """

    path = require_regular(baseline_input, "baseline runtime evidence")
    value = read_json(path)
    if value.get("schema") != RUNTIME_BASELINE_SCHEMA:
        fail(f"baseline runtime evidence has unsupported schema: {value.get('schema')!r}")
    boot_id = value.get("boot_id")
    if not isinstance(boot_id, str) or not BOOT_ID_RE.fullmatch(boot_id):
        fail("baseline runtime evidence has no valid boot_id")
    boot_id_after = value.get("boot_id_after")
    if boot_id_after is not None and boot_id_after != boot_id:
        fail("baseline runtime evidence changed boot_id during capture")
    serial = value.get("serial")
    if not isinstance(serial, str) or not serial.strip():
        fail("baseline runtime evidence has no serial")
    raw_packages = value.get("packages")
    if not isinstance(raw_packages, Mapping) or not raw_packages:
        fail("baseline runtime evidence has no packages object")

    packages: dict[str, dict[str, Any]] = {}
    for package, raw_record in raw_packages.items():
        if not isinstance(package, str) or not PACKAGE_RE.fullmatch(package):
            fail(f"baseline runtime evidence has an invalid package name: {package!r}")
        if not isinstance(raw_record, Mapping):
            fail(f"baseline runtime evidence package {package} is not an object")
        version_code = normalize_version_code(raw_record.get("version_code"), f"baseline {package}")
        paths = normalize_device_apk_paths(raw_record.get("paths"), f"baseline {package}")
        raw_hashes = raw_record.get("apk_sha256")
        if not isinstance(raw_hashes, Mapping):
            fail(f"baseline {package} has no apk_sha256 object")
        hashes: dict[str, str] = {}
        for apk_path, digest in raw_hashes.items():
            if not isinstance(apk_path, str) or not isinstance(digest, str) or not SHA256_RE.fullmatch(digest.lower()):
                fail(f"baseline {package} has an invalid APK digest entry")
            hashes[apk_path] = digest.lower()
        if set(hashes) != set(paths):
            fail(f"baseline {package} apk_sha256 keys do not exactly match paths")
        certificate = raw_record.get("base_certificate_sha256")
        if not isinstance(certificate, str) or not SHA256_RE.fullmatch(certificate.lower()):
            fail(f"baseline {package} has an invalid base_certificate_sha256")
        if raw_record.get("base_v3_verified") is not True:
            fail(f"baseline {package} must have base_v3_verified=true")
        # ``pm path`` normally names the base package ``base.apk``.  A
        # platform APK such as the managed GSF may instead expose a single
        # package APK with its product-specific filename; in that case the
        # sole path is the base APK for this receipt.
        base_path = base_apk_path(paths, f"baseline {package}")
        assert base_path is not None
        packages[package] = {
            "version_code": version_code,
            "paths": paths,
            "apk_sha256": {apk_path: hashes[apk_path] for apk_path in paths},
            "base_certificate_sha256": certificate.lower(),
            "base_v3_verified": True,
            "base_path": base_path,
        }

    missing = [package for package in RUNTIME_BASELINE_REQUIRED_PACKAGES if package not in packages]
    if missing:
        fail(f"baseline runtime evidence is missing required package(s): {missing}")
    return {
        "path": str(path),
        "sha256": sha256(path),
        "schema": RUNTIME_BASELINE_SCHEMA,
        "boot_id": boot_id,
        "serial": serial,
        "packages": packages,
    }


def compare_runtime_package_to_baseline(
    package: str,
    runtime: Mapping[str, Any],
    baseline: Mapping[str, Any],
) -> dict[str, Any]:
    """Require an observed clone package to equal its captured baseline."""

    baseline_packages = baseline.get("packages")
    if not isinstance(baseline_packages, Mapping) or package not in baseline_packages:
        fail(f"runtime baseline has no entry for {package}")
    expected = baseline_packages[package]
    if not isinstance(expected, Mapping):
        fail(f"runtime baseline entry for {package} is malformed")
    version_code = normalize_version_code(runtime.get("version_code"), f"runtime {package}")
    if version_code != expected.get("version_code"):
        fail(f"runtime {package} version_code does not match baseline: {version_code} != {expected.get('version_code')}")
    paths = normalize_device_apk_paths(runtime.get("paths"), f"runtime {package}")
    if paths != expected.get("paths"):
        fail(f"runtime {package} APK paths do not match baseline")
    raw_hashes = runtime.get("apk_sha256")
    if not isinstance(raw_hashes, Mapping):
        fail(f"runtime {package} has no apk_sha256 object")
    hashes = {str(apk_path): str(digest).lower() for apk_path, digest in raw_hashes.items()}
    if hashes != expected.get("apk_sha256"):
        fail(f"runtime {package} APK hashes do not match baseline")
    certificate = runtime.get("base_certificate_sha256")
    if not isinstance(certificate, str) or certificate.lower() != expected.get("base_certificate_sha256"):
        fail(f"runtime {package} base certificate does not match baseline")
    if runtime.get("base_v3_verified") is not True:
        fail(f"runtime {package} base APK is not v3-verified")
    return {
        "package": package,
        "version_code": version_code,
        "paths": paths,
        "apk_sha256": dict(expected["apk_sha256"]),
        "base_certificate_sha256": expected["base_certificate_sha256"],
        "base_v3_verified": True,
        "passed": True,
    }


def evaluate_runtime_evidence(evidence: Mapping[str, Any], expected: Mapping[str, Any]) -> dict[str, Any]:
    """Pure final gate used by the CLI and unit tests."""

    home = evidence.get("home") if isinstance(evidence.get("home"), Mapping) else {}
    root_ui = evidence.get("root_ui") if isinstance(evidence.get("root_ui"), Mapping) else {}
    store = evidence.get("store") if isinstance(evidence.get("store"), Mapping) else {}
    root_process = evidence.get("root_process") if isinstance(evidence.get("root_process"), Mapping) else {}
    checks: dict[str, bool] = {
        "boot_completed": evidence.get("boot_completed") == "1",
        "boot_id_valid": evidence.get("boot_id_valid") is True,
        "uid0": parse_uid(str(evidence.get("id", ""))) == 0,
        "root_status": isinstance(evidence.get("root_status"), dict) and evidence["root_status"].get("daemon") == "meomeorootd",
        "root_process_present": root_process.get("present") is True,
        "selinux_observed": str(evidence.get("selinux", "")).strip() in {"Enforcing", "Permissive", "Disabled"},
        "selinux_root_avc_clean": not evidence.get("selinux_diagnostics"),
        "home_present": bool(home.get("paths")) and str(home.get("resolved", "")).find("dev.meomeoplayer.home") >= 0,
        "root_ui_present": bool(root_ui.get("paths")),
        "store_present": bool(store.get("paths")),
    }
    expected_signers = expected.get("signers", {})
    actual_signers = evidence.get("signers", {})
    for package in CORE_PACKAGES:
        expected_digest = expected_signers.get(package)
        actual_digest = actual_signers.get(package)
        checks[f"signer:{package}"] = isinstance(expected_digest, str) and actual_digest == expected_digest
    checks["source_userdata_not_copied"] = evidence.get("source_userdata_not_copied") is True
    if expected.get("baseline_runtime_required") is True:
        baseline = evidence.get("baseline_runtime_continuity")
        checks["baseline_runtime_continuity"] = isinstance(baseline, Mapping) and baseline.get("passed") is True
    return {"checks": checks, "passed": all(checks.values())}


class CloneRunner:
    def __init__(self, args: argparse.Namespace, offline: dict[str, Any], packages: dict[str, Mapping[str, Any]], gms: Mapping[str, Any], protocol: Mapping[str, Any], baseline: Mapping[str, Any]) -> None:
        self.args = args
        self.offline = offline
        self.packages = packages
        self.gms = gms
        self.protocol = protocol
        self.baseline = baseline
        self.run_root = Path(args.output).expanduser().resolve()
        self.package_clone = self.run_root / "host-package-clone"
        self.instance_clone = self.run_root / "instance-clone"
        self.netsim_tmpdir: Path | None = None
        self.engine: subprocess.Popen[str] | None = None
        self.log_file: Any | None = None
        self.adb_started = False
        self.adb: Path | None = None
        self.qemu_img: Path | None = None
        self.adb_env: dict[str, str] = {}
        self.report: dict[str, Any] = {
            "schema": SCHEMA,
            "status": "running",
            "started_at": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
            "request": {
                "base_system": str(args.base_system),
                "candidate_system": str(args.candidate_system),
                "host_system": str(args.host_system),
                "instance": str(args.instance),
                "output": str(self.run_root),
                "qemu_img": str(args.qemu_img) if args.qemu_img else "PATH:qemu-img",
                "baseline_runtime_evidence": str(baseline["path"]),
                "private_ports": {"console": args.console_port, "grpc": args.grpc_port, "adb_server": args.adb_server_port},
            },
            "policy": {
                "installed": False,
                "production_cutover": False,
                "canonical_mutation_forbidden": True,
                "candidate_userdata_copy_forbidden": True,
                "fresh_boot_external_prerequisite": True,
                "userdata_backing_external_ref_forbidden": True,
                "source_userdata_mutation_forbidden": True,
                "runtime_baseline_continuity_required": True,
                "netsim_global_discovery_namespace_forbidden": True,
            },
            "package_bindings": {
                key: {
                    "path": value["path"],
                    "manifest_sha256": value["manifest_sha256"],
                    "release_id": value["manifest_release_id"],
                    "identity": value["identity"],
                    "guest_provenance_sha256": value["guest_provenance_sha256"],
                    "source_tag": value.get("source_tag"),
                    "manifest_commit": value.get("manifest_commit"),
                    "goldfish_commit": value.get("goldfish_commit"),
                    "kernel_sha256": value["image_hashes"]["kernel"],
                    "ramdisk_sha256": value["image_hashes"]["ramdisk"],
                    "vendor_sha256": value["image_hashes"]["vendor"],
                }
                for key, value in packages.items()
            },
            "offline": offline,
            "baseline_runtime_evidence": {
                "path": baseline["path"],
                "sha256": baseline["sha256"],
                "schema": baseline["schema"],
                "boot_id": baseline["boot_id"],
                "serial": baseline["serial"],
                "packages": baseline["packages"],
            },
        }
        self.source_receipts: dict[str, Any] = {}

    def assert_safe_paths(self) -> None:
        base = Path(self.args.base_system).expanduser().resolve()
        candidate = Path(self.args.candidate_system).expanduser().resolve()
        host = Path(self.args.host_system).expanduser().resolve()
        instance = Path(self.args.instance).expanduser().resolve()
        if self.run_root == base or self.run_root == candidate or self.run_root == host or self.run_root == instance:
            fail("output run root may not replace an input")
        for source in (base, candidate, host, instance):
            if path_is_within(self.run_root, source) or path_is_within(source, self.run_root):
                fail(f"output run root overlaps protected input: {source}")
        if self.run_root.exists() or os.path.lexists(self.run_root):
            fail(f"output run root already exists; refusing reuse: {self.run_root}")

    def assert_instance_offline(self, instance: Path) -> None:
        needle = str(instance.resolve())
        markers = {needle.lower(), instance.name.lower()}
        avd_home = instance / "avd-home"
        if avd_home.is_dir():
            for path in avd_home.glob("*.avd"):
                if path.is_dir():
                    markers.update((path.name.lower(), path.stem.lower()))
        result = subprocess.run(["ps", "-axo", "pid=,command="], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
        owners: list[str] = []
        for line in result.stdout.splitlines():
            fields = line.strip().split(None, 1)
            if len(fields) != 2 or not fields[0].isdigit():
                continue
            pid = int(fields[0])
            command = fields[1].lower()
            if pid != os.getpid() and any(marker and marker in command for marker in markers):
                owners.append(line.strip())
        if owners:
            fail(f"offline instance is referenced by live process(es): {owners[:4]}")
        self.report["offline_instance"] = {"path": needle, "process_references": [], "checked": True}

    def prepare(self) -> None:
        self.assert_safe_paths()
        base_path = require_real_dir(Path(self.args.base_system), "base package")
        candidate_path = require_real_dir(Path(self.args.candidate_system), "candidate package")
        host_path = require_real_dir(Path(self.args.host_system), "protected host package")
        instance_path = require_real_dir(Path(self.args.instance), "offline instance")
        self.assert_instance_offline(instance_path)
        self.qemu_img = require_executable(self.args.qemu_img or "qemu-img", "qemu-img")
        source_avd = find_instance_avd(instance_path)
        source_backing = inspect_userdata_backing_chains(instance_path, self.qemu_img)
        source_auxiliary_backing = inspect_auxiliary_backing_chains(instance_path, self.qemu_img)
        source_userdata = complete_backing_file_receipts(
            instance_path,
            source_backing,
            source_auxiliary_backing,
        )
        source_userdata_only = primary_userdata_receipt_from_complete(source_userdata)
        self.report["source_userdata_receipt_before"] = source_userdata
        self.report["source_userdata_only_receipt_before"] = source_userdata_only
        self.report["source_backing_chain_before"] = source_backing
        self.report["source_auxiliary_backing_chain_before"] = source_auxiliary_backing
        self.run_root.mkdir(parents=True, exist_ok=False)
        self.source_receipts = {
            # Use the same content-hash mode for the before and after
            # protected-package receipts.  With ``--hash-large-state`` the
            # post-run receipt must be a full-content receipt too; mixing the
            # metadata-only default here with the full post-run mode makes an
            # unchanged large package appear mutated.
            "base_package": {"manifest_sha256": self.packages["base"]["manifest_sha256"], "tree": tree_identity(base_path, include_content=self.args.hash_large_state)},
            "candidate_package": {"manifest_sha256": self.packages["candidate"]["manifest_sha256"], "tree": tree_identity(candidate_path, include_content=self.args.hash_large_state)},
            "host_package": {"manifest_sha256": self.packages["host"]["manifest_sha256"], "tree": tree_identity(host_path, include_content=self.args.hash_large_state)},
            "instance": {
                "tree": tree_identity(instance_path, include_content=self.args.hash_large_state),
                "userdata": source_userdata,
                "userdata_only": source_userdata_only,
            },
        }
        self.report["source_receipts_before"] = self.source_receipts
        self.package_clone = clone_with_apfs(host_path, self.package_clone)
        self.instance_clone = clone_with_apfs(instance_path, self.instance_clone)
        clone_runtime = self.instance_clone / "runtime"
        self.netsim_tmpdir = create_private_netsim_tmpdir(clone_runtime)
        self.report["netsim"] = {
            "tmpdir": str(self.netsim_tmpdir) + os.sep,
            "scope": "clone-owned-per-launch",
            "environment_keys": ["TMPDIR", "ANDROID_TMP", "NETSIM_INSTANCE", "NETSIM_ARGS"],
            "global_discovery_namespace": False,
            "retained_until_run_cleanup": True,
        }
        # Keep the disposable clone receipt in the same mode as the
        # protected source receipt.  In full-state mode this includes the
        # content hashes of large package files, so the copy check cannot
        # compare a metadata-only digest with a full-content digest.
        host_clone_tree = tree_identity(self.package_clone, include_content=self.args.hash_large_state)
        instance_clone_tree = tree_identity(self.instance_clone, include_content=self.args.hash_large_state)
        self.report["clone_receipts"] = {
            "host_package": {
                "tree": host_clone_tree,
                "matches_host_source": host_clone_tree["entries_sha256"] == self.source_receipts["host_package"]["tree"]["entries_sha256"],
            },
            "instance": {
                "tree": instance_clone_tree,
                "matches_instance_source": instance_clone_tree["entries_sha256"] == self.source_receipts["instance"]["tree"]["entries_sha256"],
            },
            "method": "cp -cR (APFS copy-on-write)",
            "complete_source_tree_cloned_before_mutation": True,
        }
        if not self.report["clone_receipts"]["host_package"]["matches_host_source"] or not self.report["clone_receipts"]["instance"]["matches_instance_source"]:
            fail("APFS clone receipt does not match its protected source tree")
        clone_avd = find_instance_avd(self.instance_clone)
        clone_backing_before_rebase = inspect_userdata_backing_chains(
            self.instance_clone,
            self.qemu_img,
            allowed_external_roots=(source_avd,),
        )
        clone_auxiliary_before_rebase = inspect_auxiliary_backing_chains(
            self.instance_clone,
            self.qemu_img,
            allowed_external_roots=(source_avd,),
        )
        clone_userdata_before_rebase = complete_backing_file_receipts(
            self.instance_clone,
            clone_backing_before_rebase,
            clone_auxiliary_before_rebase,
        )
        clone_userdata_only_before_rebase = primary_userdata_receipt_from_complete(clone_userdata_before_rebase)
        rebase_operations = rebase_disposable_backing_chains(
            source_backing,
            clone_backing_before_rebase,
            source_avd,
            clone_avd,
            self.qemu_img,
        )
        auxiliary_rebase_operations = rebase_disposable_backing_chains(
            source_auxiliary_backing,
            clone_auxiliary_before_rebase,
            source_avd,
            clone_avd,
            self.qemu_img,
        )
        clone_backing_after_rebase = inspect_userdata_backing_chains(self.instance_clone, self.qemu_img)
        clone_auxiliary_after_rebase = inspect_auxiliary_backing_chains(self.instance_clone, self.qemu_img)
        self.report["clone_receipts"]["userdata_backing"] = {
            "source_before": source_backing,
            "clone_before_rebase": clone_backing_before_rebase,
            "clone_after_rebase": clone_backing_after_rebase,
            "clone_userdata_before_rebase": clone_userdata_before_rebase,
            "clone_userdata_only_before_rebase": clone_userdata_only_before_rebase,
            "matches_source_before_rebase": userdata_receipts_match(clone_userdata_before_rebase, source_userdata),
            "rebase_operations": rebase_operations,
            "source_untouched": True,
        }
        self.report["clone_receipts"]["auxiliary_backing"] = {
            "source_before": source_auxiliary_backing,
            "clone_before_rebase": clone_auxiliary_before_rebase,
            "clone_after_rebase": clone_auxiliary_after_rebase,
            "rebase_operations": auxiliary_rebase_operations,
            "source_untouched": True,
        }
        if not self.report["clone_receipts"]["userdata_backing"]["matches_source_before_rebase"]:
            fail("APFS clone userdata files do not match protected source before backing repair")
        stage = stage_candidate_guest(host_path, candidate_path, self.package_clone, self.packages["base"], self.packages["candidate"])
        self.report["staged_guest"] = stage
        self.report["avd"] = prepare_avd_clone(self.instance_clone, self.package_clone, self.args.console_port, self.args.grpc_port)
        # The staged package is deliberately not a production package.  Its
        # manifest is refreshed only so the run receipt can inspect the clone.
        staged_manifest_path = self.package_clone / "system.json"
        staged_manifest = read_json(staged_manifest_path)
        staged_manifest["release_id"] = f"upgrade-validation-{self.packages['candidate']['manifest_release_id']}"
        staged_manifest["guest_source_provenance"] = {
            "path": GUEST_PROVENANCE_REL,
            "sha256": self.packages["candidate"]["guest_provenance_sha256"],
        }
        validation_rel = "provenance/upgrade/managed-guest-upgrade-validation.json"
        staged_manifest["files"] = inventory(self.package_clone)
        write_json_atomic(staged_manifest_path, staged_manifest)
        validation_receipt = {
            "schema": "meomeoplayer.managed-guest-upgrade-staged.v1",
            "offline": self.offline,
            "source_receipts_before": self.source_receipts,
            "staged_package_manifest_sha256": sha256(staged_manifest_path),
            "candidate_userdata_copied": False,
            "candidate_system": str(candidate_path),
            "base_system": str(base_path),
            "protected_host_system": str(host_path),
        }
        write_json_atomic(self.package_clone / validation_rel, validation_receipt)
        staged_manifest["files"] = inventory(self.package_clone)
        write_json_atomic(staged_manifest_path, staged_manifest)
        if inventory(self.package_clone) != read_json(staged_manifest_path)["files"]:
            fail("staged package inventory is unstable after validation receipt")
        self.report["staged_package"] = {
            "path": str(self.package_clone),
            "manifest_sha256": sha256(staged_manifest_path),
            "validation_receipt": str(self.package_clone / validation_rel),
        }

    def environment(self) -> dict[str, str]:
        avd = Path(self.report["avd"]["avd_home"])
        user_home = self.instance_clone / "user-home"
        user_home.mkdir(parents=True, exist_ok=True)
        if self.netsim_tmpdir is None:
            fail("private netsim TMPDIR was not prepared before launch")
        env = dict(os.environ)
        env.update({
            "ANDROID_SDK_ROOT": str(self.package_clone),
            "ANDROID_HOME": str(self.package_clone),
            "ANDROID_AVD_HOME": str(avd),
            "ANDROID_USER_HOME": str(user_home),
            "ANDROID_EMULATOR_HOME": str(user_home),
            "ANDROID_ADB_SERVER_PORT": str(self.args.adb_server_port),
            "ADB_SERVER_PORT": str(self.args.adb_server_port),
            "LANG": "C.UTF-8",
            # The packet-streamer client always addresses netsim instance 1;
            # prevent inherited shell settings from selecting another ini or
            # appending unsupported daemon arguments.
            "NETSIM_INSTANCE": "1",
            "NETSIM_ARGS": "",
        })
        # QEMU passes this environment through to its child netsimd process.
        # The controller's gRPC port is intentionally not treated as a
        # netsim namespace boundary.
        env["TMPDIR"] = verified_private_netsim_tmpdir(self.netsim_tmpdir, self.instance_clone / "runtime")
        # netsimd's artifact/log root follows ANDROID_TMP independently of
        # POSIX TMPDIR; keep both values in the same fresh clone namespace.
        env["ANDROID_TMP"] = env["TMPDIR"]
        return env

    def launch(self) -> None:
        self.adb = require_regular(self.package_clone / "platform-tools/adb", "staged platform-tools adb")
        engine = require_regular(self.package_clone / "emulator/emulator", "staged emulator")
        log_path = self.run_root / "emulator.log"
        log_file = log_path.open("w", encoding="utf-8")
        self.log_file = log_file
        name = self.report["avd"]["avd_name"]
        args = [str(engine), "-avd", name, "-gpu", "host", "-no-window", "-no-snapshot", "-no-snapshot-save", "-no-boot-anim", "-no-audio", "-no-metrics", "-grpc-use-token", "-idle-grpc-timeout", "1800", "-port", str(self.args.console_port), "-grpc", str(self.args.grpc_port), "-skin", "1600x900", "-prop", "qemu.hw.mainkeys=1", "-timezone", "Asia/Ho_Chi_Minh"]
        launch_environment = self.environment()
        self.report["launch"] = {
            "args": args,
            "log": str(log_path),
            "serial": f"emulator-{self.args.console_port}",
            "tmpdir": launch_environment["TMPDIR"],
        }
        self.engine = subprocess.Popen(args, cwd=str(self.run_root), env=launch_environment, stdout=log_file, stderr=subprocess.STDOUT, start_new_session=True, text=True)
        self.report["launch"]["pid"] = self.engine.pid
        self.report["launch"]["process_group"] = self.engine.pid
        self.report["launch"]["_log_file"] = str(log_path)

    def adb_call(self, *arguments: str, timeout: float = 30.0, check: bool = False) -> tuple[int, str]:
        assert self.adb is not None
        command = [str(self.adb), "-P", str(self.args.adb_server_port), "-s", f"emulator-{self.args.console_port}", *arguments]
        result = run_command(command, env=self.adb_env, timeout=timeout, check=False)
        if check and result.returncode != 0:
            fail(f"ADB command failed ({result.returncode}): {' '.join(arguments)}\n{clip(result.stdout)}")
        return result.returncode, result.stdout

    def start_adb(self) -> None:
        assert self.adb is not None
        self.adb_env = self.environment()
        self.adb_env.pop("ADB_SERVER_SOCKET", None)
        self.adb_env.pop("ANDROID_ADB_SERVER_ADDRESS", None)
        result = run_command([str(self.adb), "-P", str(self.args.adb_server_port), "start-server"], env=self.adb_env, timeout=30.0, check=False)
        if result.returncode != 0:
            fail(f"private ADB server failed to start: {clip(result.stdout)}")
        self.adb_started = True
        self.report["adb"] = {"path": str(self.adb), "server_port": self.args.adb_server_port, "serial": f"emulator-{self.args.console_port}"}

    def wait_boot(self) -> None:
        deadline = time.monotonic() + self.args.boot_timeout
        last = ""
        while time.monotonic() < deadline:
            if self.engine and self.engine.poll() is not None:
                fail(f"staged emulator exited before boot: {self.engine.returncode}")
            code, value = self.adb_call("shell", "getprop", "sys.boot_completed", timeout=10.0)
            last = value.strip()
            if code == 0 and last == "1":
                return
            time.sleep(1.0)
        fail(f"candidate clone did not boot within {self.args.boot_timeout}s; last sys.boot_completed={last!r}")

    def collect_runtime(self) -> dict[str, Any]:
        # Restarting adbd inside the cloned data partition is the only
        # intentional runtime mutation.  No rootctl enable/grant is issued.
        root_code, root_output = self.adb_call("root", timeout=30.0)
        time.sleep(2.0)
        _, identity = self.adb_call("shell", "id", timeout=20.0)
        _, boot_id = self.adb_call("shell", "cat", "/proc/sys/kernel/random/boot_id", timeout=10.0)
        _, props = self.adb_call("shell", "getprop", timeout=30.0)
        _, selinux = self.adb_call("shell", "getenforce", timeout=10.0)
        _, root_status_output = self.adb_call("shell", "/system/bin/meomeo-rootctl", "status", timeout=20.0)
        root_status = parse_root_status(root_status_output)
        _, root_paths = self.adb_call("shell", "pm", "path", "dev.meomeoplayer.root", timeout=20.0)
        _, home_paths = self.adb_call("shell", "pm", "path", "dev.meomeoplayer.home", timeout=20.0)
        _, home_resolved = self.adb_call("shell", "cmd", "package", "resolve-activity", "--brief", "--user", "0", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME", timeout=20.0)
        _, store_paths = self.adb_call("shell", "pm", "path", "com.android.vending", timeout=20.0)
        _, gms_paths = self.adb_call("shell", "pm", "path", "com.google.android.gms", timeout=20.0)
        _, gsf_paths = self.adb_call("shell", "pm", "path", "com.google.android.gsf", timeout=20.0)
        _, avc = self.adb_call("shell", "logcat", "-b", "all", "-d", "-t", "400", timeout=30.0)
        evidence: dict[str, Any] = {
            "boot_completed": "1",
            "boot_id": boot_id.strip(),
            "id": identity.strip(),
            "adb_root_exit": root_code,
            "adb_root_output": clip(root_output),
            "getprop": clip(props),
            "selinux": selinux.strip(),
            "root_status": root_status,
            "home": {"paths": home_paths.strip(), "resolved": home_resolved.strip()},
            "root_ui": {"paths": root_paths.strip()},
            "store": {"paths": store_paths.strip()},
            "gms": {"paths": gms_paths.strip()},
            "gsf": {"paths": gsf_paths.strip()},
            "selinux_diagnostics": [line.strip() for line in avc.splitlines() if "avc: denied" in line.lower() and ("meomeo" in line.lower() or "root" in line.lower())][-32:],
            "source_userdata_not_copied": self.report.get("staged_guest", {}).get("candidate_userdata_copy_forbidden") is True and self.report.get("staged_guest", {}).get("skipped_candidate_paths") == [IMAGE_REL["userdata"]],
        }
        # ``getprop`` is intentionally retained as text for later auditing;
        # only the stable identity values are interpreted here.
        evidence["properties"] = {key: value for key, value in re.findall(r"\[([^]]+)\]: \[([^]]*)\]", props) if key.startswith(("ro.build.", "ro.product.", "ro.boot."))}
        evidence["boot_id_valid"] = bool(BOOT_ID_RE.fullmatch(evidence["boot_id"]))
        evidence["root_process"] = self._root_process_evidence()
        runtime_packages = self._collect_runtime_packages()
        evidence["packages"] = runtime_packages
        evidence["signers"] = {package: record.get("base_certificate_sha256") for package, record in runtime_packages.items()}
        baseline_results: dict[str, Any] = {}
        baseline_errors: dict[str, str] = {}
        for package in RUNTIME_BASELINE_REQUIRED_PACKAGES:
            try:
                baseline_results[package] = compare_runtime_package_to_baseline(package, runtime_packages.get(package, {}), self.baseline)
            except UpgradeValidationError as error:
                baseline_errors[package] = str(error)
                baseline_results[package] = {"package": package, "passed": False, "error": str(error)}
        evidence["baseline_runtime_continuity"] = {
            "schema": self.baseline["schema"],
            "path": self.baseline["path"],
            "sha256": self.baseline["sha256"],
            "baseline_boot_id": self.baseline["boot_id"],
            "baseline_serial": self.baseline["serial"],
            "packages": baseline_results,
            "passed": not baseline_errors,
        }
        expected_signers = {
            "dev.meomeoplayer.home": self.args.platform_cert_sha256.lower(),
            "dev.meomeoplayer.root": self.args.platform_cert_sha256.lower(),
        }
        expected_signers.update({
            package: self.baseline["packages"][package]["base_certificate_sha256"]
            for package in RUNTIME_BASELINE_REQUIRED_PACKAGES
        })
        evidence["signer_expected"] = expected_signers
        self.report["runtime_partial"] = evidence
        if baseline_errors:
            fail(f"runtime baseline continuity failed: {baseline_errors}")
        verdict = evaluate_runtime_evidence(evidence, {"signers": expected_signers, "baseline_runtime_required": True})
        evidence["verdict"] = verdict
        if not verdict["passed"]:
            fail(f"candidate runtime gate failed: {[name for name, passed in verdict['checks'].items() if not passed]}")
        return evidence

    def _root_process_evidence(self) -> dict[str, Any]:
        _, pid_output = self.adb_call("shell", "pidof", "meomeorootd", timeout=10.0)
        pids = [token for token in pid_output.split() if token.isdigit()]
        contexts: dict[str, str] = {}
        for pid in pids[:4]:
            _, context = self.adb_call("shell", "cat", f"/proc/{pid}/attr/current", timeout=10.0)
            contexts[pid] = context.strip()
        return {"pids": pids, "contexts": contexts, "present": bool(pids)}

    def _package_version_code(self, package: str) -> str | None:
        code, output = self.adb_call("shell", "dumpsys", "package", package, timeout=30.0)
        if code != 0:
            return None
        match = VERSION_CODE_RE.search(output)
        return match.group(1) if match else None

    def _collect_runtime_packages(self) -> dict[str, dict[str, Any]]:
        apksigner = self.args.apksigner
        if not apksigner:
            fail("--apksigner is required for runtime signer evidence")
        package_results: dict[str, dict[str, Any]] = {}
        apk_root = self.run_root / "runtime-apks"
        apk_root.mkdir(parents=True, exist_ok=True)
        for package in CORE_PACKAGES:
            code, paths_output = self.adb_call("shell", "pm", "path", package, timeout=20.0)
            paths = [line.strip()[len("package:"):] for line in paths_output.splitlines() if line.strip().startswith("package:")]
            if code != 0:
                paths = []
            version_code = self._package_version_code(package) if paths else None
            try:
                normalized_paths = normalize_device_apk_paths(paths, f"runtime {package}")
            except UpgradeValidationError:
                normalized_paths = []
            apk_hashes: dict[str, str] = {}
            apk_signers: dict[str, str | None] = {}
            apk_v3: dict[str, bool] = {}
            apk_receipts: dict[str, dict[str, Any]] = {}
            package_root = apk_root / package.replace(".", "_")
            package_root.mkdir(parents=True, exist_ok=True)
            for index, apk_path in enumerate(normalized_paths):
                local = package_root / f"{index:02d}-{sha256_bytes(apk_path.encode('utf-8'))[:16]}.apk"
                pull = run_command(
                    [str(self.adb), "-P", str(self.args.adb_server_port), "-s", f"emulator-{self.args.console_port}", "pull", apk_path, str(local)],
                    env=self.adb_env,
                    timeout=60.0,
                    check=False,
                )
                if pull.returncode != 0 or not local.is_file():
                    apk_receipts[apk_path] = {"local": str(local), "pull_exit": pull.returncode, "pulled": False}
                    continue
                digest = sha256(local)
                verify = run_command([str(apksigner), "verify", "--verbose", "--print-certs", str(local)], timeout=60.0, check=False)
                signer = parse_signer_output(verify.stdout)
                v3_verified = verify.returncode == 0 and parse_v3_verification(verify.stdout)
                apk_hashes[apk_path] = digest
                apk_signers[apk_path] = signer
                apk_v3[apk_path] = v3_verified
                apk_receipts[apk_path] = {
                    "local": str(local),
                    "sha256": digest,
                    "apksigner_exit": verify.returncode,
                    "signer_cert_sha256": signer,
                    "v3_verified": v3_verified,
                    "pulled": True,
                }
            base = base_apk_path(normalized_paths, f"runtime {package}") if normalized_paths else None
            package_results[package] = {
                "version_code": version_code,
                "paths": normalized_paths,
                "apk_sha256": {path: apk_hashes[path] for path in sorted(apk_hashes)},
                "base_path": base,
                "base_certificate_sha256": apk_signers.get(base) if base else None,
                "base_v3_verified": apk_v3.get(base, False) if base else False,
                "apk_receipts": apk_receipts,
            }
        return package_results

    def _collect_signers(self) -> dict[str, str | None]:
        """Compatibility helper for callers that only need signer digests."""

        records = self._collect_runtime_packages()
        return {package: record.get("base_certificate_sha256") for package, record in records.items()}

    def owned_processes(self) -> list[int]:
        needles = (str(self.run_root), str(self.package_clone), str(self.instance_clone))
        result = subprocess.run(["ps", "-axo", "pid=,command="], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
        pids: list[int] = []
        for line in result.stdout.splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) != 2 or not parts[0].isdigit() or not any(needle in parts[1] for needle in needles):
                continue
            pid = int(parts[0])
            if pid not in {os.getpid(), self.engine.pid if self.engine else -1}:
                pids.append(pid)
        if self.engine and self.engine.poll() is None:
            pids.append(self.engine.pid)
        return sorted(set(pids))

    def cleanup(self) -> None:
        cleanup_errors: list[str] = []
        if self.engine and self.engine.poll() is None:
            try:
                self.adb_call("emu", "kill", timeout=10.0)
            except Exception as error:
                cleanup_errors.append(f"adb emu kill: {error}")
        pids = self.owned_processes()
        for pid in pids:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            except OSError as error:
                cleanup_errors.append(f"SIGTERM {pid}: {error}")
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline and self.owned_processes():
            time.sleep(0.2)
        for pid in self.owned_processes():
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except OSError as error:
                cleanup_errors.append(f"SIGKILL {pid}: {error}")
        if self.adb_started and self.adb:
            result = run_command([str(self.adb), "-P", str(self.args.adb_server_port), "kill-server"], env=self.adb_env, timeout=15.0, check=False)
            if result.returncode != 0:
                cleanup_errors.append(f"adb kill-server: {clip(result.stdout)}")
        if self.log_file is not None:
            try:
                self.log_file.close()
            except OSError as error:
                cleanup_errors.append(f"close emulator log: {error}")
        remaining = self.owned_processes()
        self.report["cleanup"] = {"attempted": True, "errors": cleanup_errors, "remaining_owned_processes": remaining, "complete": not remaining and not cleanup_errors}

    def verify_sources_after(self) -> None:
        sources = {
            "base_package": Path(self.args.base_system).expanduser().resolve(),
            "candidate_package": Path(self.args.candidate_system).expanduser().resolve(),
            "host_package": Path(self.args.host_system).expanduser().resolve(),
            "instance": Path(self.args.instance).expanduser().resolve(),
        }
        after: dict[str, Any] = {}
        tree_errors: list[str] = []
        for key, source in sources.items():
            before = self.source_receipts[key]
            before_tree = before["tree"]
            now_tree = tree_identity(source, include_content=self.args.hash_large_state)
            after[key] = {"tree": now_tree, "same_entries_sha256": now_tree["entries_sha256"] == before_tree["entries_sha256"]}
            if key != "instance" and sha256(source / "system.json") != before["manifest_sha256"]:
                tree_errors.append(f"protected {key} system.json changed during clone validation")
            if not after[key]["same_entries_sha256"]:
                tree_errors.append(f"protected {key} tree identity changed during clone validation")
        self.report["source_receipts_after"] = after
        if tree_errors:
            fail("; ".join(tree_errors))
        source_backing_before = self.report.get("source_backing_chain_before")
        source_auxiliary_before = self.report.get("source_auxiliary_backing_chain_before")
        if not isinstance(source_backing_before, Mapping) or not isinstance(source_auxiliary_before, Mapping):
            fail("source backing receipts were not captured before clone validation")
        instance_userdata_after = complete_backing_file_receipts(
            sources["instance"],
            source_backing_before,
            source_auxiliary_before,
        )
        instance_userdata_only_after = primary_userdata_receipt_from_complete(instance_userdata_after)
        instance_userdata_before = self.source_receipts["instance"]["userdata"]
        userdata_same = userdata_receipts_match(instance_userdata_after, instance_userdata_before)
        self.report["source_userdata_receipt_after"] = {
            "receipt": instance_userdata_after,
            "same_as_before": userdata_same,
        }
        self.report["source_userdata_only_receipt_after"] = {
            "receipt": instance_userdata_only_after,
            "same_as_before": userdata_receipts_match(
                instance_userdata_only_after,
                self.source_receipts["instance"]["userdata_only"],
            ),
        }
        if not userdata_same:
            fail("protected source userdata/cache/encryption chain bytes changed during clone validation")
        if self.qemu_img is None:
            fail("qemu-img was not resolved for source backing-chain receipt")
        source_backing_after = inspect_userdata_backing_chains(sources["instance"], self.qemu_img)
        source_chain_same = (
            isinstance(source_backing_before, Mapping)
            and source_backing_after.get("images") == source_backing_before.get("images")
        )
        self.report["source_backing_chain_after"] = {
            "receipt": source_backing_after,
            "same_as_before": source_chain_same,
        }
        if not source_chain_same:
            fail("protected source userdata backing chain changed during clone validation")
        source_auxiliary_after = inspect_auxiliary_backing_chains(sources["instance"], self.qemu_img)
        source_auxiliary_before = self.report.get("source_auxiliary_backing_chain_before")
        source_auxiliary_same = (
            isinstance(source_auxiliary_before, Mapping)
            and source_auxiliary_after.get("images") == source_auxiliary_before.get("images")
        )
        self.report["source_auxiliary_backing_chain_after"] = {
            "receipt": source_auxiliary_after,
            "same_as_before": source_auxiliary_same,
        }
        if not source_auxiliary_same:
            fail("protected source cache/encryption backing chain changed during clone validation")

    def run(self) -> int:
        try:
            self.assert_safe_paths()
            self.prepare()
            if not all(port_available(port) for port in (self.args.console_port, self.args.console_port + 1, self.args.grpc_port, self.args.adb_server_port)):
                fail("one or more private ports are already in use")
            self.launch()
            self.start_adb()
            self.wait_boot()
            self.report["runtime"] = self.collect_runtime()
            self.report["status"] = "passed"
            return 0
        except Exception as error:
            self.report["status"] = "failed"
            self.report["error"] = str(error)
            return 1
        finally:
            self.cleanup()
            if self.source_receipts:
                try:
                    self.verify_sources_after()
                except Exception as error:
                    self.report["source_receipts_after_error"] = str(error)
                    if self.report.get("status") == "passed":
                        self.report["status"] = "failed"
                        self.report["error"] = f"source immutability receipt failed: {error}"
            if self.report.get("status") == "passed" and not self.report.get("cleanup", {}).get("complete"):
                self.report["status"] = "failed"
                self.report["error"] = "owned-process cleanup did not complete cleanly"
            self.report["finished_at"] = dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")
            write_json_atomic(self.run_root / "validation-report.json", self.report)
            print(json.dumps({"status": self.report["status"], "report": str(self.run_root / "validation-report.json"), "error": self.report.get("error")}, sort_keys=True), flush=True)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", type=Path, required=True, help="old managed package whose guest/data family is being preserved")
    parser.add_argument("--candidate-system", type=Path, required=True, help="exact candidate managed package; no candidate is inferred")
    parser.add_argument("--host-system", type=Path, required=True, help="protected host package used as the clone source")
    parser.add_argument("--instance", type=Path, required=True, help="complete offline instance directory, including avd-home and user-home")
    parser.add_argument("--output", type=Path, required=True, help="new run-scoped output directory; it must not already exist")
    parser.add_argument(
        "--gms-bundle",
        type=Path,
        help="operator-provided Google bundle directory; forbidden for an AOSP-only pair",
    )
    parser.add_argument("--fresh-boot-proof", type=Path, help="independent passed fresh-candidate boot receipt (required unless --preflight-only)")
    parser.add_argument(
        "--fresh-boot-companion-receipt",
        type=Path,
        help="optional 120-second raw full-guest Store/Home/root receipt; valid only with a native lifecycle proof",
    )
    parser.add_argument("--baseline-runtime-evidence", type=Path, help="hash-bound meomeoplayer.runtime-app-baseline.v1 captured from the live D53 before shutdown (required for a clone boot)")
    parser.add_argument("--root-protocol", type=Path, default=ROOT / "GuestTools/MeoMeoRoot", help="root protocol source root")
    parser.add_argument("--qemu-img", type=Path, help="qemu-img used for read-only userdata backing-chain inspection (defaults to PATH)")
    parser.add_argument("--apksigner", type=Path, help="apksigner executable used for runtime signer evidence")
    parser.add_argument("--platform-cert-sha256", required=True, help="expected platform signer SHA-256 for Home and Root UI APKs")
    parser.add_argument("--console-port", type=int, default=5664)
    parser.add_argument("--grpc-port", type=int, default=8664)
    parser.add_argument("--adb-server-port", type=int, default=5064)
    parser.add_argument("--boot-timeout", type=float, default=600.0)
    parser.add_argument("--preflight-only", action="store_true", help="offline checks only; does not clone or boot")
    parser.add_argument("--hash-large-state", action="store_true", help="hash every instance file, including large sparse disks")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if not args.preflight_only and not args.hash_large_state:
            fail("--hash-large-state is required for a booting clone; full source-tree content hashes are part of the adoption proof")
        if not SHA256_RE.fullmatch(args.platform_cert_sha256.lower()):
            fail("--platform-cert-sha256 must be a 64-character hexadecimal digest")
        args.platform_cert_sha256 = args.platform_cert_sha256.lower()
        assert_private_ports((args.console_port, args.console_port + 1, args.grpc_port, args.adb_server_port))
        base = validate_package(args.base_system, "base package")
        candidate = validate_package(args.candidate_system, "candidate package")
        host = validate_package(args.host_system, "protected host package")
        gms = None if args.gms_bundle is None else validate_gms_bundle(args.gms_bundle)
        protocol = read_protocol_contract(args.root_protocol)
        offline = validate_offline_pair(base, candidate, host, gms, protocol)
        if offline["distribution"]["mode"] == AOSP_ONLY_DISTRIBUTION_MODE and not args.preflight_only:
            fail("AOSP-only upgrade validation currently supports --preflight-only only; no AOSP clone boot is claimed")
        baseline = None
        if args.baseline_runtime_evidence is not None:
            baseline = validate_runtime_baseline(args.baseline_runtime_evidence)
            offline["baseline_runtime_evidence"] = {
                "path": baseline["path"],
                "sha256": baseline["sha256"],
                "schema": baseline["schema"],
                "boot_id": baseline["boot_id"],
                "serial": baseline["serial"],
                "packages": baseline["packages"],
            }
        elif not args.preflight_only:
            fail("--baseline-runtime-evidence is required for a clone boot; capture it from the live D53 before shutdown")
        if args.fresh_boot_proof is not None:
            fresh_boot = validate_fresh_boot_proof(args.fresh_boot_proof, candidate)
            offline["fresh_boot_proof"] = fresh_boot
            if args.fresh_boot_companion_receipt is not None:
                if fresh_boot.get("shape") != NATIVE_LIFECYCLE_PROOF_SHAPE:
                    fail("--fresh-boot-companion-receipt is valid only with a native lifecycle fresh-boot proof")
                offline["fresh_boot_companion_receipt"] = validate_fresh_boot_companion_receipt(
                    args.fresh_boot_companion_receipt,
                    candidate,
                )
        elif args.fresh_boot_companion_receipt is not None:
            fail("--fresh-boot-companion-receipt requires a native --fresh-boot-proof")
        elif not args.preflight_only:
            fail("--fresh-boot-proof is required for a clone boot; use --preflight-only only for offline checks")
        if args.preflight_only:
            output = Path(args.output).expanduser().resolve()
            if output.exists() or os.path.lexists(output):
                fail(f"preflight output already exists: {output}")
            output.parent.mkdir(parents=True, exist_ok=True)
            report = {
                "schema": SCHEMA,
                "status": "preflight_passed",
                "offline": offline,
                "packages": {key: {"path": value["path"], "manifest_sha256": value["manifest_sha256"], "release_id": value["manifest_release_id"]} for key, value in {"base": base, "candidate": candidate, "host": host}.items()},
                "policy": {"production_cutover": False, "installed": False, "candidate_userdata_copy_forbidden": True, "runtime_baseline_continuity_required_for_boot": True},
            }
            if baseline is not None:
                report["baseline_runtime_evidence"] = offline["baseline_runtime_evidence"]
            write_json_atomic(output, report)
            print(json.dumps({"status": "preflight_passed", "report": str(output)}, sort_keys=True))
            return 0
        output_path = Path(args.output).expanduser()
        if output_path.exists() or os.path.lexists(output_path):
            fail(f"booting output run root already exists; refusing reuse: {output_path}")
        if not args.apksigner:
            fail("--apksigner is required for a booting run")
        if baseline is None:
            fail("--baseline-runtime-evidence is required for a clone boot")
        args.apksigner = require_regular(args.apksigner, "apksigner")
        runner = CloneRunner(args, offline, {"base": base, "candidate": candidate, "host": host}, gms, protocol, baseline)
        return runner.run()
    except UpgradeValidationError as error:
        print(f"validate-managed-guest-upgrade-clone: error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
