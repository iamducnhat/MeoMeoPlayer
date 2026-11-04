#!/usr/bin/env python3
"""Validate and compare a distributable MeoMeo Android system package.

This validator is intentionally independent from the Swift runtime.  The app
builder uses it at the packaging boundary so an AOSP-only ``.meomeosystem``
cannot be embedded unless its complete inventory, provenance wrappers, and
Google-free distribution audit are all still internally consistent.

The validator hashes the bytes of every regular file and the UTF-8 target of
every relative symlink.  ``--compare`` performs the same validation on two
packages and proves that their complete byte inventories are identical.  This
is the copy gate used after embedding the package in the app bundle; it also
protects nested Mach-O code-signature bytes because they are included in the
regular-file SHA-256 inventory.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import sys
from typing import Any


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
GUEST_SCHEMA = "meomeoplayer.managed-android-guest-provenance.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
AOSP_AUDIT_SCHEMA = "meomeoplayer.aosp-only-distribution-audit.v1"
AOSP_MODE = "AOSP_ONLY"
AOSP_GOOGLE_STATUS = "EXCLUDED_FROM_BUILD"
PRODUCT = "MeoMeoPlayer"
PRODUCT_ID = "meomeo_arm64"
PACKAGE_ID = "meomeoplayer;android-16;arm64-v8a"
ABI = "arm64-v8a"
API_LEVEL = 36
IMAGE_ROOT = "system-images/android-36/meomeo/arm64-v8a/"
HASH_RE = re.compile(r"^[0-9a-f]{64}$")
RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
MAX_MANIFEST_BYTES = 4 * 1024 * 1024
MAX_JSON_BYTES = 4 * 1024 * 1024
CHUNK_BYTES = 1024 * 1024

REQUIRED_IMAGE_BASENAMES = {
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


class ValidationError(ValueError):
    """A package failed an explicit distribution contract."""


def fail(message: str) -> None:
    raise ValidationError(message)


def regular_file(path: Path, label: str) -> Path:
    try:
        info = path.lstat()
    except OSError as exc:
        fail(f"{label} is not readable: {path}: {exc}")
    if not stat.S_ISREG(info.st_mode):
        fail(f"{label} must be a regular file: {path}")
    return path


def package_directory(path_value: str | os.PathLike[str]) -> Path:
    path = Path(path_value).expanduser()
    if not path.is_absolute():
        fail(f"package path must be absolute: {path}")
    try:
        info = path.lstat()
    except OSError as exc:
        fail(f"package cannot be inspected: {path}: {exc}")
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
        fail(f"package must be a real directory, not a symlink: {path}")
    if path.name != "MeoMeoAndroid.meomeosystem" and not path.name.endswith(".meomeosystem"):
        fail(f"package directory must use the .meomeosystem extension: {path}")
    return path


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as source:
            for block in iter(lambda: source.read(CHUNK_BYTES), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")
    return digest.hexdigest()


def load_object(path: Path, label: str, max_bytes: int = MAX_JSON_BYTES) -> dict[str, Any]:
    regular_file(path, label)
    if path.stat().st_size > max_bytes:
        fail(f"{label} is too large: {path}")
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not parse {label}: {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object: {path}")
    return value


def required_string(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        fail(f"{label} must be a non-empty string")
    return value


def required_hash(value: Any, label: str) -> str:
    result = required_string(value, label).lower()
    if not HASH_RE.fullmatch(result):
        fail(f"{label} must be a SHA-256 digest")
    return result


def safe_relative_path(value: Any, label: str) -> str:
    raw = required_string(value, label)
    if "\\" in raw or "\x00" in raw:
        fail(f"{label} contains an invalid path")
    parsed = PurePosixPath(raw)
    if parsed.is_absolute() or not parsed.parts or ".." in parsed.parts or "." in parsed.parts:
        fail(f"{label} must be a normalized relative path")
    normalized = parsed.as_posix()
    if normalized != raw:
        fail(f"{label} is not normalized")
    return normalized


def path_state(root: Path, relative: str) -> tuple[str, int, str, str | None]:
    path = root / relative
    try:
        info = path.lstat()
    except FileNotFoundError:
        fail(f"manifest entry is missing from package: {relative}")
    except OSError as exc:
        fail(f"could not inspect package entry {relative}: {exc}")
    if stat.S_ISREG(info.st_mode):
        digest = sha256_file(path)
        return "regular", info.st_size, digest, None
    if stat.S_ISLNK(info.st_mode):
        target = os.readlink(path)
        if not target or "\x00" in target or target.startswith("/") or "\\" in target:
            fail(f"package symlink is not relative and internal: {relative}")
        target_path = PurePosixPath(relative).parent.joinpath(target)
        if target_path.is_absolute() or ".." in target_path.parts:
            fail(f"package symlink escapes package: {relative} -> {target}")
        target_bytes = target.encode("utf-8")
        return "symlink", len(target_bytes), sha256_bytes(target_bytes), target
    fail(f"package contains an unsupported special file: {relative}")


def discover_entries(root: Path) -> dict[str, dict[str, Any]]:
    entries: dict[str, dict[str, Any]] = {}
    for current, directories, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        directories[:] = sorted(directories)
        files[:] = sorted(files)
        # A symlinked directory is still a symlink entry, not a traversal root.
        # Normal directories are implicit in ``system.json``.  Only a
        # symlinked directory is an inventory entry; ``os.walk`` must not
        # descend through it because relative links are part of the package
        # contract rather than host filesystem aliases.
        symlink_directories = [name for name in directories if (current_path / name).is_symlink()]
        names = symlink_directories + list(files)
        for name in names:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if relative == "system.json":
                continue
            kind, size, digest, target = path_state(root, relative)
            if relative in entries:
                fail(f"package contains duplicate inventory path: {relative}")
            entry: dict[str, Any] = {
                "path": relative,
                "kind": kind,
                "size": size,
                "sha256": digest,
            }
            if target is not None:
                entry["target"] = target
            entries[relative] = entry
            if kind == "symlink" and name in directories:
                directories.remove(name)
    return entries


def validate_inventory(root: Path, manifest: dict[str, Any]) -> tuple[dict[str, dict[str, Any]], int]:
    raw_entries = manifest.get("files")
    if not isinstance(raw_entries, list) or not raw_entries:
        fail("system.json files must be a non-empty array")
    declared: dict[str, dict[str, Any]] = {}
    logical_bytes = 0
    for index, raw in enumerate(raw_entries):
        if not isinstance(raw, dict):
            fail(f"system.json files[{index}] must be an object")
        relative = safe_relative_path(raw.get("path"), f"system.json files[{index}].path")
        if relative in declared:
            fail(f"system.json lists a duplicate path: {relative}")
        kind = raw.get("kind", "regular")
        if kind not in {"regular", "symlink"}:
            fail(f"system.json files[{index}].kind is unsupported: {kind!r}")
        size = raw.get("size")
        if isinstance(size, bool) or not isinstance(size, int) or size < 0:
            fail(f"system.json files[{index}].size is invalid")
        digest = required_hash(raw.get("sha256"), f"system.json files[{index}].sha256")
        entry: dict[str, Any] = {"path": relative, "kind": kind, "size": size, "sha256": digest}
        if kind == "symlink":
            target = required_string(raw.get("target"), f"system.json files[{index}].target")
            if target.startswith("/") or "\\" in target or "\x00" in target:
                fail(f"system.json files[{index}].target must be relative")
            if ".." in PurePosixPath(relative).parent.joinpath(target).parts:
                fail(f"system.json files[{index}].target escapes package")
            entry["target"] = target
        elif raw.get("target") is not None:
            fail(f"system.json files[{index}] regular entries must not carry target")
        declared[relative] = entry
        logical_bytes += size
    actual = discover_entries(root)
    if set(actual) != set(declared):
        missing = sorted(set(declared) - set(actual))
        unexpected = sorted(set(actual) - set(declared))
        details = []
        if missing:
            details.append("missing " + ", ".join(missing[:4]))
        if unexpected:
            details.append("unexpected " + ", ".join(unexpected[:4]))
        fail("system.json inventory does not match package contents (" + "; ".join(details) + ")")
    for relative, expected in declared.items():
        observed = actual[relative]
        if observed != expected:
            fail(f"system.json inventory mismatch for {relative}: expected {expected}, got {observed}")
    return actual, logical_bytes


def validate_provenance(root: Path, manifest: dict[str, Any], entries: dict[str, dict[str, Any]]) -> dict[str, Any]:
    def pointer(name: str) -> tuple[str, dict[str, Any]]:
        value = manifest.get(name)
        if not isinstance(value, dict):
            fail(f"system.json {name} must be an object")
        relative = safe_relative_path(value.get("path"), f"system.json {name}.path")
        if relative not in entries:
            fail(f"system.json {name}.path is not inventoried: {relative}")
        if entries[relative]["kind"] != "regular":
            fail(f"system.json {name}.path must be a regular file: {relative}")
        expected = required_hash(value.get("sha256"), f"system.json {name}.sha256")
        actual = sha256_file(root / relative)
        if actual != expected:
            fail(f"system.json {name}.sha256 does not match {relative}")
        return relative, load_object(root / relative, name)

    guest_path, guest = pointer("guest_source_provenance")
    host_path, host = pointer("host_source_provenance")
    if guest.get("schema") != GUEST_SCHEMA:
        fail("guest provenance schema is unsupported")
    if host.get("schema") != HOST_SCHEMA:
        fail("host provenance schema is unsupported")
    for value, label in ((guest, "guest provenance"), (host, "host provenance")):
        if value.get("product") != PRODUCT:
            fail(f"{label} product must be {PRODUCT}")
    if guest.get("distribution_mode") != AOSP_MODE:
        fail("guest provenance distribution_mode must be AOSP_ONLY")
    if guest.get("google_bundle_status") != AOSP_GOOGLE_STATUS:
        fail("guest provenance google_bundle_status must be EXCLUDED_FROM_BUILD")
    if guest.get("google_bundle_sha256") is not None:
        fail("guest provenance google_bundle_sha256 must be null")
    if guest.get("development_without_google") is not False:
        fail("guest provenance development_without_google must be false")
    if guest.get("play_store") not in {False, "not included", None}:
        # AOSP-only exports have no Play Store input; an absent field is valid
        # for older exports, while a positive Google claim is never accepted.
        fail("AOSP-only guest provenance must not claim a Play Store component")
    audit_path = guest.get("distribution_audit_path")
    if not isinstance(audit_path, str):
        fail("guest provenance has no distribution_audit_path")
    audit_path = safe_relative_path(audit_path, "guest provenance distribution_audit_path")
    if audit_path not in entries or entries[audit_path]["kind"] != "regular":
        fail("guest distribution audit is not an inventoried regular file")
    audit = load_object(root / audit_path, "AOSP-only distribution audit")
    if audit.get("schema") != AOSP_AUDIT_SCHEMA:
        fail("AOSP-only distribution audit schema is unsupported")
    if audit.get("status") != "PASSED" or audit.get("distribution_mode") != AOSP_MODE:
        fail("AOSP-only distribution audit does not report PASSED AOSP_ONLY")
    if audit.get("google_bundle_status") != AOSP_GOOGLE_STATUS or audit.get("google_bundle_sha256") is not None:
        fail("AOSP-only distribution audit has a Google input")
    for field in ("clean_source_checkout", "no_google_apks", "no_google_userdata", "no_userdata_accounts"):
        if audit.get(field) is not True:
            fail(f"AOSP-only distribution audit {field} must be true")
    for field in ("google_apk_count", "userdata_account_count"):
        if audit.get(field) != 0 or isinstance(audit.get(field), bool):
            fail(f"AOSP-only distribution audit {field} must be zero")
    google_names = audit.get("google_package_names")
    if not isinstance(google_names, list) or google_names:
        fail("AOSP-only distribution audit google_package_names must be an empty list")
    image_records = audit.get("guest_image_files")
    if not isinstance(image_records, list) or not image_records:
        fail("AOSP-only distribution audit guest_image_files must be non-empty")
    audited_paths: set[str] = set()
    for item in image_records:
        if not isinstance(item, dict):
            fail("AOSP-only distribution audit guest_image_files contains an invalid record")
        relative = safe_relative_path(item.get("path"), "AOSP-only distribution audit guest_image_files.path")
        if not relative.startswith(IMAGE_ROOT) or relative in audited_paths:
            fail(f"AOSP-only distribution audit guest_image_files path is invalid: {relative}")
        if relative not in entries:
            fail(f"AOSP-only distribution audit image is not in system.json: {relative}")
        if required_hash(item.get("sha256"), f"AOSP-only distribution audit {relative}.sha256") != entries[relative]["sha256"]:
            fail(f"AOSP-only distribution audit image hash does not match inventory: {relative}")
        audited_paths.add(relative)
    missing = sorted(IMAGE_ROOT + name for name in REQUIRED_IMAGE_BASENAMES if IMAGE_ROOT + name not in audited_paths)
    if missing:
        fail("AOSP-only distribution audit is missing required image files: " + ", ".join(missing))
    # The image tree is the distributable guest payload.  Reject names that
    # indicate Google APKs or userdata even if an audit was forged around them.
    forbidden_tokens = ("google", "gms", "gservices", "vending", "playstore", "gsf")
    for relative in entries:
        if relative.startswith(IMAGE_ROOT):
            lowered = relative.lower()
            if any(token in lowered for token in forbidden_tokens):
                fail(f"AOSP-only image path contains a forbidden Google marker: {relative}")
    return {"guest_path": guest_path, "host_path": host_path, "guest": guest, "host": host, "audit_path": audit_path, "audit": audit}


def validate_package(path_value: str | os.PathLike[str]) -> dict[str, Any]:
    root = package_directory(path_value)
    manifest_path = root / "system.json"
    regular_file(manifest_path, "system.json")
    if manifest_path.stat().st_size > MAX_MANIFEST_BYTES:
        fail("system.json is too large")
    manifest = load_object(manifest_path, "system.json", MAX_MANIFEST_BYTES)
    if manifest.get("schema") != SYSTEM_SCHEMA:
        fail("system.json schema is unsupported")
    release_id = required_string(manifest.get("release_id"), "system.json release_id")
    if not RELEASE_RE.fullmatch(release_id):
        fail("system.json release_id contains unsafe characters")
    expected = {
        "display_name": "MeoMeo Android",
        "package_id": PACKAGE_ID,
        "product": PRODUCT,
        "product_id": PRODUCT_ID,
        "variant": "userdebug",
        "abi": ABI,
        "api_level": API_LEVEL,
    }
    for key, value in expected.items():
        if manifest.get(key) != value:
            fail(f"system.json {key} must be {value!r}")
    entries, logical_bytes = validate_inventory(root, manifest)
    provenance = validate_provenance(root, manifest, entries)
    manifest_sha256 = sha256_file(manifest_path)
    return {
        "status": "validated",
        "package": str(root),
        "release_id": release_id,
        "manifest_sha256": manifest_sha256,
        "logical_bytes": logical_bytes,
        "file_count": len(entries),
        "guest_source_provenance": provenance["guest_path"],
        "host_source_provenance": provenance["host_path"],
        "distribution_audit": provenance["audit_path"],
        "entries": entries,
    }


def compare_packages(left_value: str, right_value: str) -> dict[str, Any]:
    left = validate_package(left_value)
    right = validate_package(right_value)
    left_entries = left.pop("entries")
    right_entries = right.pop("entries")
    if left_entries != right_entries:
        differing = sorted(set(left_entries) | set(right_entries))
        for relative in differing:
            if left_entries.get(relative) != right_entries.get(relative):
                fail(f"embedded package byte inventory differs at {relative}")
        fail("embedded package byte inventory differs")
    if left["manifest_sha256"] != right["manifest_sha256"]:
        fail("embedded package system.json digest differs")
    return {
        "status": "byte-identical",
        "left": left,
        "right": right,
        "file_count": left["file_count"],
        "logical_bytes": left["logical_bytes"],
        "manifest_sha256": left["manifest_sha256"],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--package", type=Path, help="absolute .meomeosystem package directory")
    group.add_argument("--compare", nargs=2, metavar=("SOURCE", "COPY"), help="validate and compare two package directories")
    parser.add_argument("--json-out", type=Path, help="write the result JSON to this path")
    args = parser.parse_args(argv)
    try:
        result = validate_package(args.package) if args.package is not None else compare_packages(*args.compare)
    except (ValidationError, OSError, UnicodeError, ValueError) as exc:
        print(f"validate-managed-system-package: {exc}", file=sys.stderr)
        return 2
    rendered = json.dumps(result, indent=2, sort_keys=True) + "\n"
    if args.json_out:
        output = args.json_out.expanduser()
        if not output.is_absolute():
            print("validate-managed-system-package: --json-out must be absolute", file=sys.stderr)
            return 2
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(rendered, encoding="utf-8")
    print(rendered, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
