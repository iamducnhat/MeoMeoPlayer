#!/usr/bin/env python3
"""Remove copied Finder metadata from a macOS app bundle.

Only the two Finder presentation attributes are removed.  The helper leaves
``com.apple.provenance`` and every other xattr alone; those attributes can be
owned by the system and are not required to assemble the app.  Excluded
directories are never traversed, which keeps an embedded managed Android
package byte-for-byte and mode-for-mode unchanged.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import stat
import subprocess
import sys
from typing import Iterable


ATTRIBUTES = ("com.apple.FinderInfo", "com.apple.ResourceFork")
XATTR_TOOL = "/usr/bin/xattr"


class MetadataCleanupError(RuntimeError):
    pass


def absolute_directory(value: str, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise MetadataCleanupError(f"{label} must be absolute: {path}")
    try:
        info = path.lstat()
    except OSError as exc:
        raise MetadataCleanupError(f"{label} cannot be inspected: {path}: {exc}") from exc
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
        raise MetadataCleanupError(f"{label} must be a real directory: {path}")
    return path


def iter_targets(root: Path, excluded: Iterable[Path]) -> Iterable[Path]:
    """Yield app-owned files/directories while pruning excluded subtrees."""

    root = root.resolve()
    exclusions = tuple(path.resolve() for path in excluded)
    for current, directories, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        directories[:] = sorted(directories)
        files[:] = sorted(files)
        directories_to_walk: list[str] = []
        for name in directories:
            path = current_path / name
            if path.resolve() in exclusions or any(path.resolve().is_relative_to(item) for item in exclusions):
                continue
            if path.is_symlink():
                continue
            directories_to_walk.append(name)
        directories[:] = directories_to_walk
        yield current_path
        for name in files:
            path = current_path / name
            if path.is_symlink():
                continue
            yield path


def _list_attributes(path: Path) -> set[str]:
    # The system Python shipped with macOS 27 does not expose the Linux-style
    # os.listxattr/removexattr bindings.  Prefer them when available, but keep
    # the same narrow behavior through Apple's xattr tool on macOS.
    listxattr = getattr(os, "listxattr", None)
    if listxattr is not None:
        try:
            return {value.decode("utf-8") if isinstance(value, bytes) else value for value in listxattr(path)}
        except OSError as exc:
            raise MetadataCleanupError(f"could not inspect xattrs on {path}: {exc}") from exc

    try:
        completed = subprocess.run(
            [XATTR_TOOL, str(path)],
            check=True,
            capture_output=True,
            text=True,
        )
    except FileNotFoundError as exc:
        raise MetadataCleanupError(f"xattr tool is unavailable while inspecting {path}: {XATTR_TOOL}") from exc
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or str(exc)).strip()
        raise MetadataCleanupError(f"could not inspect xattrs on {path}: {detail}") from exc
    return {line for line in completed.stdout.splitlines() if line}


def _remove_xattr(attribute: str, path: Path) -> None:
    removexattr = getattr(os, "removexattr", None)
    if removexattr is not None:
        removexattr(path, attribute)
        return

    try:
        subprocess.run(
            [XATTR_TOOL, "-d", attribute, str(path)],
            check=True,
            capture_output=True,
            text=True,
        )
    except FileNotFoundError as exc:
        raise MetadataCleanupError(f"xattr tool is unavailable while removing {attribute} from {path}: {XATTR_TOOL}") from exc
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or str(exc)).strip()
        raise MetadataCleanupError(f"could not remove {attribute} from {path}: {detail}") from exc


def _remove_attribute(attribute: str, path: Path) -> bool:
    if attribute not in _list_attributes(path):
        return False
    try:
        _remove_xattr(attribute, path)
        return True
    except (MetadataCleanupError, OSError):
        pass
    # Some copied source files are read-only.  Temporarily add owner-write,
    # remove only the known Finder attribute, and restore the exact mode even
    # when the xattr operation fails.
    original_mode = stat.S_IMODE(path.lstat().st_mode)
    temporary_mode = original_mode | stat.S_IWUSR
    if temporary_mode != original_mode:
        os.chmod(path, temporary_mode, follow_symlinks=False)
    try:
        try:
            _remove_xattr(attribute, path)
        except (MetadataCleanupError, OSError) as exc:
            raise MetadataCleanupError(f"could not remove {attribute} from {path}: {exc}") from exc
        else:
            return True
    finally:
        if temporary_mode != original_mode:
            os.chmod(path, original_mode, follow_symlinks=False)


def clean(root: Path, excluded: Iterable[Path], dry_run: bool = False) -> dict[str, int | bool]:
    visited = 0
    removed = 0
    for path in iter_targets(root, excluded):
        visited += 1
        if dry_run:
            continue
        for attribute in ATTRIBUTES:
            if _remove_attribute(attribute, path):
                removed += 1
    return {"visited": visited, "attributes_removed": removed, "dry_run": dry_run}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, help="absolute app bundle directory")
    parser.add_argument("--exclude", action="append", default=[], help="absolute subtree to leave untouched")
    parser.add_argument("--dry-run", action="store_true", help="walk only; do not invoke xattr")
    args = parser.parse_args(argv)
    try:
        root = absolute_directory(args.root, "app root")
        excluded = [absolute_directory(value, "excluded subtree") for value in args.exclude]
        result = clean(root, excluded, dry_run=args.dry_run)
    except (MetadataCleanupError, OSError) as exc:
        print(f"clean-app-metadata: {exc}", file=sys.stderr)
        return 2
    print(f"clean-app-metadata: visited={result['visited']} attributes_removed={result['attributes_removed']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
