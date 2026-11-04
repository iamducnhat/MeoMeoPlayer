#!/usr/bin/env python3
"""Generate Python gRPC bindings from the pinned AOSP emulator proto."""

from __future__ import annotations

import pathlib
import shutil
import sys

from grpc_tools import protoc


ROOT = pathlib.Path(__file__).resolve().parent
PROTO = ROOT / "proto" / "emulator_controller.proto"
OUT = ROOT / "generated"


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "__init__.py").touch()
    import grpc_tools

    include = pathlib.Path(grpc_tools.__file__).resolve().parent / "_proto"
    args = [
        "protoc",
        f"-I{PROTO.parent}",
        f"-I{include}",
        f"--python_out={OUT}",
        f"--grpc_python_out={OUT}",
        str(PROTO),
    ]
    result = protoc.main(args)
    if result != 0:
        return result

    # grpc_tools emits the module next to the package's proto root. Keep the
    # generated directory deliberately flat so runtime_bridge.py can be
    # bundled and imported without a generated Python package hierarchy.
    for name in ("emulator_controller_pb2.py", "emulator_controller_pb2_grpc.py"):
        path = OUT / name
        if not path.exists():
            raise RuntimeError(f"protoc did not produce {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
