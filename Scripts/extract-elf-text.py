#!/usr/bin/env python3
"""Extract one bounded .text section from the guest's ELF object.

The guest is deliberately built as an ELF relocatable for aarch64-none-elf.
This tiny extractor keeps the native selftest independent of host objcopy
availability while still deriving the bytes from clang's actual object file.
"""

from __future__ import annotations

import struct
import sys
from pathlib import Path

MAX_PAYLOAD = 16 * 1024 * 1024


def fail(message: str) -> None:
    raise SystemExit(f"extract-elf-text: {message}")


def c_string(table: bytes, offset: int) -> bytes:
    if offset < 0 or offset >= len(table):
        fail("section-name offset is outside the string table")
    end = table.find(b"\0", offset)
    if end < 0:
        fail("unterminated section name")
    return table[offset:end]


def extract(source: Path, destination: Path) -> None:
    data = source.read_bytes()
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        fail("expected a little-endian ELF64 object")

    # ELF64 header fields after e_ident.
    fields = struct.unpack_from("<HHIQQQIHHHHHH", data, 16)
    _, machine, _, _, _, section_offset, _, _, _, _, section_entry_size, section_count, string_index = fields
    if machine != 183:  # EM_AARCH64
        fail(f"expected EM_AARCH64 (183), got {machine}")
    if section_entry_size != 64 or section_count == 0 or string_index >= section_count:
        fail("unsupported or malformed section table")
    table_end = section_offset + section_count * section_entry_size
    if section_offset < 64 or table_end > len(data):
        fail("section table is outside the object")

    sections = []
    for index in range(section_count):
        offset = section_offset + index * section_entry_size
        sections.append(struct.unpack_from("<IIQQQQIIQQ", data, offset))
    string_section = sections[string_index]
    string_offset, string_size = string_section[4], string_section[5]
    if string_offset + string_size > len(data):
        fail("section-name string table is outside the object")
    names = data[string_offset:string_offset + string_size]

    text = None
    for section in sections:
        name_offset, section_type, _, _, section_file_offset, section_size, _, _, _, _ = section
        if c_string(names, name_offset) == b".text":
            if section_type != 1 or section_size == 0:
                fail(".text is not a non-empty PROGBITS section")
            if section_size > MAX_PAYLOAD or section_file_offset + section_size > len(data):
                fail(".text is outside the permitted payload bounds")
            text = data[section_file_offset:section_file_offset + section_size]
            break
    if text is None:
        fail(".text section not found")
    if len(text) % 4:
        fail("guest instructions are not 4-byte aligned")
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(text)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        fail("usage: extract-elf-text.py INPUT.o OUTPUT.bin")
    extract(Path(sys.argv[1]), Path(sys.argv[2]))
