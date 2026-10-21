#!/usr/bin/env python3
"""Prepare one verified AOSP Android Emulator host-engine artifact.

The release build writes ``provenance/build-provenance.json`` with the exact
distribution ZIP and the source/pinned-manifest hashes used to produce it.
This script consumes that record, verifies every input before extraction, and
materializes the ZIP into one new private directory outside Documents.

It deliberately does not discover or copy an Android SDK emulator.  The
receipt points at the Mach-O wrapper shipped by the verified artifact itself;
the Swift smoke test may pair that wrapper with an independently discovered
official debug ARM64 system image and adb.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import shutil
import stat
import sys
import tempfile
import uuid
import zipfile
from typing import Iterable, NoReturn


BUILD_SCHEMA = "meomeoplayer.android-engine-build-provenance.v1"
SOURCE_SCHEMA = "meomeoplayer.android-engine-source-provenance.v1"
RECEIPT_SCHEMA = "meomeoplayer.android-engine-receipt.v1"

# These limits are intentionally high enough for a release host engine while
# keeping a hostile ZIP from consuming an unbounded amount of disk or memory.
MAX_ARCHIVE_ENTRIES = 100_000
MAX_ARCHIVE_NAME_BYTES = 4_096
MAX_ARCHIVE_FILE_BYTES = 2 * 1024 * 1024 * 1024
MAX_ARCHIVE_TOTAL_BYTES = 16 * 1024 * 1024 * 1024
MAX_COMPRESSION_RATIO = 1_000
COPY_CHUNK_BYTES = 1024 * 1024


class PreparationError(RuntimeError):
    """A verification, extraction, or receipt-publication failure."""


def fail(message: str) -> NoReturn:
    raise PreparationError(message)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as source:
            for block in iter(lambda: source.read(COPY_CHUNK_BYTES), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")
    return digest.hexdigest()


def regular_file(path: Path, label: str) -> Path:
    if not os.path.lexists(path):
        fail(f"{label} is missing: {path}")
    if path.is_symlink():
        fail(f"{label} must not be a symlink: {path}")
    if not path.is_file():
        fail(f"{label} is not a regular file: {path}")
    return path


def load_json(path: Path, label: str) -> dict:
    regular_file(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must contain a JSON object: {path}")
    return value


def required_string(value: object, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        fail(f"{label} must be a non-empty string")
    return value


def required_mapping(value: object, label: str) -> dict:
    if not isinstance(value, dict):
        fail(f"{label} must be an object")
    return value


def recorded_file(
    path_value: object,
    hash_value: object,
    label: str,
    base_directory: Path | None = None,
) -> tuple[Path, str]:
    path = Path(required_string(path_value, f"{label}.path")).expanduser()
    if not path.is_absolute() and base_directory is not None:
        path = base_directory / path
    if path.is_symlink():
        fail(f"{label} must not be a symlink: {path}")
    path = path.resolve(strict=False)
    regular_file(path, label)
    expected = required_string(hash_value, f"{label}.sha256").lower()
    if len(expected) != 64 or any(char not in "0123456789abcdef" for char in expected):
        fail(f"{label}.sha256 is not a lowercase SHA-256 digest")
    actual = sha256_file(path)
    if actual != expected:
        fail(f"{label} SHA-256 mismatch: expected {expected}, got {actual}")
    return path, actual


def verify_provenance(provenance_path: Path) -> tuple[dict, Path, str, Path, str, Path, str]:
    provenance = load_json(provenance_path, "build provenance")
    if provenance.get("schema") != BUILD_SCHEMA:
        fail(f"unsupported build provenance schema: {provenance.get('schema')!r}")
    if provenance.get("product") != "MeoMeoPlayer":
        fail("build provenance is not a MeoMeoPlayer record")
    if provenance.get("component") != "aosp-android-emulator-host-engine":
        fail("build provenance is not an Android host-engine record")
    if provenance.get("target") != "darwin_aarch64":
        fail(f"build provenance target is not Apple Silicon Darwin: {provenance.get('target')!r}")
    if provenance.get("configuration") != "release":
        fail(f"build provenance configuration is not release: {provenance.get('configuration')!r}")
    artifact = required_mapping(provenance.get("artifact"), "artifact")
    archive_path, archive_sha = recorded_file(
        artifact.get("path"), artifact.get("sha256"), "artifact", provenance_path.parent
    )
    recorded_bytes = artifact.get("bytes")
    if not isinstance(recorded_bytes, int) or recorded_bytes < 1:
        fail("artifact.bytes must be a positive integer")
    if recorded_bytes > MAX_ARCHIVE_TOTAL_BYTES:
        fail("artifact ZIP exceeds the compressed archive safety cap")
    if archive_path.stat().st_size != recorded_bytes:
        fail(
            f"artifact size mismatch: expected {recorded_bytes}, "
            f"got {archive_path.stat().st_size}"
        )

    source = required_mapping(provenance.get("source_provenance"), "source_provenance")
    source_path, source_sha = recorded_file(
        source.get("path"), source.get("sha256"), "source_provenance", provenance_path.parent
    )
    source_record = load_json(source_path, "source provenance")
    if source_record.get("schema") != SOURCE_SCHEMA:
        fail(f"unsupported source provenance schema: {source_record.get('schema')!r}")

    pinned = required_mapping(provenance.get("pinned_manifest"), "pinned_manifest")
    pinned_path, pinned_sha = recorded_file(
        pinned.get("path"), pinned.get("sha256"), "pinned_manifest", provenance_path.parent
    )
    if not pinned_path.read_bytes().strip():
        fail(f"pinned manifest is empty: {pinned_path}")
    source_manifest = source_record.get("manifest")
    if isinstance(source_manifest, dict):
        source_pinned_value = source_manifest.get("pinned_manifest_file")
        source_pinned_sha = source_manifest.get("pinned_manifest_sha256")
        if source_pinned_value is not None or source_pinned_sha is not None:
            source_pinned = Path(required_string(source_pinned_value, "source manifest pinned_manifest_file")).expanduser()
            if not source_pinned.is_absolute():
                source_pinned = source_path.parent / source_pinned
            if source_pinned.is_symlink() or source_pinned.resolve(strict=False) != pinned_path:
                fail("source provenance points at a different pinned manifest")
            if required_string(source_pinned_sha, "source manifest pinned_manifest_sha256").lower() != pinned_sha:
                fail("source provenance pinned-manifest SHA-256 does not match build provenance")

    return (
        provenance,
        archive_path,
        archive_sha,
        source_path,
        source_sha,
        pinned_path,
        pinned_sha,
    )


def under_documents(path: Path) -> bool:
    documents = (Path.home() / "Documents").resolve(strict=False)
    resolved = path.resolve(strict=False)
    try:
        resolved.relative_to(documents)
        return True
    except ValueError:
        return False


def new_destination(path: Path) -> Path:
    lexical = Path(os.path.abspath(os.fspath(path.expanduser())))
    if os.path.lexists(lexical):
        fail(f"extraction destination must be new and empty: {lexical}")
    destination = lexical
    if under_documents(destination):
        fail(f"extraction destination must be outside Documents: {destination}")
    try:
        destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        destination.mkdir(mode=0o700, parents=False, exist_ok=False)
        os.chmod(destination, 0o700)
    except OSError as exc:
        fail(f"could not create new extraction directory {destination}: {exc}")
    return destination


def zip_mode(info: zipfile.ZipInfo, is_directory: bool) -> int:
    raw_mode = (info.external_attr >> 16) & 0xFFFF
    mode = raw_mode & 0o777
    if mode == 0:
        mode = 0o755 if is_directory else 0o644
    return mode


def entry_kind(info: zipfile.ZipInfo) -> str:
    name = info.filename
    is_directory = info.is_dir() or name.endswith("/")
    raw_mode = (info.external_attr >> 16) & 0xFFFF
    file_type = stat.S_IFMT(raw_mode)
    if file_type == stat.S_IFLNK:
        fail(f"archive contains an unsafe symlink entry: {name!r}")
    if file_type and file_type not in (stat.S_IFREG, stat.S_IFDIR):
        fail(f"archive contains an unsupported special entry: {name!r}")
    return "directory" if is_directory else "file"


def normalized_entry_name(name: str) -> tuple[str, tuple[str, ...]]:
    if not name or len(name.encode("utf-8", "surrogateescape")) > MAX_ARCHIVE_NAME_BYTES:
        fail(f"archive entry name is empty or too long: {name!r}")
    if "\\" in name or "\x00" in name or any(ord(char) < 0x20 or ord(char) == 0x7F for char in name):
        fail(f"archive entry uses an unsafe path spelling: {name!r}")
    if name.startswith("/") or name.startswith("~"):
        fail(f"archive entry is absolute: {name!r}")
    trimmed = name[:-1] if name.endswith("/") else name
    components = tuple(trimmed.split("/"))
    if not components or any(component in ("", ".", "..") for component in components):
        fail(f"archive entry has traversal or empty components: {name!r}")
    normalized = posixpath.normpath(trimmed)
    if normalized != trimmed or normalized in ("", "."):
        fail(f"archive entry is not canonical: {name!r}")
    return normalized, components


def validate_zip_infos(archive: zipfile.ZipFile) -> list[tuple[zipfile.ZipInfo, str, tuple[str, ...]]]:
    infos = archive.infolist()
    if not infos:
        fail("artifact ZIP is empty")
    if len(infos) > MAX_ARCHIVE_ENTRIES:
        fail(f"artifact ZIP has too many entries: {len(infos)}")
    total_bytes = 0
    seen: set[str] = set()
    entries: list[tuple[zipfile.ZipInfo, str, tuple[str, ...]]] = []
    file_names: set[str] = set()
    for info in infos:
        if info.flag_bits & 0x1:
            fail(f"encrypted archive entry is not supported: {info.filename!r}")
        normalized, components = normalized_entry_name(info.filename)
        key = normalized.casefold()
        if key in seen:
            fail(f"duplicate archive entry: {info.filename!r}")
        seen.add(key)
        kind = entry_kind(info)
        if kind == "file":
            if info.file_size < 0 or info.file_size > MAX_ARCHIVE_FILE_BYTES:
                fail(f"archive entry is too large: {info.filename!r}")
            total_bytes += info.file_size
            if total_bytes > MAX_ARCHIVE_TOTAL_BYTES:
                fail("archive uncompressed size exceeds the safety cap")
            if info.compress_size and info.file_size > info.compress_size * MAX_COMPRESSION_RATIO:
                fail(f"archive compression ratio is unsafe: {info.filename!r}")
            file_names.add(key)
        entries.append((info, normalized, components))

    for _, normalized, components in entries:
        parent_parts = components[:-1]
        for index in range(1, len(parent_parts) + 1):
            parent = "/".join(parent_parts[:index]).casefold()
            if parent in file_names:
                fail(f"archive file/directory collision at {parent!r}")
    return entries


def destination_path(root: Path, normalized: str) -> Path:
    target = root.joinpath(*PurePosixPath(normalized).parts)
    resolved_parent = target.parent.resolve(strict=False)
    root_resolved = root.resolve(strict=False)
    try:
        resolved_parent.relative_to(root_resolved)
    except ValueError:
        fail(f"archive entry escapes extraction root: {normalized!r}")
    return target


def ensure_directory(path: Path, mode: int, *, set_existing_mode: bool = True) -> None:
    if os.path.lexists(path):
        if path.is_symlink() or not path.is_dir():
            fail(f"archive directory collides with a non-directory: {path}")
        if set_existing_mode:
            os.chmod(path, mode)
        return
    path.mkdir(mode=mode, parents=False, exist_ok=False)
    os.chmod(path, mode)


def extract_archive(archive_path: Path, destination: Path) -> list[tuple[str, Path]]:
    extracted: list[tuple[str, Path]] = []
    try:
        with zipfile.ZipFile(archive_path, "r") as archive:
            entries = validate_zip_infos(archive)
            # Materialize explicit directories first. Parent directories for a
            # file are created only after all archive names have been vetted.
            directories = [
                (info, normalized, components)
                for info, normalized, components in entries
                if entry_kind(info) == "directory"
            ]
            for info, normalized, components in sorted(directories, key=lambda item: len(item[2])):
                target = destination_path(destination, normalized)
                if target.parent != destination:
                    ensure_directory(target.parent, 0o755, set_existing_mode=False)
                ensure_directory(target, zip_mode(info, True))

            for info, normalized, _ in entries:
                if entry_kind(info) == "directory":
                    continue
                target = destination_path(destination, normalized)
                # Keep the extraction root private. Only nested implicit
                # parents need to be materialized here; never chmod the root
                # from the generic archive-directory path.
                if target.parent != destination:
                    ensure_directory(target.parent, 0o755, set_existing_mode=False)
                mode = zip_mode(info, False)
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
                if hasattr(os, "O_NOFOLLOW"):
                    flags |= os.O_NOFOLLOW
                try:
                    descriptor = os.open(target, flags, mode)
                except OSError as exc:
                    fail(f"could not create extracted entry {normalized!r}: {exc}")
                copied = 0
                try:
                    with archive.open(info, "r") as source, os.fdopen(descriptor, "wb") as output:
                        while True:
                            block = source.read(COPY_CHUNK_BYTES)
                            if not block:
                                break
                            copied += len(block)
                            if copied > MAX_ARCHIVE_FILE_BYTES:
                                fail(f"archive entry expanded beyond the safety cap: {normalized!r}")
                            output.write(block)
                except Exception:
                    try:
                        os.close(descriptor)
                    except OSError:
                        pass
                    try:
                        target.unlink()
                    except OSError:
                        pass
                    raise
                if copied != info.file_size:
                    fail(
                        f"archive entry size changed while extracting {normalized!r}: "
                        f"expected {info.file_size}, got {copied}"
                    )
                os.chmod(target, mode)
                extracted.append((normalized, target))
    except zipfile.BadZipFile as exc:
        fail(f"artifact is not a valid ZIP: {exc}")
    return extracted


def macho_magic(path: Path) -> bool:
    try:
        with path.open("rb") as source:
            magic = source.read(4)
    except OSError:
        return False
    return magic in {
        b"\xfe\xed\xfa\xce",  # 32-bit big endian
        b"\xce\xfa\xed\xfe",  # 32-bit little endian
        b"\xfe\xed\xfa\xcf",  # 64-bit big endian
        b"\xcf\xfa\xed\xfe",  # 64-bit little endian
        b"\xca\xfe\xba\xbe",  # universal/fat big endian
        b"\xbe\xba\xfe\xca",  # universal/fat little endian
    }


def find_engine(destination: Path, extracted: Iterable[tuple[str, Path]]) -> tuple[str, Path]:
    candidates = []
    for normalized, path in extracted:
        if not normalized.casefold().startswith("emulator/"):
            continue
        if path.name.casefold() not in {"emulator", "emulator-headless"}:
            continue
        if not path.is_file() or not os.access(path, os.X_OK) or not macho_magic(path):
            continue
        candidates.append((normalized, path))
    if not candidates:
        fail("artifact has no executable Mach-O emulator wrapper under emulator/")
    candidates.sort(key=lambda item: (item[0] != "emulator/emulator", item[0]))
    normalized, path = candidates[0]
    return normalized, path


def atomic_write_receipt(path: Path, value: dict) -> None:
    if os.path.lexists(path):
        fail(f"receipt already exists; refusing to overwrite it: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    payload = (json.dumps(value, indent=2, sort_keys=True) + "\n").encode("utf-8")
    temporary = path.parent / f".{path.name}.{uuid.uuid4().hex}.tmp"
    published = False
    try:
        descriptor = os.open(
            temporary,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL,
            0o600,
        )
        with os.fdopen(descriptor, "wb") as output:
            output.write(payload)
            output.flush()
            os.fsync(output.fileno())
        # A hard link is create-only on the same filesystem. It cannot replace
        # a receipt that appeared concurrently after the preflight check.
        os.link(temporary, path)
        published = True
        temporary.unlink()
        os.chmod(path, 0o600)
    except OSError as exc:
        try:
            temporary.unlink()
        except OSError:
            pass
        if published:
            try:
                path.unlink()
            except OSError:
                pass
        fail(f"could not publish receipt {path}: {exc}")


def default_destination() -> Path:
    return (
        Path.home()
        / "Library"
        / "Developer"
        / "MeoMeoPlayer"
        / "AndroidEngine"
        / "host"
        / f"android-engine-{uuid.uuid4().hex}"
    )


def default_receipt() -> Path:
    return (
        Path.home()
        / "Library"
        / "Developer"
        / "MeoMeoPlayer"
        / "AndroidEngine"
        / "provenance"
        / "android-engine-receipt.json"
    )


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--build-provenance",
        "--provenance",
        dest="build_provenance",
        type=Path,
        required=True,
        help="completed provenance/build-provenance.json",
    )
    parser.add_argument(
        "--destination",
        "--archive-root",
        dest="destination",
        type=Path,
        help="new extraction directory outside Documents",
    )
    parser.add_argument(
        "--output",
        "--receipt",
        dest="receipt",
        type=Path,
        help="receipt JSON path (default: AndroidEngine/provenance/android-engine-receipt.json)",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    destination: Path | None = None
    try:
        provenance_path = args.build_provenance.expanduser()
        if provenance_path.is_symlink():
            fail(f"build provenance must not be a symlink: {provenance_path}")
        provenance_path = provenance_path.resolve(strict=False)
        (
            provenance,
            archive_path,
            archive_sha,
            source_path,
            source_sha,
            pinned_path,
            pinned_sha,
        ) = verify_provenance(provenance_path)
        destination = new_destination(args.destination or default_destination())
        extracted = extract_archive(archive_path, destination)
        engine_relative, engine_path = find_engine(destination, extracted)
        engine_sha = sha256_file(engine_path)
        receipt_path = Path(os.path.abspath(os.fspath((args.receipt or default_receipt()).expanduser())))
        receipt = {
            "schema": RECEIPT_SCHEMA,
            "product": "MeoMeoPlayer",
            "component": "aosp-android-emulator-host-engine",
            "archive_root": str(destination),
            "engine_path": str(engine_path),
            "engine_relative_path": engine_relative,
            "engine_sha256": engine_sha,
            "zip_sha256": archive_sha,
            "archive_sha256": archive_sha,
            "archive_filename": archive_path.name,
            "archive_bytes": archive_path.stat().st_size,
            "source_provenance_path": str(source_path),
            "source_provenance_sha256": source_sha,
            "pinned_manifest_path": str(pinned_path),
            "pinned_manifest_sha256": pinned_sha,
            "build_provenance_path": str(provenance_path),
            "build_provenance_schema": provenance.get("schema"),
            "target": provenance.get("target"),
            "configuration": provenance.get("configuration"),
            "sdk_binary_copy": False,
            "custom_guest_built": False,
            "game_compatibility": False,
            "play_store": False,
            "play_integrity": False,
            "claims": {
                "customGuestBuilt": False,
                "game": False,
                "store": False,
                "integrity": False,
            },
        }
        atomic_write_receipt(receipt_path, receipt)
        print(json.dumps({"status": "prepared", "receipt": str(receipt_path), "engine": str(engine_path)}))
        return 0
    except PreparationError as exc:
        if destination is not None:
            shutil.rmtree(destination, ignore_errors=True)
        print(f"prepare-android-engine: {exc}", file=sys.stderr)
        return 2
    except (OSError, ValueError, RuntimeError, NotImplementedError, KeyError, zipfile.BadZipFile) as exc:
        if destination is not None:
            shutil.rmtree(destination, ignore_errors=True)
        print(f"prepare-android-engine: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
