#!/usr/bin/env python3
"""Extract the official Play Store APK from an installed Android SDK image.

The SDK system image is a GPT disk containing an Android dynamic-partition
``super`` image.  This helper validates the GPT, liblp geometry/metadata and
the selected logical partition before materialising ``product`` into a
temporary image and asking erofs-utils to extract Phonesky.

It is intentionally an offline preparation tool.  It never writes to the SDK
image, starts an emulator, or installs an APK into a guest.  The extracted
APK and a JSON provenance record are written under the caller-selected output
directory (by default ``.build/play-store-tools``).

The EROFS reader is kept external because macOS does not ship one.  Pass
``--dump-erofs`` or place ``dump.erofs`` in ``.build/play-store-tools``.
Homebrew's arm64 erofs-utils binary works when its lz4/xz libraries are
available under /opt/homebrew/opt.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path
from typing import BinaryIO, Iterable


SECTOR = 512
GPT_HEADER_LBA = 1
GPT_ENTRIES_LBA = 2
GPT_SIGNATURE = b"EFI PART"
LP_GEOMETRY_MAGIC = 0x616C4467
LP_HEADER_MAGIC = 0x414C5030
LP_GEOMETRY_SIZE = 4096
LP_HEADER_MIN_SIZE = 128
LP_GEOMETRY_STRUCT_SIZE = 52
LP_METADATA_HEADER_SIZE = 128
LP_TARGET_LINEAR = 0
LP_TARGET_ZERO = 1


class PreparationError(RuntimeError):
    pass


def fail(message: str) -> "NoReturn":
    raise PreparationError(message)


def sha256_file(path: Path, chunk_size: int = 16 * 1024 * 1024) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while True:
            block = source.read(chunk_size)
            if not block:
                return digest.hexdigest()
            digest.update(block)


def read_at(source: BinaryIO, offset: int, length: int) -> bytes:
    if offset < 0 or length < 0:
        fail(f"invalid read range offset={offset} length={length}")
    if hasattr(os, "pread"):
        return os.pread(source.fileno(), length, offset)
    source.seek(offset)
    return source.read(length)


def checked_crc32(data: bytes, expected: int, what: str) -> None:
    actual = zlib.crc32(data) & 0xFFFFFFFF
    if actual != expected:
        fail(f"{what} CRC mismatch: expected 0x{expected:08x}, got 0x{actual:08x}")


def checked_sha256(data: bytes, expected: bytes, what: str) -> None:
    actual = hashlib.sha256(data).digest()
    if actual != expected:
        fail(f"{what} SHA-256 mismatch: expected {expected.hex()}, got {actual.hex()}")


def decode_c_string(raw: bytes, what: str) -> str:
    value = raw.split(b"\0", 1)[0]
    try:
        decoded = value.decode("ascii")
    except UnicodeDecodeError as error:
        fail(f"{what} is not ASCII: {error}")
    if not decoded:
        fail(f"{what} is empty")
    return decoded


def parse_gpt(source: BinaryIO, source_size: int) -> dict:
    if source_size < 2 * SECTOR or source_size % SECTOR:
        fail(f"source is not a whole-sector image ({source_size} bytes)")
    mbr = read_at(source, 0, SECTOR)
    if mbr[510:512] != b"\x55\xaa":
        fail("source is missing the protective MBR signature")

    header_offset = GPT_HEADER_LBA * SECTOR
    header = read_at(source, header_offset, SECTOR)
    if header[:8] != GPT_SIGNATURE:
        fail("source is missing a GPT header")
    header_size = struct.unpack_from("<I", header, 12)[0]
    if header_size < 92 or header_size > SECTOR:
        fail(f"unsupported GPT header size {header_size}")
    expected_header_crc = struct.unpack_from("<I", header, 16)[0]
    header_for_crc = bytearray(header[:header_size])
    header_for_crc[16:20] = b"\0" * 4
    checked_crc32(header_for_crc, expected_header_crc, "GPT header")
    current_lba, backup_lba, first_usable, last_usable = struct.unpack_from(
        "<QQQQ", header, 24
    )
    if current_lba != GPT_HEADER_LBA:
        fail(f"unexpected primary GPT LBA {current_lba}")
    disk_sectors = source_size // SECTOR
    if backup_lba >= disk_sectors or last_usable >= disk_sectors:
        fail("GPT sector bounds exceed source image")
    entries_lba, entry_count, entry_size, entries_crc = struct.unpack_from(
        "<QIII", header, 72
    )
    if not (1 <= entry_count <= 4096 and entry_size >= 128 and entry_size <= 4096):
        fail(f"invalid GPT entry geometry count={entry_count} size={entry_size}")
    entries_bytes = entry_count * entry_size
    entries_offset = entries_lba * SECTOR
    if entries_offset + entries_bytes > source_size:
        fail("GPT partition entry array exceeds source image")
    entries = read_at(source, entries_offset, entries_bytes)
    checked_crc32(entries, entries_crc, "GPT partition entries")

    partitions: list[dict] = []
    for index in range(entry_count):
        entry = entries[index * entry_size : (index + 1) * entry_size]
        if not any(entry):
            continue
        first_lba, last_lba, attributes = struct.unpack_from("<QQQ", entry, 32)
        if first_lba > last_lba or last_lba >= disk_sectors:
            fail(f"GPT partition {index} has invalid bounds")
        name = entry[56:128].decode("utf-16le", errors="strict").split("\0", 1)[0]
        partitions.append(
            {
                "index": index,
                "type_guid_raw": entry[:16].hex(),
                "unique_guid_raw": entry[16:32].hex(),
                "first_lba": first_lba,
                "last_lba": last_lba,
                "attributes": attributes,
                "name": name,
            }
        )
    if not partitions:
        fail("GPT contains no partitions")
    return {
        "disk_sectors": disk_sectors,
        "header_crc32": f"0x{expected_header_crc:08x}",
        "entries_lba": entries_lba,
        "entry_count": entry_count,
        "entry_size": entry_size,
        "partitions": partitions,
    }


def parse_geometry(source: BinaryIO, super_offset: int, super_size: int) -> dict:
    geometries: list[dict] = []
    for relative in (LP_GEOMETRY_SIZE, 2 * LP_GEOMETRY_SIZE):
        raw = read_at(source, super_offset + relative, LP_GEOMETRY_SIZE)
        if len(raw) < LP_GEOMETRY_STRUCT_SIZE:
            fail("truncated liblp geometry")
        magic, struct_size = struct.unpack_from("<II", raw, 0)
        if magic != LP_GEOMETRY_MAGIC or struct_size < LP_GEOMETRY_STRUCT_SIZE:
            fail(f"invalid liblp geometry at super+0x{relative:x}")
        checksum = raw[8:40]
        digest_input = bytearray(raw[:struct_size])
        digest_input[8:40] = b"\0" * 32
        checked_sha256(digest_input, checksum, f"liblp geometry at super+0x{relative:x}")
        metadata_max_size, slot_count, logical_block_size = struct.unpack_from(
            "<III", raw, 40
        )
        if metadata_max_size == 0 or metadata_max_size % SECTOR:
            fail("liblp metadata_max_size is not a non-zero sector multiple")
        if slot_count == 0 or slot_count > 32:
            fail(f"invalid liblp metadata slot count {slot_count}")
        if logical_block_size < SECTOR or logical_block_size & (logical_block_size - 1):
            fail(f"invalid liblp logical block size {logical_block_size}")
        geometries.append(
            {
                "relative_offset": relative,
                "struct_size": struct_size,
                "metadata_max_size": metadata_max_size,
                "metadata_slot_count": slot_count,
                "logical_block_size": logical_block_size,
                "checksum": checksum.hex(),
            }
        )
    if geometries[0]["metadata_max_size"] != geometries[1]["metadata_max_size"]:
        fail("primary and backup liblp geometry disagree")
    if geometries[0]["metadata_slot_count"] != geometries[1]["metadata_slot_count"]:
        fail("primary and backup liblp slot counts disagree")
    return geometries[0]


def parse_metadata(source: BinaryIO, metadata_offset: int, metadata_max_size: int) -> dict:
    raw = read_at(source, metadata_offset, metadata_max_size)
    if len(raw) < LP_METADATA_HEADER_SIZE:
        fail("truncated liblp metadata")
    magic, major, minor, header_size = struct.unpack_from("<IHHI", raw, 0)
    if magic != LP_HEADER_MAGIC:
        fail(f"invalid liblp metadata magic at 0x{metadata_offset:x}")
    if header_size < LP_HEADER_MIN_SIZE or header_size > metadata_max_size:
        fail(f"invalid liblp metadata header size {header_size}")
    header_checksum = raw[12:44]
    header_input = bytearray(raw[:header_size])
    header_input[12:44] = b"\0" * 32
    checked_sha256(header_input, header_checksum, "liblp metadata header")
    tables_size = struct.unpack_from("<I", raw, 44)[0]
    tables_checksum = raw[48:80]
    if header_size + tables_size > metadata_max_size:
        fail("liblp tables exceed metadata slot")
    tables = raw[header_size : header_size + tables_size]
    checked_sha256(tables, tables_checksum, "liblp metadata tables")
    descriptor_values = [struct.unpack_from("<III", raw, offset) for offset in (80, 92, 104, 116)]
    names = ("partitions", "extents", "groups", "block_devices")
    descriptors = dict(zip(names, descriptor_values))
    for name, (offset, count, entry_size) in descriptors.items():
        if count > 1_000_000 or entry_size == 0:
            fail(f"invalid liblp {name} table descriptor")
        end = offset + count * entry_size
        if end > tables_size:
            fail(f"liblp {name} table exceeds tables_size")

    def table(name: str) -> bytes:
        offset, count, entry_size = descriptors[name]
        return b"".join(
            tables[offset + i * entry_size : offset + (i + 1) * entry_size]
            for i in range(count)
        )

    partitions: list[dict] = []
    offset, count, entry_size = descriptors["partitions"]
    if entry_size < 52:
        fail("liblp partition entry is too small")
    for i in range(count):
        entry = tables[offset + i * entry_size : offset + (i + 1) * entry_size]
        name = decode_c_string(entry[:36], f"liblp partition {i} name")
        attributes, first_extent, extent_count, group = struct.unpack_from("<IIII", entry, 36)
        partitions.append(
            {
                "index": i,
                "name": name,
                "attributes": attributes,
                "first_extent_index": first_extent,
                "num_extents": extent_count,
                "group_index": group,
            }
        )

    extents: list[dict] = []
    offset, count, entry_size = descriptors["extents"]
    if entry_size < 24:
        fail("liblp extent entry is too small")
    for i in range(count):
        entry = tables[offset + i * entry_size : offset + (i + 1) * entry_size]
        number_sectors, target_type = struct.unpack_from("<QI", entry, 0)
        target_data = struct.unpack_from("<Q", entry, 12)[0]
        target_source = struct.unpack_from("<I", entry, 20)[0]
        if target_type not in (LP_TARGET_LINEAR, LP_TARGET_ZERO):
            fail(f"unsupported liblp extent target type {target_type}")
        extents.append(
            {
                "index": i,
                "num_sectors": number_sectors,
                "target_type": target_type,
                "target_data": target_data,
                "target_source": target_source,
            }
        )

    blocks: list[dict] = []
    offset, count, entry_size = descriptors["block_devices"]
    if entry_size < 64:
        fail("liblp block-device entry is too small")
    for i in range(count):
        entry = tables[offset + i * entry_size : offset + (i + 1) * entry_size]
        first_sector, alignment, alignment_offset, size = struct.unpack_from("<QIIQ", entry, 0)
        blocks.append(
            {
                "index": i,
                "first_logical_sector": first_sector,
                "alignment": alignment,
                "alignment_offset": alignment_offset,
                "size": size,
                "partition_name": decode_c_string(entry[24:60], f"liblp block {i} name"),
                "flags": struct.unpack_from("<I", entry, 60)[0],
            }
        )
    if not blocks:
        fail("liblp metadata has no block devices")
    return {
        "major_version": major,
        "minor_version": minor,
        "header_size": header_size,
        "tables_size": tables_size,
        "header_checksum": header_checksum.hex(),
        "tables_checksum": tables_checksum.hex(),
        "descriptors": descriptors,
        "partitions": partitions,
        "extents": extents,
        "block_devices": blocks,
    }


def find_product_extents(metadata: dict) -> tuple[list[dict], int]:
    products = [item for item in metadata["partitions"] if item["name"] == "product"]
    if len(products) != 1:
        fail(f"expected exactly one product partition, found {len(products)}")
    product = products[0]
    first = product["first_extent_index"]
    end = first + product["num_extents"]
    if end > len(metadata["extents"]):
        fail("product extent range exceeds liblp extent table")
    extents = metadata["extents"][first:end]
    if not extents:
        fail("product has no extents")
    if any(item["target_source"] != 0 for item in extents):
        fail("product references an unsupported secondary block device")
    size = sum(item["num_sectors"] for item in extents) * SECTOR
    return extents, size


def copy_logical_partition(
    source: BinaryIO,
    destination: Path,
    super_offset: int,
    super_size: int,
    extents: Iterable[dict],
) -> int:
    destination.parent.mkdir(parents=True, exist_ok=True)
    written = 0
    with destination.open("w+b") as target:
        for extent in extents:
            length = extent["num_sectors"] * SECTOR
            if extent["target_type"] == LP_TARGET_LINEAR:
                relative = extent["target_data"] * SECTOR
                if relative + length > super_size:
                    fail("linear product extent exceeds GPT super partition")
                target.seek(written)
                remaining = length
                position = super_offset + relative
                while remaining:
                    amount = min(16 * 1024 * 1024, remaining)
                    block = read_at(source, position, amount)
                    if len(block) != amount:
                        fail("truncated source while materialising product")
                    target.write(block)
                    position += amount
                    remaining -= amount
            elif extent["target_type"] == LP_TARGET_ZERO:
                target.seek(written + length)
            written += length
        target.truncate(written)
    return written


def find_tool(explicit: str | None, root: Path) -> Path:
    candidates = []
    if explicit:
        candidates.append(Path(explicit))
    env_path = os.environ.get("MEOMEOPLAYER_DUMP_EROFS")
    if env_path:
        candidates.append(Path(env_path))
    candidates.append(root / ".build" / "play-store-tools" / "dump.erofs")
    which = shutil.which("dump.erofs")
    if which:
        candidates.append(Path(which))
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate.resolve()
    fail("dump.erofs was not found; pass --dump-erofs or provide erofs-utils")


def tool_environment() -> dict[str, str]:
    environment = os.environ.copy()
    library_paths = [
        "/opt/homebrew/opt/lz4/lib",
        "/opt/homebrew/opt/xz/lib",
    ]
    existing = environment.get("DYLD_LIBRARY_PATH")
    if existing:
        library_paths.append(existing)
    environment["DYLD_LIBRARY_PATH"] = os.pathsep.join(
        path for path in library_paths if Path(path).is_dir()
    )
    return environment


def extract_apk(tool: Path, product_image: Path, output: Path) -> tuple[str, str]:
    candidate_paths = (
        "/priv-app/Phonesky/Phonesky.apk",
        "/app/Phonesky/Phonesky.apk",
        "/priv-app/Phonesky/Phonesky.apk",
    )
    output.parent.mkdir(parents=True, exist_ok=True)
    errors: list[str] = []
    for image_path in candidate_paths:
        temporary = output.with_name(output.name + ".tmp")
        try:
            with temporary.open("wb") as target:
                completed = subprocess.run(
                    [str(tool), "--cat", f"--path={image_path}", str(product_image)],
                    stdout=target,
                    stderr=subprocess.PIPE,
                    env=tool_environment(),
                    check=False,
                )
            if completed.returncode == 0 and temporary.stat().st_size > 4:
                with temporary.open("rb") as probe:
                    if probe.read(4) == b"PK\x03\x04":
                        os.replace(temporary, output)
                        return image_path, sha256_file(output)
            errors.append(f"{image_path}: {completed.stderr.decode(errors='replace').strip()}")
        finally:
            temporary.unlink(missing_ok=True)
    fail("could not extract Phonesky from product EROFS:\n" + "\n".join(errors))


def aapt_badging(apk: Path) -> dict:
    aapt2 = shutil.which("aapt2")
    if not aapt2:
        sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
        if sdk:
            versions = sorted(Path(sdk).glob("build-tools/*/aapt2"), reverse=True)
            aapt2 = str(versions[0]) if versions else None
    if not aapt2:
        return {}
    completed = subprocess.run([aapt2, "dump", "badging", str(apk)], capture_output=True, text=True)
    if completed.returncode:
        return {"error": completed.stderr.strip()}
    first = completed.stdout.splitlines()[0] if completed.stdout else ""
    match = re.match(
        r"package: name='([^']+)' versionCode='([^']+)' versionName='([^']+)'",
        first,
    )
    return {
        "package_line": first,
        "package": match.group(1) if match else None,
        "version_code": match.group(2) if match else None,
        "version_name": match.group(3) if match else None,
    }


def run(args: argparse.Namespace) -> dict:
    root = Path(__file__).resolve().parents[1]
    source = Path(args.source).expanduser().resolve()
    output_dir = Path(args.output).expanduser().resolve()
    if not source.is_file():
        fail(f"SDK image does not exist: {source}")
    source_size = source.stat().st_size
    output_dir.mkdir(parents=True, exist_ok=True)
    product_image = output_dir / "product.img"
    apk = output_dir / "Phonesky.apk"
    provenance_path = output_dir / "play-store-provenance.json"
    tool = find_tool(args.dump_erofs, root)

    started = time.time()
    with source.open("rb") as source_file:
        gpt = parse_gpt(source_file, source_size)
        super_partitions = [item for item in gpt["partitions"] if item["name"] == "super"]
        if len(super_partitions) != 1:
            fail(f"expected one GPT super partition, found {len(super_partitions)}")
        super_partition = super_partitions[0]
        super_offset = super_partition["first_lba"] * SECTOR
        super_size = (super_partition["last_lba"] - super_partition["first_lba"] + 1) * SECTOR
        geometry = parse_geometry(source_file, super_offset, super_size)
        # The GPT partition starts with a reserved 4 KiB block.  liblp then
        # stores primary geometry, backup geometry, and the first metadata
        # slot, in that order; hence the first metadata copy is at +12 KiB.
        metadata_base = super_offset + 3 * LP_GEOMETRY_SIZE
        metadata = parse_metadata(source_file, metadata_base, geometry["metadata_max_size"])
        extents, product_size = find_product_extents(metadata)
        actual_size = copy_logical_partition(
            source_file, product_image, super_offset, super_size, extents
        )
    if actual_size != product_size:
        fail(f"materialised product size mismatch {actual_size} != {product_size}")

    image_path, apk_sha256 = extract_apk(tool, product_image, apk)
    provenance = {
        "schema": "meomeoplayer.play-store-preparation.v1",
        "created_at_unix": int(time.time()),
        "source": {
            "path": str(source),
            "size_bytes": source_size,
            "sha256": sha256_file(source) if args.hash_source else None,
            "sdk_image_directory": str(source.parent),
            "source_properties": str(source.parent / "source.properties"),
        },
        "gpt": gpt,
        "super_partition": {
            **super_partition,
            "offset_bytes": super_offset,
            "size_bytes": super_size,
        },
        "liblp": {
            "geometry": geometry,
            "metadata": metadata,
            "selected_partition": "product",
            "product_extents": extents,
            "product_size_bytes": product_size,
        },
        "erofs": {
            "tool": str(tool),
            "tool_version": subprocess.run(
                [str(tool), "--version"],
                capture_output=True,
                text=True,
                env=tool_environment(),
                check=False,
            ).stdout.strip(),
            "materialised_image": str(product_image),
        },
        "apk": {
            "path_in_product": image_path,
            "path": str(apk),
            "size_bytes": apk.stat().st_size,
            "sha256": apk_sha256,
            "aapt2": aapt_badging(apk),
        },
        "elapsed_seconds": round(time.time() - started, 3),
        "writes": [str(product_image), str(apk), str(provenance_path)],
        "scope": "offline extraction only; no guest installation or emulator start",
    }
    temporary = provenance_path.with_name(provenance_path.name + ".tmp")
    temporary.write_text(json.dumps(provenance, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, provenance_path)
    return provenance


def parser() -> argparse.ArgumentParser:
    sdk_default = (
        Path.home()
        / "Library/Android/sdk/system-images/android-36.1/google_apis_playstore/arm64-v8a/system.img"
    )
    command = argparse.ArgumentParser(description=__doc__)
    command.add_argument("--source", default=str(sdk_default), help="installed SDK system.img")
    command.add_argument(
        "--output",
        default=".build/play-store-tools",
        help="directory for product.img, Phonesky.apk and provenance JSON",
    )
    command.add_argument("--dump-erofs", help="path to erofs-utils dump.erofs")
    command.add_argument(
        "--hash-source",
        action="store_true",
        help="also hash the complete source image (slower, but stronger provenance)",
    )
    return command


def main() -> int:
    try:
        result = run(parser().parse_args())
    except (OSError, PreparationError, subprocess.SubprocessError) as error:
        print(f"prepare-play-store: error: {error}", file=sys.stderr)
        return 2
    print(json.dumps({"apk": result["apk"], "provenance": result["writes"][-1]}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
