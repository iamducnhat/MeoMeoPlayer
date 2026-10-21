#!/usr/bin/env python3
"""Materialize the product-owned SystemUI release values in AOSP.

The Android release-config graph is part of the pinned AOSP checkout, so the
project keeps only the two additional values here and stages them immediately
before ``lunch``.  Existing upstream files are never replaced silently.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import tempfile
from pathlib import Path


def fail(message: str) -> None:
    raise SystemExit(f"stage-systemui-releaseflags: error: {message}")


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", type=Path, required=True)
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[2]
    source = repo_root / "GuestOS/systemui/releaseflags/bp4a/com.android.systemui"
    destination = args.aosp_root.resolve() / "build/release/aconfig/bp4a/com.android.systemui"
    if not args.aosp_root.is_dir() or args.aosp_root.is_symlink():
        fail(f"AOSP root is not a regular directory: {args.aosp_root}")
    if not source.is_dir() or source.is_symlink():
        fail(f"release value source is not a regular directory: {source}")
    if not destination.is_dir() or destination.is_symlink():
        fail(f"pinned bp4a SystemUI release directory is missing or unsafe: {destination}")
    upstream_bp = destination / "Android.bp"
    if not upstream_bp.is_file() or upstream_bp.is_symlink():
        fail(f"upstream release Android.bp is missing or unsafe: {upstream_bp}")

    staged = []
    for path in sorted(source.glob("*_flag_values.textproto")):
        if not path.is_file() or path.is_symlink():
            fail(f"release value source is not a regular file: {path}")
        target = destination / path.name
        if target.exists() or target.is_symlink():
            if target.is_symlink() or not target.is_file():
                fail(f"refusing to replace non-file destination: {target}")
            if target.read_bytes() != path.read_bytes():
                fail(f"destination already contains different bytes: {target}")
            staged.append((target, "already_present"))
            continue
        with tempfile.NamedTemporaryFile(
            mode="wb", prefix=f".{path.name}.", dir=destination, delete=False
        ) as stream:
            stream.write(path.read_bytes())
            temporary = Path(stream.name)
        os.chmod(temporary, 0o644)
        os.replace(temporary, target)
        staged.append((target, "copied"))

    print(f"SystemUI release values: PASS ({len(staged)} files)")
    for target, status in staged:
        print(f"{status}: {target.name} sha256={digest(target)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
