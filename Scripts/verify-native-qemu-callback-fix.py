#!/usr/bin/env python3
"""Run the bounded link-owner/disassembly gate for the netsim callback fix.

This is a read-only review gate. It does not start QEMU, change a package, or
inspect a guest. The caller supplies the final binary plus the link map and
the disassembly excerpt produced for that exact binary.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys


EXPECTED_OWNER = "archives/libadb-service.a(adb_service.grpc.pb.cc.o)"
PROCEED_TOKEN = "CallbackWithSuccessTag7Proceed"
INVOKE_TOKEN = "InvokeObjectIZN4grpc8internal22CallbackWithSuccessTag7Proceed"


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def regular_file(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        raise RuntimeError(f"{label} is missing or is not a regular file: {path}")
    return path


def invoke_body(disassembly: str) -> str:
    lines = disassembly.splitlines()
    start = next((index for index, line in enumerate(lines) if INVOKE_TOKEN in line and line.rstrip().endswith(":")), None)
    if start is None:
        raise RuntimeError("InvokeObject<CallbackWithSuccessTag::Proceed> symbol is absent from disassembly")
    end = len(lines)
    for index in range(start + 1, len(lines)):
        if re.match(r"^-?(?:__?Z|_ZN)[^\n]*:$", lines[index].strip()):
            end = index
            break
    body = "\n".join(lines[start:end])
    if not body.strip():
        raise RuntimeError("InvokeObject disassembly body is empty")
    return body


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", type=Path, required=True)
    parser.add_argument("--link-map", type=Path, required=True)
    parser.add_argument("--disassembly", type=Path, required=True)
    parser.add_argument("--expected-sha256")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()

    try:
        qemu_input = args.qemu.expanduser()
        link_map_input = args.link_map.expanduser()
        disassembly_input = args.disassembly.expanduser()
        regular_file(qemu_input, "QEMU binary")
        regular_file(link_map_input, "link map")
        regular_file(disassembly_input, "disassembly")
        qemu = qemu_input.resolve(strict=True)
        link_map = link_map_input.resolve(strict=True)
        disassembly = disassembly_input.resolve(strict=True)
        qemu_sha256 = sha256(qemu)
        if args.expected_sha256 and qemu_sha256 != args.expected_sha256:
            raise RuntimeError(
                f"QEMU SHA-256 mismatch: expected {args.expected_sha256}, got {qemu_sha256}"
            )

        link_text = link_map.read_text(encoding="utf-8", errors="replace")
        owner_lines = [line for line in link_text.splitlines() if EXPECTED_OWNER in line]
        owner_match = re.search(r"^\[\s*(\d+)\]\s+", owner_lines[0]) if owner_lines else None
        if owner_match is None:
            raise RuntimeError(f"link map does not contain the required owner with an object index: {EXPECTED_OWNER}")
        owner_index = int(owner_match.group(1))
        owner_marker = f"[{owner_index:4d}]"
        proceed_lines = [
            line for line in link_text.splitlines()
            if line.startswith("0x") and owner_marker in line and PROCEED_TOKEN in line and "CallbackWithSuccessTag" in line
        ]
        invoke_lines = [
            line for line in link_text.splitlines()
            if line.startswith("0x") and owner_marker in line and INVOKE_TOKEN in line
        ]
        if not owner_lines:
            raise RuntimeError(f"link map does not contain the required owner: {EXPECTED_OWNER}")
        if not proceed_lines:
            raise RuntimeError("link map does not contain CallbackWithSuccessTag::Proceed")
        if not invoke_lines:
            raise RuntimeError("link map does not contain the selected InvokeObject callback body")

        disassembly_text = disassembly.read_text(encoding="utf-8", errors="replace")
        body = invoke_body(disassembly_text)
        if "cbz" not in body.lower():
            raise RuntimeError("selected InvokeObject body has no empty-target branch")
        if "ret" not in body.lower():
            raise RuntimeError("selected InvokeObject body has no normal return")
        if "__throw_bad_function_call" in body:
            raise RuntimeError("selected InvokeObject body still branches to __throw_bad_function_call")

        report = {
            "schema": "meomeoplayer.android-engine.netsim-callback-fix.binary-gate.v1",
            "status": "passed",
            "qemu": {"path": str(qemu), "sha256": qemu_sha256, "bytes": qemu.stat().st_size},
            "link_map": {
                "path": str(link_map),
                "required_owner": EXPECTED_OWNER,
                "owner_index": owner_index,
                "owner_lines": owner_lines,
                "proceed_lines": proceed_lines,
                "invoke_lines": invoke_lines,
            },
            "disassembly": {
                "path": str(disassembly),
                "empty_target_branch": "cbz" in body.lower(),
                "normal_return": "ret" in body.lower(),
                "forbidden_throw_branch": False,
            },
        }
    except (OSError, RuntimeError, ValueError) as error:
        print(f"verify-native-qemu-callback-fix: {error}", file=sys.stderr)
        return 1

    rendered = json.dumps(report, indent=2, sort_keys=True) + "\n"
    if args.output:
        output = args.output.expanduser().resolve()
        output.parent.mkdir(parents=True, exist_ok=True)
        temporary = output.with_name(f".{output.name}.tmp")
        temporary.write_text(rendered, encoding="utf-8")
        temporary.replace(output)
    print(rendered, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
