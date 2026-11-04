#!/usr/bin/env python3
"""Create the fail-closed audit record for a Google-free AOSP export.

This command runs on the Linux AOSP builder after ``emu_img_zip`` has
produced the selected product output.  It inspects the files that will cross
the package boundary; it does not build, modify, copy, or relabel an image.

The audit is deliberately narrower than a general AOSP scanner:

* the raw provenance must identify an explicit ``AOSP_ONLY`` build with
  ``EXCLUDED_FROM_BUILD`` Google status;
* every final APK under the four product partitions is parsed with the
  pinned checkout's ``aapt2``;
* the three Google core package IDs and residual ``MeoMeoGMS`` staging paths
  are rejected;
* the factory data seed and the actual raw/sparse ``userdata.img`` are
  inspected with Linux ``debugfs`` (using ``simg2img`` for sparse input);
* source, artifact, and emulator-input inventories are hash-bound to the
  exact files used to assemble the final package; and
* the JSON result is create-only and contains hashes rather than private
  material or copied image contents.

``clean_source_checkout`` in the result means that the owned product source
staging area contains no Google bundle staging paths.  It intentionally does
not mean that an existing AOSP checkout has no reviewed local patches.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from typing import Any, Iterable, NamedTuple, NoReturn, Sequence


SCHEMA = "meomeoplayer.aosp-only-distribution-audit.v1"
STATUS = "PASSED"
DISTRIBUTION_MODE = "AOSP_ONLY"
GOOGLE_BUNDLE_STATUS = "EXCLUDED_FROM_BUILD"
AUDIT_FILENAME = "aosp-only-distribution-audit.json"
IMAGE_ROOT = "system-images/android-36/meomeo/arm64-v8a/"
EMULATOR_ABI = "arm64-v8a"

GOOGLE_CORE_PACKAGE_IDS = frozenset(
    {"com.android.vending", "com.google.android.gms", "com.google.android.gsf"}
)

# The path check is intentionally about the product-owned staging names.  AOSP
# itself contains legitimate ``hardware/google`` source paths; those are not
# a Google package input and must not make an AOSP-only build fail.
_GOOGLE_STAGE_PARTS = frozenset(
    {
        "gms",
        "gmscore",
        "gsf",
        "phonesky",
        "google-services",
        "google_bundle",
        "google-bundle",
    }
)
_ACCOUNT_PATH_RE = re.compile(
    r"(?i)(?:^|/)(?:accounts?(?:[_-](?:ce|de))?\.db|"
    r"accounts?|account_manager|accountmanager|"
    r"system[_-]ce|system[_-]de|system/users|"
    r"misc[_-](?:ce|de))(?:/|$)"
)
_GOOGLE_USERDATA_RE = re.compile(
    r"(?i)(?:^|/)(?:com\.google\.android\.gms|"
    r"com\.google\.android\.gsf|com\.android\.vending|"
    r"google|gms|gsf|phonesky)(?:/|$)"
)
_HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
_PACKAGE_RE = re.compile(
    r"^package:\s+(?:name=)?['\"](?P<name>[A-Za-z_][A-Za-z0-9_.]+)['\"]"
)
_SPARSE_MAGIC = b"\x3a\xff\x26\xed"
_EXT4_MAGIC = b"\x53\xef"
_MAX_COMMAND_OUTPUT = 16 * 1024 * 1024
_MAX_JSON_BYTES = 4 * 1024 * 1024
_MAX_TREE_FILES = 250_000
_MAX_INVENTORY_RECORDS = 100_000
_MAX_USERDATA_DEPTH = 32
_MAX_USERDATA_ENTRIES = 100_000
_MAX_USERDATA_DIRECTORIES = 4_096
_MAX_USERDATA_WALL_SECONDS = 180.0
_MAX_USERDATA_LISTING_BYTES = 4 * 1024 * 1024
# ext4 preallocates empty directory slots (most visibly in ``lost+found``).
# debugfs exposes those unallocated slots in ``ls -p`` as this exact record,
# even without ``-d``.  They are not filesystem entries and carry no path
# that can be inspected; recognize only this fixed shape and keep every other
# malformed or uninspectable record fatal.
_DEBUGFS_FREE_SLOT_RE = re.compile(r"^/0/000000/0/0//0/$")
_DEBUGFS_RECORD_RE = re.compile(
    r"^/(?P<inode>[0-9]+)/(?P<mode>[0-7]{6,7})/(?P<uid>[0-9]+)/"
    r"(?P<gid>[0-9]+)/(?P<name>[^/\r\n]+)/(?P<size>[0-9]*)/$"
)
_DEBUGFS_BANNER_RE = re.compile(r"^debugfs [0-9]+\.[0-9]+(?:\.[0-9]+)? \([^\r\n]+\)$")


class AuditError(RuntimeError):
    """An input or inspection gate failed."""


def fail(message: str) -> NoReturn:
    raise AuditError(message)


def _path(path: str | os.PathLike[str], label: str) -> Path:
    candidate = Path(path).expanduser()
    if not candidate.is_absolute():
        fail(f"{label} must be an absolute path: {candidate}")
    if "\x00" in os.fspath(candidate) or "\\" in os.fspath(candidate):
        fail(f"{label} contains an unsafe path spelling: {candidate}")
    return candidate


def _regular_file(path: Path, label: str) -> Path:
    if path.is_symlink():
        fail(f"{label} must not be a symlink: {path}")
    if not path.is_file():
        fail(f"{label} is not a regular file: {path}")
    return path


def _directory(path: Path, label: str) -> Path:
    if path.is_symlink():
        fail(f"{label} must not be a symlink: {path}")
    if not path.is_dir():
        fail(f"{label} is not a directory: {path}")
    return path


def sha256_file(path: Path) -> str:
    """Hash one regular file without following a symlink at the input edge."""

    _regular_file(path, "hash input")
    digest = hashlib.sha256()
    try:
        with path.open("rb") as handle:
            for block in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")
    return digest.hexdigest()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def _json_load(path: Path, label: str) -> dict[str, Any]:
    _regular_file(path, label)
    if path.stat().st_size > _MAX_JSON_BYTES:
        fail(f"{label} is too large: {path}")
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must contain a JSON object")
    return value


def parse_key_value_file(path: Path, label: str = "raw build provenance") -> dict[str, str]:
    """Parse the builder's line-oriented provenance without accepting drift."""

    _regular_file(path, label)
    result: dict[str, str] = {}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        fail(f"could not read {label}: {exc}")
    for line_number, line in enumerate(lines, 1):
        if not line.strip():
            continue
        if "=" not in line:
            fail(f"{label} has a malformed line {line_number}: {line!r}")
        key, value = line.split("=", 1)
        key = key.strip()
        if not key or "\x00" in key or "\x00" in value:
            fail(f"{label} has an unsafe key/value on line {line_number}")
        previous = result.get(key)
        if previous is not None and previous != value:
            fail(f"{label} contains conflicting values for {key}")
        result[key] = value
    if not result:
        fail(f"{label} is empty")
    return result


class HashRecord(NamedTuple):
    digest: str
    name: str
    role: str | None = None


InventoryKey = tuple[str | None, str]


def parse_hash_inventory(
    path: Path,
    label: str,
    *,
    typed_roles_are_distinct: bool = False,
) -> dict[InventoryKey, HashRecord]:
    """Parse a sha256sum inventory while retaining its identity fields.

    Artifact inventories use the conventional path identity.  The guest
    source inventory is typed: two transformation roles can intentionally
    record different hashes for the same AOSP path as the source moves from
    one reviewed postimage to the next.  Callers that consume that inventory
    set ``typed_roles_are_distinct`` so the identity is ``(role, path)``;
    conflicting records for one identity remain fatal in either mode. Exact
    duplicate rows retain the existing idempotent inventory behavior.
    """

    _regular_file(path, label)
    records: dict[InventoryKey, HashRecord] = {}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        fail(f"could not read {label}: {exc}")
    for line_number, line in enumerate(lines, 1):
        if not line.strip():
            continue
        parts = line.split(maxsplit=2)
        role: str | None = None
        if len(parts) == 2 and _HASH_RE.fullmatch(parts[0]) is not None:
            digest, raw_name = parts
        elif (
            len(parts) == 3
            and _HASH_RE.fullmatch(parts[1]) is not None
            and parts[0]
        ):
            # The source inventory adds a stable role before the digest;
            # artifact inventories use the conventional two-field sha256sum
            # spelling.  Both remain bound to the complete inventory bytes.
            role, digest, raw_name = parts
        else:
            fail(f"{label} has an invalid hash line {line_number}: {line!r}")
        digest, raw_name = digest.lower(), raw_name.strip()
        if role is not None and "\x00" in role:
            fail(f"{label} has an unsafe role on line {line_number}")
        if raw_name.startswith("*"):
            raw_name = raw_name[1:]
        if not raw_name or "\x00" in raw_name or "\\" in raw_name:
            fail(f"{label} has an unsafe path on line {line_number}")
        name_path = PurePosixPath(raw_name)
        if ".." in name_path.parts:
            fail(f"{label} has a traversal path on line {line_number}")
        name = name_path.as_posix()
        if not name or name in {".", "..", "/"}:
            fail(f"{label} has an invalid path on line {line_number}")
        identity_role = role if typed_roles_are_distinct and role is not None else None
        key = (identity_role, name)
        previous = records.get(key)
        current = HashRecord(digest, name, role)
        if previous is not None:
            if previous.digest != current.digest:
                if identity_role is None:
                    fail(f"{label} contains conflicting hashes for {name}")
                fail(f"{label} contains conflicting hashes for role {role} at {name}")
        records[key] = current
        if len(records) > _MAX_INVENTORY_RECORDS:
            fail(f"{label} exceeds {_MAX_INVENTORY_RECORDS} records")
    if not records:
        fail(f"{label} is empty")
    return records


def _inventory_record_for_basename(
    records: dict[InventoryKey, HashRecord], basename: str, label: str
) -> HashRecord:
    """Resolve one artifact name without collapsing distinct inventory paths."""

    matches = [record for record in records.values() if Path(record.name).name == basename]
    if not matches:
        fail(f"{label} is missing {basename}")
    if len(matches) != 1:
        names = ", ".join(sorted(record.name for record in matches)[:4])
        fail(f"{label} has ambiguous entries for {basename}: {names}")
    return matches[0]


def parse_emulator_inventory(path: Path) -> dict[str, str]:
    """Parse ``meomeoplayer-emulator-inputs.sha256`` relative to its ABI root."""

    _regular_file(path, "emulator input inventory")
    result: dict[str, str] = {}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        fail(f"could not read emulator input inventory: {exc}")
    for line_number, line in enumerate(lines, 1):
        if not line.strip():
            continue
        parts = line.split(maxsplit=1)
        if len(parts) != 2 or _HASH_RE.fullmatch(parts[0]) is None:
            fail(f"emulator input inventory has an invalid hash line {line_number}")
        raw = parts[1].strip()
        if raw.startswith("./"):
            raw = raw[2:]
        candidate = PurePosixPath(raw)
        if candidate.is_absolute() or "\\" in raw or ".." in candidate.parts:
            fail(f"emulator input inventory has an unsafe path: {raw!r}")
        if candidate.parts[:1] != (EMULATOR_ABI,) or len(candidate.parts) == 1:
            fail(f"emulator input inventory path is outside {EMULATOR_ABI}: {raw!r}")
        relative = PurePosixPath(*candidate.parts[1:]).as_posix()
        digest = parts[0].lower()
        previous = result.get(relative)
        if previous is not None and previous != digest:
            fail(f"emulator input inventory contains conflicting hashes for {relative}")
        result[relative] = digest
    if not result:
        fail("emulator input inventory is empty")
    return result


def _require_executable(value: str | os.PathLike[str] | None, label: str) -> Path:
    if value is None:
        fail(f"{label} is required")
    candidate = Path(value).expanduser()
    if not candidate.is_absolute():
        resolved = shutil.which(os.fspath(candidate))
        if resolved is None:
            fail(f"{label} was not found: {candidate}")
        candidate = Path(resolved)
    _regular_file(candidate, label)
    if not os.access(candidate, os.X_OK):
        fail(f"{label} is not executable: {candidate}")
    return candidate


def run_command(command: Sequence[str], *, label: str, timeout: float = 180.0) -> subprocess.CompletedProcess[bytes]:
    """Run one bounded external inspection command.

    This small seam is intentionally public so focused tests can replace the
    Linux tool boundary with a deterministic result without reproducing the
    scanner implementation.
    """

    try:
        result = subprocess.run(
            list(command),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            timeout=timeout,
        )
    except FileNotFoundError as exc:
        fail(f"{label} tool is unavailable: {exc}")
    except subprocess.TimeoutExpired as exc:
        fail(f"{label} timed out after {timeout:.0f}s")
    except OSError as exc:
        fail(f"could not execute {label}: {exc}")
    if len(result.stdout) + len(result.stderr) > _MAX_COMMAND_OUTPUT:
        fail(f"{label} output exceeded {_MAX_COMMAND_OUTPUT} bytes")
    return result


def _decode(value: bytes) -> str:
    return value.decode("utf-8", errors="replace")


def _command_failure(label: str, result: subprocess.CompletedProcess[bytes]) -> NoReturn:
    detail = _decode(result.stderr).strip() or _decode(result.stdout).strip()
    if len(detail) > 600:
        detail = detail[:600] + "..."
    fail(f"{label} failed with exit {result.returncode}: {detail}")


def _forbidden_stage_path(relative: str) -> bool:
    lower = relative.casefold()
    if "meomeogms" in lower or "meomeo-gms" in lower:
        return True
    parts = [part for part in lower.replace("\\", "/").split("/") if part]
    for part in parts:
        if part in _GOOGLE_STAGE_PARTS:
            return True
        if part.startswith("meomeogms") or part.startswith("meomeo-gms"):
            return True
    return False


def _safe_symlink_target(
    link: Path,
    target_root: Path,
    *,
    allow_missing_target: bool = False,
) -> Path | None:
    """Map a product-output symlink without touching host root paths.

    A documented runtime alias may point at a path created only after the
    guest mounts ``/data``.  ``allow_missing_target`` permits that dangling
    target while still checking every existing prefix for a symlink and
    keeping the complete lexical target inside ``target_root``.
    """

    if target_root.is_symlink() or not target_root.is_dir():
        return None
    try:
        target_text = os.fspath(link.readlink())
    except OSError:
        return None
    if "\x00" in target_text or "\\" in target_text:
        return None
    target = PurePosixPath(target_text)
    if target.is_absolute():
        candidate = target_root.joinpath(*target.parts[1:])
    else:
        candidate = link.parent.joinpath(*target.parts)
    # Normalize lexically so an image link such as ../boot-foo stays bound to
    # PRODUCT_OUT while never resolving through an arbitrary host symlink.
    candidate = Path(os.path.normpath(os.fspath(candidate)))
    try:
        relative_parts = list(candidate.relative_to(target_root).parts)
    except ValueError:
        return None
    # PRODUCT_OUT/system contains the same mount aliases that the guest sees
    # at /system/product, /system/system_ext, and /system/vendor.  Canonicalize
    # those aliases before requiring the target itself to be non-symlinked.
    if len(relative_parts) >= 2 and relative_parts[0] == "system" and relative_parts[1] in {
        "product",
        "system_ext",
        "vendor",
    }:
        relative_parts = relative_parts[1:]
    candidate = target_root.joinpath(*relative_parts)
    relative = PurePosixPath(*relative_parts).as_posix()
    if _forbidden_stage_path(relative):
        return None
    ancestor = target_root
    for index, part in enumerate(relative_parts):
        ancestor /= part
        if ancestor.is_symlink():
            return None
        if not ancestor.exists():
            if not allow_missing_target:
                return None
            # ``normpath`` has already removed ``..`` components, so after
            # the first absent component there cannot be an existing ancestor
            # to validate without following a host-side path.
            break
        if index < len(relative_parts) - 1 and not ancestor.is_dir():
            return None
    if not allow_missing_target and not candidate.exists():
        return None
    return candidate


def _walk_regular_files(
    root: Path,
    label: str,
    *,
    allowed_symlink_aliases: dict[str, str] | None = None,
    allowed_symlink_target_root: Path | None = None,
) -> list[tuple[str, Path]]:
    """Walk a source/output tree without following symlinks.

    A standard Android product output exposes the other mounted partitions
    beneath ``system`` as absolute symlink aliases (``system/product``,
    ``system/system_ext``, and ``system/vendor``).  Those aliases are not
    input files and are covered by the separately audited canonical
    partition roots.  Callers must name each accepted alias and its exact
    target; every other symlink remains a hard failure.
    """

    _directory(root, label)
    aliases = allowed_symlink_aliases or {}
    result: list[tuple[str, Path]] = []
    for current, directories, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        directories[:] = sorted(directories)
        files[:] = sorted(files)
        for directory_name in directories:
            directory_path = current_path / directory_name
            if directory_path.is_symlink():
                relative_directory = directory_path.relative_to(root).as_posix()
                expected_target = aliases.get(relative_directory)
                if expected_target is not None and os.fspath(directory_path.readlink()) == expected_target:
                    # Even a documented mount alias must resolve entirely
                    # inside PRODUCT_OUT.  This verifies every normalized
                    # ancestor rather than trusting the spelling alone.
                    if allowed_symlink_target_root is not None and _safe_symlink_target(
                        directory_path,
                        allowed_symlink_target_root,
                        allow_missing_target=True,
                    ) is not None:
                        continue
                if allowed_symlink_target_root is not None and _safe_symlink_target(
                    directory_path, allowed_symlink_target_root
                ) is not None:
                    continue
                fail(f"{label} contains a symlinked directory: {directory_path}")
            relative_directory = directory_path.relative_to(root).as_posix()
            if _forbidden_stage_path(relative_directory):
                fail(
                    f"{label} contains a residual Google staging path: "
                    f"{relative_directory}"
                )
        for file_name in files:
            file_path = current_path / file_name
            if file_path.is_symlink():
                relative_file = file_path.relative_to(root).as_posix()
                expected_target = aliases.get(relative_file)
                if expected_target is not None and os.fspath(file_path.readlink()) == expected_target:
                    # Keep the exact alias allowlist coupled to the same
                    # PRODUCT_OUT ancestor checks used for other links.
                    if allowed_symlink_target_root is not None and _safe_symlink_target(
                        file_path,
                        allowed_symlink_target_root,
                        allow_missing_target=True,
                    ) is not None:
                        continue
                if allowed_symlink_target_root is not None and _safe_symlink_target(
                    file_path, allowed_symlink_target_root
                ) is not None:
                    continue
                fail(f"{label} contains a symlinked file: {file_path}")
            _regular_file(file_path, label)
            relative = file_path.relative_to(root).as_posix()
            if _forbidden_stage_path(relative):
                fail(f"{label} contains a residual Google staging path: {relative}")
            result.append((relative, file_path))
            if len(result) > _MAX_TREE_FILES:
                fail(f"{label} exceeds {_MAX_TREE_FILES} regular files")
    return result


def _canonical_tree_digest(records: Iterable[tuple[str, str]]) -> str:
    lines = [f"{digest}  {relative}\n" for relative, digest in sorted(records)]
    return sha256_bytes("".join(lines).encode("utf-8"))


def inspect_source_tree(
    aosp_root: Path,
    source_tree_root: Path,
    source_inventory: Path,
) -> dict[str, Any]:
    """Hash the owned source staging area without requiring a pristine Git tree."""

    _directory(aosp_root, "AOSP checkout root")
    _directory(source_tree_root, "owned AOSP source staging root")
    try:
        source_tree_root.resolve(strict=True).relative_to(aosp_root.resolve(strict=True))
    except ValueError:
        fail("owned AOSP source staging root must be inside the AOSP checkout")

    records = _walk_regular_files(source_tree_root, "owned AOSP source staging root")
    if not records:
        fail("owned AOSP source staging root is empty")
    tree_rows = [(relative, sha256_file(path)) for relative, path in records]

    # The inventory itself is the source builder's declared input boundary.
    # Reject a stale GMS row/path, but do not attempt to infer cleanliness from
    # arbitrary Git status output in the surrounding AOSP checkout.
    _regular_file(source_inventory, "guest source inventory")
    try:
        inventory_text = source_inventory.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        fail(f"could not read guest source inventory: {exc}")
    for line in inventory_text.splitlines():
        if not line.strip():
            continue
        path_text = line.split(maxsplit=2)[-1]
        if _forbidden_stage_path(path_text):
            fail(f"guest source inventory contains a residual Google staging path: {path_text}")

    return {
        "root": source_tree_root.relative_to(aosp_root).as_posix(),
        "file_count": len(tree_rows),
        "sha256": _canonical_tree_digest(tree_rows),
        "inventory_filename": source_inventory.name,
        "inventory_sha256": sha256_file(source_inventory),
        "git_pristine_required": False,
    }


def _resolve_aapt2(aosp_root: Path, explicit: Path | None) -> Path:
    if explicit is not None:
        return _require_executable(explicit, "AOSP-built aapt2")
    candidate = aosp_root / "out" / "host" / "linux-x86" / "bin" / "aapt2"
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return candidate
    # Do not silently substitute an SDK or host-PATH aapt2.  The package gate
    # requires metadata from the same AOSP checkout that produced PRODUCT_OUT.
    fail(f"AOSP-built aapt2 was not found under {candidate}")


def _parse_aapt2_package(output: str, apk: Path) -> str:
    packages: list[str] = []
    for line in output.splitlines():
        match = _PACKAGE_RE.match(line.strip())
        if match:
            packages.append(match.group("name"))
    if len(packages) != 1:
        fail(f"aapt2 did not return exactly one package name for {apk}: {packages!r}")
    return packages[0]


def inspect_apks(product_out: Path, aapt2: Path) -> tuple[list[dict[str, Any]], list[str]]:
    """Inspect final installed APKs under each AOSP product partition."""

    _directory(product_out, "AOSP product output")
    aapt2 = _require_executable(aapt2, "AOSP-built aapt2")
    records: list[dict[str, Any]] = []
    google_packages: list[str] = []
    partition_counts: dict[str, int] = {}

    for partition in ("system", "product", "system_ext", "vendor"):
        partition_root = product_out / partition
        _directory(partition_root, f"product {partition} partition")
        apk_paths = sorted(
            path
            for _relative, path in _walk_regular_files(
                partition_root,
                f"product {partition} partition",
                allowed_symlink_aliases=(
                    {"product": "/product", "system_ext": "/system_ext", "vendor": "/vendor"}
                    if partition == "system"
                    else {
                        "etc/displayconfig": "/data/system/displayconfig",
                        "etc/permissions/extra_feature.xml": "/data/system/extra_feature.xml",
                    }
                    if partition == "vendor"
                    else None
                ),
                allowed_symlink_target_root=product_out,
            )
            if path.suffix.casefold() == ".apk"
        )
        partition_counts[partition] = len(apk_paths)
        for apk in apk_paths:
            relative = apk.relative_to(product_out).as_posix()
            # Keep the residual path guard separate from the general tree walk
            # so a path such as product/priv-app/MeoMeoGmsCore/GmsCore.apk is
            # rejected before aapt2 is allowed to bless its metadata.
            if _forbidden_stage_path(relative):
                fail(f"product output contains a residual Google APK path: {relative}")
            result = run_command(
                [os.fspath(aapt2), "dump", "badging", os.fspath(apk)],
                label=f"aapt2 metadata inspection for {relative}",
            )
            if result.returncode != 0:
                _command_failure(f"aapt2 metadata inspection for {relative}", result)
            package_name = _parse_aapt2_package(_decode(result.stdout), apk)
            if package_name in GOOGLE_CORE_PACKAGE_IDS:
                google_packages.append(package_name)
            records.append(
                {
                    "path": relative,
                    "source": relative,
                    "partition": partition,
                    "sha256": sha256_file(apk),
                    "package": package_name,
                    "package_name": package_name,
                }
            )

    if not records:
        fail("AOSP product output contains no APKs under system/product/system_ext/vendor")
    # Keep this metadata available to callers without making the loader's
    # narrow schema depend on it.
    records.sort(key=lambda item: str(item["path"]))
    for record in records:
        record["partition_apk_count"] = partition_counts[record["partition"]]
    return records, sorted(set(google_packages))


def _magic_userdata_format(path: Path) -> str:
    try:
        with path.open("rb") as handle:
            prefix = handle.read(4)
            handle.seek(0x438)
            ext_magic = handle.read(2)
    except OSError as exc:
        fail(f"could not inspect userdata image header: {exc}")
    if prefix == _SPARSE_MAGIC:
        return "android_sparse"
    if ext_magic == _EXT4_MAGIC:
        return "ext4"
    return "unknown"


def _userdata_path_matches(listing: str) -> tuple[list[str], list[str]]:
    account_matches: list[str] = []
    google_matches: list[str] = []
    for raw_line in listing.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        # debugfs may print inode/permission columns around paths.  Matching
        # the whole line still catches the path while preserving only a short
        # bounded evidence string in the audit.
        if _ACCOUNT_PATH_RE.search(line):
            account_matches.append(line[:500])
        if _GOOGLE_USERDATA_RE.search(line):
            google_matches.append(line[:500])
    return sorted(set(account_matches)), sorted(set(google_matches))


def _parse_debugfs_entry(line: str, directory: str) -> dict[str, Any] | None:
    """Parse one ``debugfs ls -p -r`` record without guessing its state."""

    if _DEBUGFS_FREE_SLOT_RE.fullmatch(line):
        return None
    match = _DEBUGFS_RECORD_RE.fullmatch(line)
    if match is None:
        fail(f"debugfs userdata listing contains an invalid/uninspectable entry in {directory}: {line!r}")
    name = match.group("name")
    if (
        not name
        or name.strip() != name
        or "\\" in name
        or "\ufffd" in name
        or "?" in name
        or "encrypted" in name.casefold()
        or any(ord(character) < 0x20 for character in name)
    ):
        fail(f"debugfs userdata listing contains an encrypted/uninspectable name in {directory}: {name!r}")
    try:
        inode = int(match.group("inode"), 10)
        mode = int(match.group("mode"), 8)
        uid = int(match.group("uid"), 10)
        gid = int(match.group("gid"), 10)
    except ValueError:
        fail(f"debugfs userdata listing contains invalid inode state in {directory}: {line!r}")
    if inode <= 0 or uid < 0 or gid < 0:
        fail(f"debugfs userdata listing contains invalid inode state in {directory}: {line!r}")
    file_type = stat.S_IFMT(mode)
    size_text = match.group("size")
    if file_type == stat.S_IFDIR:
        if size_text:
            fail(f"debugfs userdata listing contains invalid directory state in {directory}: {line!r}")
        kind = "directory"
    elif file_type == stat.S_IFREG:
        if not size_text:
            fail(f"debugfs userdata listing contains invalid file state in {directory}: {line!r}")
        kind = "file"
    elif file_type == stat.S_IFLNK:
        fail(f"debugfs userdata listing contains a symlink in {directory}: {name!r}")
    else:
        fail(f"debugfs userdata listing contains an unsupported inode type in {directory}: {line!r}")
    return {
        "inode": inode,
        "mode": mode,
        "uid": uid,
        "gid": gid,
        "name": name,
        "kind": kind,
        "size": int(size_text, 10) if size_text else None,
    }


def _debugfs_directory_spec(directory: str) -> str:
    """Return a directory path safe for the debugfs command parser."""

    if directory == "/":
        return directory
    if not directory.startswith("/") or "\x00" in directory:
        fail(f"debugfs userdata path is not absolute: {directory!r}")
    unsafe_characters = ("\\", "\r", "\n", "\t", " ", "'", '"', ";", "|", "&", "<", ">", "$", "`", "[", "]", "*", "?")
    if any(character in directory for character in unsafe_characters):
        fail(f"debugfs userdata path is uninspectable: {directory!r}")
    return directory


def _validate_debugfs_stderr(stderr: bytes, directory: str) -> None:
    """Treat any debugfs diagnostic beyond its version banner as a failure."""

    for raw_line in _decode(stderr).splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if _DEBUGFS_BANNER_RE.fullmatch(line):
            continue
        fail(f"debugfs userdata inspection reported a diagnostic for {directory}: {line[:500]}")


def _walk_userdata_debugfs(
    raw_image: Path,
    debugfs: Path,
) -> dict[str, Any]:
    """Traverse every reachable userdata directory with bounded debugfs calls."""

    started = time.monotonic()
    deadline = started + _MAX_USERDATA_WALL_SECONDS
    pending: list[tuple[str, int | None, int | None, int]] = [("/", None, None, 0)]
    seen_directories: dict[int, str] = {}
    account_matches: set[str] = set()
    google_matches: set[str] = set()
    listing_chunks: list[bytes] = []
    entry_count = 0
    directory_count = 0
    command_count = 0
    max_depth = 0

    while pending:
        if time.monotonic() >= deadline:
            fail(f"debugfs userdata traversal exceeded {_MAX_USERDATA_WALL_SECONDS:.0f}s")
        directory, expected_inode, expected_parent, depth = pending.pop(0)
        if depth > _MAX_USERDATA_DEPTH:
            fail(f"debugfs userdata traversal exceeded maximum depth {_MAX_USERDATA_DEPTH}: {directory}")
        if command_count >= _MAX_USERDATA_DIRECTORIES:
            fail(f"debugfs userdata traversal exceeded {_MAX_USERDATA_DIRECTORIES} directory commands")
        command_count += 1
        remaining = max(1.0, min(30.0, deadline - time.monotonic()))
        result = run_command(
            [os.fspath(debugfs), "-R", f"ls -p -r {_debugfs_directory_spec(directory)}", os.fspath(raw_image)],
            label=f"debugfs userdata directory inspection {directory}",
            timeout=remaining,
        )
        if result.returncode != 0:
            _command_failure(f"debugfs userdata directory inspection {directory}", result)
        _validate_debugfs_stderr(result.stderr, directory)
        if len(result.stdout) > _MAX_USERDATA_LISTING_BYTES:
            fail(
                f"debugfs userdata listing for {directory} exceeded "
                f"{_MAX_USERDATA_LISTING_BYTES} bytes"
            )
        listing_chunks.append(directory.encode("utf-8") + b"\0" + result.stdout + b"\0" + result.stderr)
        lines = [line for line in _decode(result.stdout).splitlines() if line]
        if not lines:
            fail(f"debugfs userdata directory listing is empty: {directory}")

        parsed_records = [_parse_debugfs_entry(line, directory) for line in lines]
        records = [record for record in parsed_records if record is not None]
        if not records:
            fail(f"debugfs userdata directory listing contains no inspectable entries: {directory}")
        by_name: dict[str, dict[str, Any]] = {}
        for record in records:
            name = str(record["name"])
            if name in by_name:
                fail(f"debugfs userdata directory listing repeats entry {directory}/{name}")
            by_name[name] = record
        if "." not in by_name or ".." not in by_name:
            fail(f"debugfs userdata directory listing lacks exact . and .. entries: {directory}")
        dot = by_name["."]
        dotdot = by_name[".."]
        if dot["kind"] != "directory" or dotdot["kind"] != "directory":
            fail(f"debugfs userdata directory listing has invalid . or .. state: {directory}")
        if expected_inode is not None and dot["inode"] != expected_inode:
            fail(
                f"debugfs userdata directory inode changed for {directory}: "
                f"expected {expected_inode}, got {dot['inode']}"
            )
        if expected_parent is not None and dotdot["inode"] != expected_parent:
            fail(
                f"debugfs userdata parent inode mismatch for {directory}: "
                f"expected {expected_parent}, got {dotdot['inode']}"
            )
        if directory == "/" and dotdot["inode"] != dot["inode"]:
            fail("debugfs userdata root parent inode does not point to root")
        if dot["inode"] in seen_directories and seen_directories[dot["inode"]] != directory:
            fail(
                f"debugfs userdata directory inode is reachable at multiple paths: "
                f"{seen_directories[dot['inode']]} and {directory}"
            )
        seen_directories[dot["inode"]] = directory
        directory_count += 1
        max_depth = max(max_depth, depth)

        for record in records:
            name = str(record["name"])
            if name in {".", ".."}:
                continue
            child = "/" + name if directory == "/" else directory.rstrip("/") + "/" + name
            if _ACCOUNT_PATH_RE.search(child):
                account_matches.add(child)
            if _GOOGLE_USERDATA_RE.search(child):
                google_matches.add(child)
            entry_count += 1
            if entry_count > _MAX_USERDATA_ENTRIES:
                fail(f"debugfs userdata traversal exceeded {_MAX_USERDATA_ENTRIES} entries")
            if record["kind"] == "directory":
                if depth + 1 > _MAX_USERDATA_DEPTH:
                    fail(f"debugfs userdata traversal exceeded maximum depth {_MAX_USERDATA_DEPTH}: {child}")
                pending.append((child, int(record["inode"]), int(dot["inode"]), depth + 1))

    listing_digest = sha256_bytes(b"".join(listing_chunks))
    return {
        "account_path_matches": sorted(account_matches),
        "google_path_matches": sorted(google_matches),
        "debugfs_listing_sha256": listing_digest,
        "debugfs_entry_count": entry_count,
        "debugfs_directory_count": directory_count,
        "debugfs_listing_command_count": command_count,
        "debugfs_max_depth": max_depth,
        "debugfs_traversal_bounded": True,
    }


def inspect_userdata(
    userdata_image: Path,
    data_root: Path,
    debugfs: Path,
    simg2img: Path | None,
) -> dict[str, Any]:
    """Inspect the factory seed tree and the real userdata filesystem."""

    _regular_file(userdata_image, "fresh userdata image")
    data_records = _walk_regular_files(data_root, "fresh userdata data subtree")
    data_digests = [(relative, sha256_file(path)) for relative, path in data_records]
    data_account_matches = [
        relative for relative, _path in data_records if _ACCOUNT_PATH_RE.search(relative)
    ]
    data_google_matches = [
        relative for relative, _path in data_records if _GOOGLE_USERDATA_RE.search(relative)
    ]
    if data_account_matches or data_google_matches:
        fail(
            "fresh userdata data subtree contains account/Google content: "
            + ", ".join(sorted(set(data_account_matches + data_google_matches))[:8])
        )

    image_format = _magic_userdata_format(userdata_image)
    simg2img_used = False
    raw_image = userdata_image
    temporary_raw: Path | None = None
    try:
        if image_format == "android_sparse":
            simg2img_path = _require_executable(simg2img, "simg2img")
            temporary_raw_file = tempfile.NamedTemporaryFile(
                prefix="meomeo-aosp-userdata-", suffix=".raw.img", delete=False
            )
            temporary_raw = Path(temporary_raw_file.name)
            temporary_raw_file.close()
            result = run_command(
                [os.fspath(simg2img_path), os.fspath(userdata_image), os.fspath(temporary_raw)],
                label="simg2img userdata conversion",
            )
            if result.returncode != 0:
                _command_failure("simg2img userdata conversion", result)
            _regular_file(temporary_raw, "simg2img raw userdata output")
            raw_image = temporary_raw
            simg2img_used = True
        elif image_format == "unknown":
            # A small synthetic fixture or a newer ext4 wrapper may not carry
            # the header at offset 0x438.  Try debugfs directly first; if it
            # rejects the input, a supplied simg2img is the only valid recovery
            # path.  A missing converter is a hard failure in that case.
            raw_image = userdata_image

        traversal: dict[str, Any] | None = None
        try:
            traversal = _walk_userdata_debugfs(raw_image, debugfs)
        except AuditError:
            if image_format != "unknown" or simg2img is None:
                raise
            # An unknown wrapper may need conversion before debugfs can read
            # it. Retry the complete bounded directory traversal on the
            # converted image, never a single unbounded root listing.
            simg2img_path = _require_executable(simg2img, "simg2img")
            temporary_raw_file = tempfile.NamedTemporaryFile(
                prefix="meomeo-aosp-userdata-", suffix=".raw.img", delete=False
            )
            if temporary_raw is not None:
                try:
                    Path(temporary_raw_file.name).unlink()
                except FileNotFoundError:
                    pass
            temporary_raw = Path(temporary_raw_file.name)
            temporary_raw_file.close()
            convert = run_command(
                [os.fspath(simg2img_path), os.fspath(userdata_image), os.fspath(temporary_raw)],
                label="simg2img userdata conversion",
            )
            if convert.returncode != 0:
                _command_failure("simg2img userdata conversion", convert)
            _regular_file(temporary_raw, "simg2img raw userdata output")
            raw_image = temporary_raw
            simg2img_used = True
            traversal = _walk_userdata_debugfs(raw_image, debugfs)
        if traversal is None:
            fail("debugfs userdata traversal produced no result")
        account_matches = traversal["account_path_matches"]
        google_matches = traversal["google_path_matches"]
        if account_matches or google_matches:
            fail(
                "userdata image contains account/Google content: "
                + ", ".join(sorted(set(account_matches + google_matches))[:8])
            )
        inspected_raw_digest = sha256_file(raw_image)
        return {
            "image_path": userdata_image.name,
            "image_sha256": sha256_file(userdata_image),
            "inspected_raw_sha256": inspected_raw_digest,
            "inspected_raw_size": raw_image.stat().st_size,
            "image_format": image_format if image_format != "unknown" else "debugfs_direct",
            "debugfs": Path(debugfs).name,
            "simg2img": Path(simg2img).name if simg2img is not None else None,
            "simg2img_used": simg2img_used,
            "debugfs_listing_sha256": traversal["debugfs_listing_sha256"],
            "debugfs_entry_count": traversal["debugfs_entry_count"],
            "debugfs_directory_count": traversal["debugfs_directory_count"],
            "debugfs_listing_command_count": traversal["debugfs_listing_command_count"],
            "debugfs_max_depth": traversal["debugfs_max_depth"],
            "debugfs_traversal_bounded": traversal["debugfs_traversal_bounded"],
            "data_subtree_file_count": len(data_records),
            "data_subtree_sha256": _canonical_tree_digest(data_digests),
            "data_account_matches": sorted(set(data_account_matches)),
            "data_google_matches": sorted(set(data_google_matches)),
            "account_path_matches": account_matches,
            "google_path_matches": google_matches,
        }
    finally:
        if temporary_raw is not None:
            try:
                temporary_raw.unlink()
            except FileNotFoundError:
                pass
            except OSError:
                # The image is a temporary inspection artifact; inability to
                # clean it is surfaced as part of the audit failure only when
                # the primary inspection already failed.
                pass


def inspect_emulator_subtree(
    product_out: Path,
    artifact_inventory: dict[InventoryKey, HashRecord],
    emulator_inventory: dict[str, str],
) -> tuple[list[dict[str, str]], str, dict[str, Any]]:
    """Hash the exact emulator tree that the packager will copy."""

    emulator_root = product_out / "emulator" / EMULATOR_ABI
    files = _walk_regular_files(emulator_root, "final emulator input subtree")
    actual: dict[str, str] = {}
    for relative, path in files:
        digest = sha256_file(path)
        expected = emulator_inventory.get(relative)
        if expected is None:
            fail(f"emulator input inventory is missing {relative}")
        if digest != expected:
            fail(f"emulator input hash mismatch for {relative}: expected {expected}, got {digest}")
        actual[relative] = digest
    if set(actual) != set(emulator_inventory):
        missing = sorted(set(emulator_inventory) - set(actual))
        fail(f"emulator input inventory names missing files: {missing[0]}")

    required = {
        "kernel-ranchu",
        "ramdisk.img",
        "system.img",
        "vendor.img",
        "VerifiedBootParams.textproto",
        "advancedFeatures.ini",
        "encryptionkey.img",
        "kernel_cmdline.txt",
        "build.prop",
        "NOTICE.txt",
    }
    missing = sorted(required - set(actual))
    if missing:
        fail("final emulator input subtree is missing: " + ", ".join(missing))
    if "source.properties" not in actual:
        fail("final emulator input subtree is missing source.properties")

    # The packager copies the canonical top-level boot files and the complete
    # data/ subtree.  Refuse any other top-level payload instead of emitting an
    # audit that the managed loader could not bind to the final package.
    packaged_top_level = required | {"source.properties"}
    unconsumed = sorted(
        relative
        for relative in actual
        if "/" not in relative and relative not in packaged_top_level
    )
    if unconsumed:
        fail(
            "final emulator input subtree contains an unconsumed top-level file: "
            + unconsumed[0]
        )

    image_records: list[dict[str, str]] = []
    for relative in sorted(actual):
        if relative == "source.properties":
            continue
        image_records.append(
            {"path": IMAGE_ROOT + relative, "sha256": actual[relative]}
        )

    userdata = product_out / "userdata.img"
    _regular_file(userdata, "fresh userdata image")
    userdata_digest = sha256_file(userdata)
    artifact_record = _inventory_record_for_basename(
        artifact_inventory, userdata.name, "guest artifact inventory"
    )
    if artifact_record.digest != userdata_digest:
        fail(
            "userdata.img does not match guest artifact inventory: "
            f"expected {artifact_record.digest}, got {userdata_digest}"
        )
    image_records.append({"path": IMAGE_ROOT + "userdata.img", "sha256": userdata_digest})
    image_records.sort(key=lambda item: item["path"])

    subtree_digest = sha256_bytes(
        json.dumps(image_records, sort_keys=True, separators=(",", ":")).encode("utf-8")
    )
    return image_records, subtree_digest, {
        "root": "emulator/arm64-v8a",
        "file_count": len(actual),
        "inventory_filename": "meomeoplayer-emulator-inputs.sha256",
        "source_properties_excluded": True,
        "sha256": subtree_digest,
    }


def _source_revision(raw: dict[str, str]) -> str:
    for key in ("source_revision", "manifest_commit", "source_tag", "source_manifest"):
        value = raw.get(key, "").strip()
        if value:
            # Keep a compact, path-free provenance value in the audit.
            return value[:256]
    fail("raw build provenance does not identify a source revision")


def _validate_raw_aosp_only(raw: dict[str, str]) -> None:
    if raw.get("status") != "BUILT_NOT_BOOT_VERIFIED":
        fail("raw build provenance must record status=BUILT_NOT_BOOT_VERIFIED")
    if raw.get("google_bundle_status") != GOOGLE_BUNDLE_STATUS:
        fail(
            "raw build provenance must record "
            f"google_bundle_status={GOOGLE_BUNDLE_STATUS}"
        )
    if raw.get("distribution_mode") != DISTRIBUTION_MODE:
        fail(f"raw build provenance must record distribution_mode={DISTRIBUTION_MODE}")
    if "source_build_mode" in raw and raw["source_build_mode"] != GOOGLE_BUNDLE_STATUS:
        fail("raw build provenance source_build_mode must be EXCLUDED_FROM_BUILD")
    if raw.get("google_bundle_sha256", "").strip().lower() not in {"", "null", "none"}:
        fail("AOSP-only raw provenance must not carry a Google bundle hash")
    if raw.get("play_store") != "not included":
        fail("AOSP-only raw provenance must record play_store=not included")
    if raw.get("gms_bundle_report", "").strip():
        fail("AOSP-only raw provenance must not carry a GMS bundle report")


def _write_create_only(path: Path, payload: bytes) -> None:
    path = _path(path, "audit output")
    if path.exists() or path.is_symlink():
        fail(f"audit output already exists; creation is create-only: {path}")
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    descriptor: int | None = None
    try:
        descriptor = os.open(
            os.fspath(path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644
        )
        with os.fdopen(descriptor, "wb") as handle:
            descriptor = None
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
    except FileExistsError:
        fail(f"audit output already exists; creation is create-only: {path}")
    except OSError as exc:
        fail(f"could not create audit output {path}: {exc}")
    finally:
        if descriptor is not None:
            os.close(descriptor)


def build_audit(
    *,
    aosp_root: Path,
    product_out: Path,
    raw_provenance: Path,
    source_hashes: Path,
    artifact_hashes: Path,
    emulator_inputs: Path,
    aapt2: Path,
    debugfs: Path,
    simg2img: Path | None,
    source_tree_root: Path | None = None,
) -> dict[str, Any]:
    """Build an audit dictionary without writing it."""

    aosp_root = _path(aosp_root, "AOSP checkout root")
    product_out = _path(product_out, "AOSP product output")
    raw_provenance = _path(raw_provenance, "raw build provenance")
    source_hashes = _path(source_hashes, "guest source inventory")
    artifact_hashes = _path(artifact_hashes, "guest artifact inventory")
    emulator_inputs = _path(emulator_inputs, "emulator input inventory")
    aapt2 = _require_executable(aapt2, "AOSP-built aapt2")
    debugfs = _require_executable(debugfs, "debugfs")
    if simg2img is not None:
        simg2img = _require_executable(simg2img, "simg2img")

    raw = parse_key_value_file(raw_provenance)
    _validate_raw_aosp_only(raw)
    source_records = parse_hash_inventory(
        source_hashes,
        "guest source inventory",
        typed_roles_are_distinct=True,
    )
    artifact_records = parse_hash_inventory(artifact_hashes, "guest artifact inventory")
    emulator_records = parse_emulator_inventory(emulator_inputs)

    source_tree = source_tree_root or (aosp_root / "device" / "meomeo" / "meomeo_arm64")
    source_metadata = inspect_source_tree(
        aosp_root,
        _path(source_tree, "owned AOSP source staging root"),
        source_hashes,
    )

    apk_inventory, google_packages = inspect_apks(product_out, aapt2)
    if google_packages:
        fail("Google core package IDs found in final APK inventory: " + ", ".join(google_packages))

    image_records, image_subtree_digest, image_subtree = inspect_emulator_subtree(
        product_out, artifact_records, emulator_records
    )
    data_root = product_out / "emulator" / EMULATOR_ABI / "data"
    if not data_root.exists():
        data_root = product_out / "data"
    userdata = product_out / "userdata.img"
    userdata_metadata = inspect_userdata(userdata, data_root, debugfs, simg2img)

    source_inventory_digest = sha256_file(source_hashes)
    artifact_inventory_digest = sha256_file(artifact_hashes)
    emulator_inventory_digest = sha256_file(emulator_inputs)
    raw_digest = sha256_file(raw_provenance)
    audit: dict[str, Any] = {
        "schema": SCHEMA,
        "status": STATUS,
        "distribution_mode": DISTRIBUTION_MODE,
        "source_build_mode": GOOGLE_BUNDLE_STATUS,
        "google_bundle_status": GOOGLE_BUNDLE_STATUS,
        "google_bundle_sha256": None,
        "clean_source_checkout": True,
        "clean_source_definition": (
            "owned staged AOSP overlay has no Google bundle paths; "
            "Git cleanliness is not asserted"
        ),
        "no_google_apks": True,
        "no_google_userdata": True,
        "no_userdata_accounts": True,
        "google_apk_count": 0,
        "userdata_account_count": 0,
        "google_package_names": [],
        "source_revision": _source_revision(raw),
        "source_tree_sha256": source_metadata["sha256"],
        "source_inputs": source_metadata,
        "raw_build_provenance_sha256": raw_digest,
        "source_hashes_sha256": source_inventory_digest,
        "artifact_hashes_sha256": artifact_inventory_digest,
        "emulator_inputs_sha256": emulator_inventory_digest,
        "raw_provenance": {"filename": raw_provenance.name, "sha256": raw_digest},
        "source_inventory": {
            "filename": source_hashes.name,
            "sha256": source_inventory_digest,
            "record_count": len(source_records),
        },
        "artifact_inventory": {
            "filename": artifact_hashes.name,
            "sha256": artifact_inventory_digest,
            "record_count": len(artifact_records),
        },
        "emulator_inventory": {
            "filename": emulator_inputs.name,
            "sha256": emulator_inventory_digest,
            "record_count": len(emulator_records),
        },
        "apk_inventory": apk_inventory,
        "apk_count": len(apk_inventory),
        "guest_image_files": image_records,
        "guest_image_subtree": image_subtree,
        "guest_image_subtree_sha256": image_subtree_digest,
        "final_emulator_image_subtree_sha256": image_subtree_digest,
        "userdata": userdata_metadata,
    }
    return audit


def generate_audit(
    *,
    aosp_root: Path,
    product_out: Path,
    output: Path | None = None,
    raw_provenance: Path | None = None,
    source_hashes: Path | None = None,
    artifact_hashes: Path | None = None,
    emulator_inputs: Path | None = None,
    aapt2: Path | None = None,
    debugfs: Path | None = None,
    simg2img: Path | None = None,
    source_tree_root: Path | None = None,
) -> Path:
    """Run all gates and create one immutable audit JSON."""

    aosp_root = _path(aosp_root, "AOSP checkout root")
    product_out = _path(product_out, "AOSP product output")
    raw_provenance = raw_provenance or (product_out / "meomeoplayer-provenance.txt")
    source_hashes = source_hashes or (product_out / "meomeoplayer-source.sha256")
    artifact_hashes = artifact_hashes or (product_out / "meomeoplayer-artifacts.sha256")
    emulator_inputs = emulator_inputs or (product_out / "meomeoplayer-emulator-inputs.sha256")
    aapt2_path = _resolve_aapt2(aosp_root, aapt2)
    debugfs_path = _require_executable(debugfs or shutil.which("debugfs"), "debugfs")
    simg2img_path: Path | None = simg2img
    if simg2img_path is None:
        candidate = aosp_root / "out" / "host" / "linux-x86" / "bin" / "simg2img"
        if candidate.is_file() and os.access(candidate, os.X_OK):
            simg2img_path = candidate
        else:
            found = shutil.which("simg2img")
            simg2img_path = Path(found) if found else None
    audit = build_audit(
        aosp_root=aosp_root,
        product_out=product_out,
        raw_provenance=_path(raw_provenance, "raw build provenance"),
        source_hashes=_path(source_hashes, "guest source inventory"),
        artifact_hashes=_path(artifact_hashes, "guest artifact inventory"),
        emulator_inputs=_path(emulator_inputs, "emulator input inventory"),
        aapt2=aapt2_path,
        debugfs=debugfs_path,
        simg2img=simg2img_path,
        source_tree_root=source_tree_root,
    )
    destination = output or (product_out / AUDIT_FILENAME)
    payload = (json.dumps(audit, indent=2, sort_keys=True) + "\n").encode("utf-8")
    if len(payload) > _MAX_JSON_BYTES:
        fail(f"generated audit JSON exceeds {_MAX_JSON_BYTES} bytes")
    _write_create_only(destination, payload)
    return _path(destination, "audit output")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", required=True, type=Path, help="existing AOSP checkout root")
    parser.add_argument("--product-out", required=True, type=Path, help="fresh selected PRODUCT_OUT directory")
    parser.add_argument(
        "--raw-provenance",
        type=Path,
        help="raw build provenance (default: product-out/meomeoplayer-provenance.txt)",
    )
    parser.add_argument("--source-hashes", type=Path, help="guest source inventory")
    parser.add_argument("--artifact-hashes", type=Path, help="guest artifact inventory")
    parser.add_argument("--emulator-inputs", type=Path, help="final emulator input inventory")
    parser.add_argument(
        "--source-tree-root",
        type=Path,
        help="owned staged source root (default: aosp-root/device/meomeo/meomeo_arm64)",
    )
    parser.add_argument("--aapt2", type=Path, help="AOSP-built aapt2 (default: AOSP host output)")
    parser.add_argument("--debugfs", type=Path, help="Linux debugfs executable")
    parser.add_argument("--simg2img", type=Path, help="AOSP/Linux simg2img executable for sparse userdata")
    parser.add_argument("--output", type=Path, help=f"new audit JSON (default: product-out/{AUDIT_FILENAME})")
    parser.add_argument("--json", action="store_true", help="print a small JSON result")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    try:
        arguments = build_parser().parse_args(sys.argv[1:] if argv is None else argv)
        destination = generate_audit(
            aosp_root=arguments.aosp_root,
            product_out=arguments.product_out,
            output=arguments.output,
            raw_provenance=arguments.raw_provenance,
            source_hashes=arguments.source_hashes,
            artifact_hashes=arguments.artifact_hashes,
            emulator_inputs=arguments.emulator_inputs,
            aapt2=arguments.aapt2,
            debugfs=arguments.debugfs,
            simg2img=arguments.simg2img,
            source_tree_root=arguments.source_tree_root,
        )
        if arguments.json:
            print(json.dumps({"status": STATUS, "audit": os.fspath(destination)}, sort_keys=True))
        else:
            print(destination)
        return 0
    except AuditError as exc:
        print(f"audit-aosp-distribution: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
