#!/usr/bin/env python3
"""Create a managed GPU0045 package with a new, provenance-bound ADB tree.

This operation is deliberately narrower than a managed-system packager.  It
APFS-clones an existing GPU0045 candidate, replaces the complete
``platform-tools`` directory with a reviewed source-built package, and writes
an explicit rebind layer and delta.  The existing GPU0043/GPU0045 host layers,
guest images, host engine, and every other package entry are preserved.

The input platform-tools package is required to carry the source ADB manifest,
closure report, build recipe, and notices.  The corresponding-source archive
and the source ADB build receipt are supplied separately and are hash-bound to
those package files.  No existing path is replaced and no VM, ADB server, or
GUI is used.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import uuid
from typing import Any, Iterable, NoReturn


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
GPU0045_LAYER_SCHEMA = "meomeoplayer.managed-android-host-gpu0045-candidate-reference.v1"
GPU0043_LAYER_SCHEMA = "meomeoplayer.managed-android-host-gpu0043-candidate-reference.v1"
PLATFORM_TOOLS_SCHEMA = "meomeoplayer.source-adb-platform-tools.v1"
REBINDS_SCHEMA = "meomeoplayer.managed-android-host-platform-tools-rebind-reference.v1"
RECEIPT_SCHEMA = "meomeoplayer.managed-android-platform-tools-rebind-receipt.v1"
DELTA_SCHEMA = "meomeoplayer.managed-android-platform-tools-rebind-delta.v1"

PLATFORM_TOOLS_RELATIVE = "platform-tools"
HOST_RELATIVE = "provenance/host/managed-host-provenance.json"
BACKEND_RELATIVE = "emulator/lib64/libgfxstream_backend.dylib"
GUEST_RELATIVE = "provenance/guest/managed-guest-provenance.json"
GPU0043_LAYER_KEY = "derived_gpu_model_0043_layer"
GPU0045_LAYER_KEY = "derived_gpu_model_0045_layer"
GPU0043_MARKER_RELATIVE = "emulator/lib64/meomeo-gpu-model.json"
GPU0043_SCOPE_RELATIVE = "emulator/lib64/meomeo-gpu-model-scope.json"
GPU0043_RECEIPT_RELATIVE = "provenance/host/new0043-gpu-model-candidate-receipt.json"
GPU0043_DELTA_RELATIVE = "provenance/host/new0043-gpu-model-candidate-delta.json"
GPU0045_RECEIPT_RELATIVE = "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json"
GPU0045_DELTA_RELATIVE = "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json"
REBIND_RECEIPT_RELATIVE = "provenance/host/platform-tools-rebind-receipt.json"
REBIND_DELTA_RELATIVE = "provenance/host/platform-tools-rebind-delta.json"
IMAGE_RELATIVE = "system-images/android-36/meomeo/arm64-v8a"
HEX64 = set("0123456789abcdefABCDEF")
SOURCE_NOTICE_PREFIX = "NOTICES/SOURCE-ADB-"


class RebindError(RuntimeError):
    """A managed platform-tools rebind contract failure."""


def fail(message: str) -> NoReturn:
    raise RebindError(message)


def absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be absolute: {path}")
    spelling = os.fspath(path)
    if "\x00" in spelling or "\\" in spelling:
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(spelling))


def reject_symlink_ancestors(path: Path, label: str) -> None:
    current = path.parent
    while True:
        if current not in {Path("/tmp"), Path("/var"), Path("/var/tmp")} and current.is_symlink():
            fail(f"{label} has a symlinked ancestor: {current}")
        if current == current.parent:
            return
        current = current.parent


def directory(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} is not a regular directory: {path}")
    return path


def regular(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} is not a regular file: {path}")
    return path


def executable(path: Path, label: str) -> Path:
    regular(path, label)
    if not os.access(path, os.X_OK):
        fail(f"{label} is not executable: {path}")
    return path


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path, label: str) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
    except OSError as exc:
        fail(f"could not hash {label}: {exc}")
    return digest.hexdigest()


def require_hash(value: Any, label: str) -> str:
    if not isinstance(value, str) or len(value) != 64 or any(char not in HEX64 for char in value):
        fail(f"{label} must be a SHA-256 value")
    return value.lower()


def require_string(value: Any, label: str, *, expected: str | None = None) -> str:
    if not isinstance(value, str) or not value:
        fail(f"{label} must be a non-empty string")
    if expected is not None and value != expected:
        fail(f"{label} must be {expected!r}")
    return value


def require_bool(value: Any, label: str, expected: bool) -> None:
    if value is not expected:
        fail(f"{label} must be {expected}")


def safe_relative(value: Any, label: str) -> str:
    if (
        not isinstance(value, str)
        or not value
        or value.startswith(("/", "~"))
        or "\\" in value
        or "\x00" in value
        or value.endswith("/")
        or any(part in {"", ".", ".."} for part in value.split("/"))
    ):
        fail(f"{label} is not a safe relative package path")
    return value


def read_json(path: Path, label: str) -> dict[str, Any]:
    regular(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object")
    return value


def write_json(path: Path, value: dict[str, Any], *, create_only: bool = False) -> None:
    if create_only:
        reject_symlink_ancestors(path, "create-only JSON output")
        if os.path.lexists(path):
            fail(f"refusing to overwrite existing file: {path}")
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    try:
        temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    except OSError as exc:
        try:
            temporary.unlink()
        except OSError:
            pass
        fail(f"could not write JSON {path}: {exc}")


def internal_symlink_target(path: Path, root: Path) -> str:
    try:
        target = os.readlink(path)
        resolved = path.resolve(strict=True)
    except OSError as exc:
        fail(f"could not resolve package symlink {path}: {exc}")
    try:
        resolved.relative_to(root.resolve())
    except ValueError:
        fail(f"package symlink escapes the root: {path} -> {target}")
    return target


def inventory(root: Path, *, skip_system_json: bool = True) -> list[dict[str, Any]]:
    directory(root, "managed package")
    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in [*dirs, *files]:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if skip_system_json and relative == "system.json":
                continue
            if path.is_symlink():
                target = internal_symlink_target(path, root)
                payload = target.encode("utf-8")
                entries.append({
                    "path": relative,
                    "kind": "symlink",
                    "size": len(payload),
                    "sha256": sha256_bytes(payload),
                    "target": target,
                })
            elif path.is_file():
                entries.append({
                    "path": relative,
                    "kind": "regular",
                    "size": path.stat().st_size,
                    "sha256": sha256_file(path, relative),
                    "target": None,
                })
            elif path.is_dir():
                continue
            else:
                fail(f"package contains an unsupported special file: {path}")
    return sorted(entries, key=lambda entry: entry["path"])


def canonical_inventory(entries: Iterable[dict[str, Any]], label: str) -> list[dict[str, Any]]:
    result: list[dict[str, Any]] = []
    seen: set[str] = set()
    for index, raw in enumerate(entries):
        if not isinstance(raw, dict):
            fail(f"{label}[{index}] is not an inventory object")
        entry = dict(raw)
        path = safe_relative(entry.get("path"), f"{label}[{index}].path")
        if path in seen:
            fail(f"{label} contains duplicate path: {path}")
        seen.add(path)
        kind = entry.get("kind")
        if kind == "regular":
            if entry.get("target") is not None:
                fail(f"{label}[{index}] regular entry has an unexpected target")
        elif kind == "symlink":
            if not isinstance(entry.get("target"), str) or not entry["target"]:
                fail(f"{label}[{index}] symlink target is invalid")
        else:
            fail(f"{label}[{index}] has an unknown kind")
        require_hash(entry.get("sha256"), f"{label}[{index}].sha256")
        if not isinstance(entry.get("size"), int) or entry["size"] < 0:
            fail(f"{label}[{index}].size is invalid")
        entry["target"] = None if kind == "regular" else entry["target"]
        result.append(entry)
    return sorted(result, key=lambda entry: entry["path"])


def entry_map(entries: Iterable[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {str(entry["path"]): entry for entry in entries}


def inventory_digest(entries: Iterable[dict[str, Any]]) -> str:
    canonical = canonical_inventory(entries, "inventory digest input")
    encoded = json.dumps(canonical, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return sha256_bytes(encoded)


def subtree_entries(entries: Iterable[dict[str, Any]], prefix: str) -> list[dict[str, Any]]:
    prefix = prefix.rstrip("/") + "/"
    result: list[dict[str, Any]] = []
    for entry in entries:
        path = entry["path"]
        if isinstance(path, str) and path.startswith(prefix):
            item = dict(entry)
            item["path"] = path[len(prefix):]
            result.append(item)
    return canonical_inventory(result, f"{prefix}subtree inventory")


def validate_manifest(root: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]]]:
    manifest_path = root / "system.json"
    regular(manifest_path, "managed system manifest")
    raw = manifest_path.read_bytes()
    try:
        manifest = json.loads(raw)
    except (UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not parse managed system manifest: {exc}")
    if not isinstance(manifest, dict) or manifest.get("schema") != SYSTEM_SCHEMA:
        fail(f"managed system manifest does not use {SYSTEM_SCHEMA}")
    entries = manifest.get("files")
    if not isinstance(entries, list) or not entries:
        fail("managed system manifest has no files inventory")
    actual = inventory(root)
    if canonical_inventory(actual, "reconstructed inventory") != canonical_inventory(entries, "system.json files"):
        fail("managed system inventory does not match system.json")
    return manifest, raw, canonical_inventory(entries, "system.json files")


def package_file(root: Path, mapping: dict[str, dict[str, Any]], path: str, label: str) -> Path:
    safe_relative(path, f"{label} path")
    entry = mapping.get(path)
    if not isinstance(entry, dict) or entry.get("kind") != "regular":
        fail(f"{label} is not a regular inventory file")
    candidate = regular(root / path, label)
    if candidate.stat().st_size != entry.get("size"):
        fail(f"{label} size does not match inventory")
    if sha256_file(candidate, label) != require_hash(entry.get("sha256"), f"{label} inventory"):
        fail(f"{label} hash does not match inventory")
    return candidate


def validate_marker(root: Path, relative: str, backend_sha: str, label: str) -> None:
    marker = read_json(root / relative, label)
    library = marker.get("library")
    if not isinstance(library, dict) or library.get("path") != "lib64/libgfxstream_backend.dylib":
        fail(f"{label}.library.path is invalid")
    if require_hash(library.get("sha256"), f"{label}.library.sha256") != backend_sha:
        fail(f"{label}.library.sha256 does not match the GPU0045 backend")


def validate_gpu0045_base(
    root: Path,
    manifest: dict[str, Any],
    entries: list[dict[str, Any]],
) -> tuple[dict[str, Any], str, str, str, str]:
    require_string(manifest.get("release_id"), "base managed system.release_id")
    mapping = entry_map(entries)
    host_record = manifest.get("host_source_provenance")
    if not isinstance(host_record, dict) or host_record.get("path") != HOST_RELATIVE:
        fail("base package does not bind managed host provenance")
    host_path = package_file(root, mapping, HOST_RELATIVE, "base host provenance")
    host = read_json(host_path, "base host provenance")
    require_string(host.get("schema"), "base host provenance.schema", expected=HOST_SCHEMA)
    host_sha = sha256_file(host_path, "base host provenance")
    if host_sha != require_hash(host_record.get("sha256"), "base host provenance manifest hash"):
        fail("base host provenance hash drifted")

    backend_path = package_file(root, mapping, BACKEND_RELATIVE, "base gfxstream backend")
    backend_sha = sha256_file(backend_path, "base gfxstream backend")
    directory(root / PLATFORM_TOOLS_RELATIVE, "base platform-tools directory")
    if "platform_tools_rebind" in host:
        fail("base package already contains a platform-tools rebind layer")

    for relative, label in (
        (GPU0043_MARKER_RELATIVE, "GPU0043 model marker"),
        (GPU0043_SCOPE_RELATIVE, "GPU0043 model scope marker"),
    ):
        package_file(root, mapping, relative, label)
        validate_marker(root, relative, backend_sha, label)

    gpu0043 = host.get(GPU0043_LAYER_KEY)
    if not isinstance(gpu0043, dict):
        fail("base package has no GPU0043 host lineage")
    require_string(gpu0043.get("base_backend_path"), "base GPU0043 layer.base_backend_path", expected=BACKEND_RELATIVE)
    require_string(gpu0043.get("schema"), "base GPU0043 layer.schema", expected=GPU0043_LAYER_SCHEMA)
    require_string(gpu0043.get("derived_backend_path"), "base GPU0043 layer.derived_backend_path", expected=BACKEND_RELATIVE)
    # GPU0045 preserves the GPU0043 record as historical lineage.  Its
    # derived backend hash is the GPU0043 backend, not necessarily the later
    # GPU0045 backend currently in the package.  The current marker bindings
    # below establish which backend the package actually uses; keep the old
    # digest format-checked without rewriting or reinterpreting that history.
    require_hash(gpu0043.get("derived_backend_sha256"), "base GPU0043 layer.derived_backend_sha256")
    for key in ("guest_preserved", "host_gpu_required", "qa_only"):
        require_bool(gpu0043.get(key), f"base GPU0043 layer.{key}", True)
    for key in ("software_rendering_fallback", "runtime_verified", "installation_performed", "runtime_launch", "production_rollout_accepted"):
        require_bool(gpu0043.get(key), f"base GPU0043 layer.{key}", False)
    for relative, label in (
        (GPU0043_RECEIPT_RELATIVE, "GPU0043 candidate receipt"),
        (GPU0043_DELTA_RELATIVE, "GPU0043 candidate delta"),
    ):
        package_file(root, mapping, relative, label)

    gpu0045 = host.get(GPU0045_LAYER_KEY)
    if not isinstance(gpu0045, dict):
        fail("base package has no GPU0045 host lineage")
    require_string(gpu0045.get("base_backend_path"), "base GPU0045 layer.base_backend_path", expected=BACKEND_RELATIVE)
    require_string(gpu0045.get("schema"), "base GPU0045 layer.schema", expected=GPU0045_LAYER_SCHEMA)
    require_string(gpu0045.get("derived_backend_path"), "base GPU0045 layer.derived_backend_path", expected=BACKEND_RELATIVE)
    if require_hash(gpu0045.get("derived_backend_sha256"), "base GPU0045 layer.derived_backend_sha256") != backend_sha:
        fail("base GPU0045 layer backend hash differs from the package backend")
    for key in ("guest_preserved", "host_gpu_required", "qa_only"):
        require_bool(gpu0045.get(key), f"base GPU0045 layer.{key}", True)
    for key in ("software_rendering_fallback", "runtime_verified", "installation_performed", "runtime_launch", "production_rollout_accepted"):
        require_bool(gpu0045.get(key), f"base GPU0045 layer.{key}", False)
    for relative, label in (
        (GPU0045_RECEIPT_RELATIVE, "GPU0045 candidate receipt"),
        (GPU0045_DELTA_RELATIVE, "GPU0045 candidate delta"),
    ):
        package_file(root, mapping, relative, label)
    receipt_sha = sha256_file(root / GPU0045_RECEIPT_RELATIVE, "GPU0045 candidate receipt")
    if gpu0045.get("candidate_receipt_sha256") is not None and require_hash(
        gpu0045.get("candidate_receipt_sha256"), "base GPU0045 layer.candidate_receipt_sha256"
    ) != receipt_sha:
        fail("base GPU0045 layer candidate receipt hash drifted")

    guest_record = manifest.get("guest_source_provenance")
    if not isinstance(guest_record, dict) or guest_record.get("path") != GUEST_RELATIVE:
        fail("base package does not bind the managed guest provenance")
    guest_path = package_file(root, mapping, GUEST_RELATIVE, "base guest provenance")
    if sha256_file(guest_path, "base guest provenance") != require_hash(guest_record.get("sha256"), "base guest provenance manifest hash"):
        fail("base guest provenance hash drifted")
    guest = read_json(guest_path, "base guest provenance")
    images = guest.get("images")
    if not isinstance(images, dict) or not images:
        fail("base guest provenance has no image hash bindings")
    for role, record in images.items():
        if not isinstance(record, dict):
            fail(f"base guest image binding is not an object: {role}")
        relative = safe_relative(record.get("package_path"), f"base guest image {role}.package_path")
        path = package_file(root, mapping, relative, f"base guest image {role}")
        if sha256_file(path, f"base guest image {role}") != require_hash(record.get("sha256"), f"base guest image {role}.sha256"):
            fail(f"base guest image hash drifted: {role}")
    directory(root / IMAGE_RELATIVE, "base Android image")
    return host, host_sha, backend_sha, sha256_file(guest_path, "base guest provenance"), inventory_digest(subtree_entries(entries, PLATFORM_TOOLS_RELATIVE))


def platform_files(root: Path) -> list[str]:
    result: list[str] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in dirs:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if path.is_symlink():
                fail(f"platform-tools contains a symlinked directory: {relative}")
            if relative not in {"lib", "NOTICES"}:
                fail(f"platform-tools contains an unknown directory: {relative}")
        for name in files:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if path.is_symlink():
                fail(f"platform-tools contains a symlink: {relative}")
            regular(path, f"platform-tools file {relative}")
            result.append(relative)
    return sorted(result)


def validate_platform_tools(
    root: Path,
    build_receipt_path: Path,
    source_archive_path: Path,
) -> dict[str, Any]:
    directory(root, "platform-tools input")
    build_receipt_path = regular(build_receipt_path, "source ADB build receipt")
    source_archive_path = regular(source_archive_path, "corresponding source archive")
    files = platform_files(root)
    manifest_path = regular(root / "manifest.json", "platform-tools manifest")
    manifest = read_json(manifest_path, "platform-tools manifest")
    require_string(manifest.get("schema"), "platform-tools manifest.schema", expected=PLATFORM_TOOLS_SCHEMA)
    executable(root / "adb", "platform-tools adb")

    binary = manifest.get("binary")
    if not isinstance(binary, dict) or binary.get("path") != "adb":
        fail("platform-tools manifest binary.path must be adb")
    adb_sha = sha256_file(root / "adb", "platform-tools adb")
    if require_hash(binary.get("sha256"), "platform-tools manifest binary.sha256") != adb_sha:
        fail("platform-tools manifest ADB hash does not match the input")

    closure = manifest.get("closure")
    if not isinstance(closure, dict):
        fail("platform-tools manifest has no closure object")
    closure_path = regular(root / "closure-report.json", "platform-tools closure report")
    if read_json(closure_path, "platform-tools closure report") != closure:
        fail("platform-tools closure report does not match its manifest")
    require_string(closure.get("layout"), "platform-tools closure.layout", expected="platform-tools-root-adb")
    require_string(closure.get("root_binary"), "platform-tools closure.root_binary", expected="adb")
    for key in ("bad_load_names", "bad_rpaths", "unresolved_edges", "unreachable_dylibs", "symlinks"):
        if closure.get(key) != []:
            fail(f"platform-tools closure.{key} is not empty")

    load_changes = manifest.get("load_name_changes")
    if not isinstance(load_changes, list):
        fail("platform-tools manifest load_name_changes is not a list")
    try:
        load_changes_value = json.loads((root / "load-name-changes.json").read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read platform-tools load-name-changes report: {exc}")
    if load_changes_value != load_changes:
        fail("platform-tools load-name-changes report does not match its manifest")
    rpath_changes = manifest.get("rpath_changes")
    if not isinstance(rpath_changes, list):
        fail("platform-tools manifest rpath_changes is not a list")
    try:
        rpath_value = json.loads((root / "rpath-changes.json").read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read platform-tools rpath-changes report: {exc}")
    if rpath_value != rpath_changes:
        fail("platform-tools rpath-changes report does not match its manifest")
    if closure.get("rpath_changes") != rpath_changes:
        fail("platform-tools closure rpath_changes does not match its manifest")

    dylibs = manifest.get("dylibs")
    if not isinstance(dylibs, list) or not all(isinstance(item, dict) for item in dylibs):
        fail("platform-tools manifest dylibs is malformed")
    dylib_paths: list[str] = []
    for index, item in enumerate(dylibs):
        relative = safe_relative(item.get("path"), f"platform-tools manifest dylibs[{index}].path")
        if not relative.startswith("lib/") or relative in dylib_paths:
            fail(f"platform-tools manifest dylibs[{index}].path is invalid")
        dylib_paths.append(relative)
        path = regular(root / relative, f"platform-tools dylib {relative}")
        if sha256_file(path, f"platform-tools dylib {relative}") != require_hash(item.get("sha256"), f"platform-tools dylibs[{index}].sha256"):
            fail(f"platform-tools dylib hash does not match the manifest: {relative}")
    if closure.get("dylibs") != len(dylib_paths):
        fail("platform-tools closure dylib count does not match the manifest")

    source = manifest.get("corresponding_source")
    if not isinstance(source, dict):
        fail("platform-tools manifest has no corresponding_source record")
    archive_name = require_string(source.get("archive"), "platform-tools corresponding_source.archive")
    archive_sha = require_hash(source.get("sha256"), "platform-tools corresponding_source.sha256")
    if source_archive_path.name != archive_name:
        fail(f"corresponding source archive name differs from manifest: {source_archive_path.name!r}")
    if sha256_file(source_archive_path, "corresponding source archive") != archive_sha:
        fail("corresponding source archive hash does not match the platform-tools manifest")

    recipe = manifest.get("corresponding_build_recipe")
    if not isinstance(recipe, dict):
        fail("platform-tools manifest has no corresponding_build_recipe record")
    recipe_relative = safe_relative(recipe.get("path"), "platform-tools corresponding_build_recipe.path")
    if not recipe_relative.startswith("NOTICES/"):
        fail("platform-tools corresponding_build_recipe.path must be under NOTICES")
    recipe_path = regular(root / recipe_relative, "platform-tools build recipe")
    recipe_sha = sha256_file(recipe_path, "platform-tools build recipe")
    if recipe_sha != require_hash(recipe.get("sha256"), "platform-tools corresponding_build_recipe.sha256"):
        fail("platform-tools build recipe hash does not match its manifest")

    notice_files = [
        relative
        for relative in files
        if relative.startswith(SOURCE_NOTICE_PREFIX) and relative.endswith((".md", ".sha256"))
    ]
    if not notice_files:
        fail("platform-tools source notices are missing")
    notice_hash_rows = []
    has_markdown_notice = False
    for relative in notice_files:
        try:
            text = (root / relative).read_text(encoding="utf-8")
        except (OSError, UnicodeError) as exc:
            fail(f"could not read platform-tools source notice {relative}: {exc}")
        if relative.endswith(".sha256"):
            notice_hash_rows.append(text)
        elif relative.endswith(".md"):
            has_markdown_notice = True
        if archive_name not in text or archive_sha not in text:
            fail(f"platform-tools source notice does not bind the corresponding archive: {relative}")
    if not has_markdown_notice or not notice_hash_rows:
        fail("platform-tools source notices must include both a readable .md notice and a .sha256 row")
    if not any(archive_sha in text and archive_name in text for text in notice_hash_rows):
        fail("platform-tools source hash notice does not bind the corresponding archive")

    allowed = {
        "adb",
        "manifest.json",
        "closure-report.json",
        "load-name-changes.json",
        "rpath-changes.json",
        *dylib_paths,
        recipe_relative,
        *notice_files,
    }
    unknown = sorted(set(files) - allowed)
    if unknown:
        fail(f"platform-tools contains unknown files: {unknown[:5]}")
    if set(dylib_paths) != {relative for relative in files if relative.startswith("lib/")}:
        fail("platform-tools lib directory does not match the manifest dylib set")

    build_receipt = read_json(build_receipt_path, "source ADB build receipt")
    if build_receipt.get("schema") != 1:
        fail("source ADB build receipt schema is unsupported")
    if build_receipt.get("status") != "PASSED":
        fail("source ADB build receipt is not PASSED")
    if build_receipt.get("full_source_archive_rebuild") is not True:
        fail("source ADB build receipt does not record a full source archive rebuild")
    if build_receipt.get("fresh_path_not_filesystem_cache_flush") is not True:
        fail("source ADB build receipt does not record a fresh-path rebuild")
    if build_receipt.get("port_5037_untouched") is not True:
        fail("source ADB build receipt does not record the protected default ADB port")
    if require_hash(build_receipt.get("adb_sha256"), "source ADB build receipt.adb_sha256") != adb_sha:
        fail("source ADB build receipt ADB hash does not match the platform-tools manifest")
    if require_hash(build_receipt.get("manifest_sha256"), "source ADB build receipt.manifest_sha256") != sha256_file(manifest_path, "platform-tools manifest"):
        fail("source ADB build receipt manifest hash does not match the platform-tools manifest")
    if require_hash(build_receipt.get("recipe_sha256"), "source ADB build receipt.recipe_sha256") != recipe_sha:
        fail("source ADB build receipt recipe hash does not match the platform-tools manifest")
    if build_receipt.get("runtime_dylibs") != len(dylib_paths):
        fail("source ADB build receipt runtime dylib count does not match the platform-tools closure")

    platform_entries = inventory(root, skip_system_json=False)
    return {
        "manifest": manifest,
        "manifest_sha256": sha256_file(manifest_path, "platform-tools manifest"),
        "closure_sha256": sha256_file(closure_path, "platform-tools closure report"),
        "adb_sha256": adb_sha,
        "recipe_path": recipe_relative,
        "recipe_sha256": recipe_sha,
        "source_archive": {
            "path": str(source_archive_path),
            "name": archive_name,
            "sha256": archive_sha,
        },
        "build_receipt": build_receipt,
        "build_receipt_sha256": sha256_file(build_receipt_path, "source ADB build receipt"),
        "inventory": platform_entries,
        "inventory_sha256": inventory_digest(platform_entries),
    }


def apfs_clone(base: Path, staging: Path) -> None:
    if os.path.lexists(staging):
        fail(f"staging path already exists: {staging}")
    reject_symlink_ancestors(staging, "platform-tools rebind staging output")
    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    result = subprocess.run(
        ["/bin/cp", "-cR", str(base), str(staging)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode != 0:
        fail(f"APFS copy-on-write clone failed: {(result.stderr or result.stdout).strip()}")
    directory(staging, "platform-tools rebind APFS clone")


def copy_platform_tools(source: Path, destination: Path) -> None:
    if os.path.lexists(destination):
        shutil.rmtree(destination)
    try:
        shutil.copytree(source, destination, symlinks=False, copy_function=shutil.copy2)
    except OSError as exc:
        fail(f"could not copy the complete platform-tools directory: {exc}")


def changed_subtree_paths(old_entries: list[dict[str, Any]], new_entries: list[dict[str, Any]]) -> list[str]:
    old_map = entry_map(old_entries)
    new_map = entry_map(new_entries)
    return sorted({path for path in set(old_map) | set(new_map) if old_map.get(path) != new_map.get(path)})


def validate_output_preservation(
    base_entries: list[dict[str, Any]],
    candidate_entries: list[dict[str, Any]],
) -> None:
    base_map = entry_map(base_entries)
    candidate_map = entry_map(candidate_entries)
    allowed_prefix = PLATFORM_TOOLS_RELATIVE + "/"
    allowed = {HOST_RELATIVE, REBIND_RECEIPT_RELATIVE, REBIND_DELTA_RELATIVE, "system.json"}
    for path, entry in base_map.items():
        if path.startswith(allowed_prefix) or path in allowed:
            continue
        if candidate_map.get(path) != entry:
            fail(f"rebind changed preserved package entry: {path}")
    for path in set(candidate_map) - set(base_map):
        if path.startswith(allowed_prefix) or path in {REBIND_RECEIPT_RELATIVE, REBIND_DELTA_RELATIVE}:
            continue
        fail(f"rebind added an unreviewed package entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = absolute(args.base_system, "GPU0045 base package")
    platform_tools = absolute(args.platform_tools, "current platform-tools package")
    build_receipt_path = absolute(args.build_receipt, "source ADB build receipt")
    source_archive_path = absolute(args.source_archive, "corresponding source archive")
    output = absolute(args.output, "platform-tools rebind output")
    if not args.release_id.startswith("gpu0045-") or len(args.release_id) > 256:
        fail("release_id must use the gpu0045- prefix and be no longer than 256 characters")
    directory(base, "GPU0045 base package")
    directory(platform_tools, "current platform-tools package")
    reject_symlink_ancestors(base, "GPU0045 base package")
    reject_symlink_ancestors(platform_tools, "current platform-tools package")
    reject_symlink_ancestors(build_receipt_path, "source ADB build receipt")
    reject_symlink_ancestors(source_archive_path, "corresponding source archive")
    reject_symlink_ancestors(output, "platform-tools rebind output")
    if output == base or base in output.parents or output in base.parents or os.path.lexists(output):
        fail("rebind output must be a new package outside the base")

    manifest, manifest_bytes, base_entries = validate_manifest(base)
    base_host, base_host_sha, base_backend_sha, base_guest_sha, old_platform_inventory_sha = validate_gpu0045_base(base, manifest, base_entries)
    platform = validate_platform_tools(platform_tools, build_receipt_path, source_archive_path)
    old_platform_entries = subtree_entries(base_entries, PLATFORM_TOOLS_RELATIVE)
    old_platform_map = entry_map(old_platform_entries)
    old_adb_entry = old_platform_map.get("adb")
    if not isinstance(old_adb_entry, dict) or old_adb_entry.get("kind") != "regular":
        fail("GPU0045 base package has no regular platform-tools/adb")
    executable(base / PLATFORM_TOOLS_RELATIVE / "adb", "GPU0045 base platform-tools adb")
    new_platform_entries = canonical_inventory(platform["inventory"], "new platform-tools inventory")
    changed_platform = changed_subtree_paths(old_platform_entries, new_platform_entries)
    if not changed_platform:
        fail("new platform-tools package is byte-identical to the GPU0045 base")

    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    published = False
    try:
        apfs_clone(base, staging)
        if canonical_inventory(inventory(staging), "cloned inventory") != canonical_inventory(base_entries, "base inventory"):
            fail("APFS clone changed the base inventory before replacement")
        copy_platform_tools(platform_tools, staging / PLATFORM_TOOLS_RELATIVE)
        candidate_platform_entries = canonical_inventory(
            inventory(staging / PLATFORM_TOOLS_RELATIVE, skip_system_json=False),
            "candidate platform-tools inventory",
        )
        if candidate_platform_entries != new_platform_entries:
            fail("candidate platform-tools inventory differs from the validated input")

        rebind_receipt = {
            "schema": RECEIPT_SCHEMA,
            "status": "candidate_only_not_installed",
            "release_id": args.release_id,
            "base_system": {
                "path": str(base),
                "release_id": manifest.get("release_id"),
                "manifest_sha256": sha256_bytes(manifest_bytes),
                "host_provenance_path": HOST_RELATIVE,
                "host_provenance_sha256": base_host_sha,
                "guest_provenance_path": GUEST_RELATIVE,
                "guest_provenance_sha256": base_guest_sha,
                "backend_path": BACKEND_RELATIVE,
                "backend_sha256": base_backend_sha,
                "platform_tools_inventory_sha256": old_platform_inventory_sha,
                "adb_sha256": old_adb_entry["sha256"],
            },
            "candidate_platform_tools": {
                "path": PLATFORM_TOOLS_RELATIVE,
                "inventory_sha256": platform["inventory_sha256"],
                "manifest_path": f"{PLATFORM_TOOLS_RELATIVE}/manifest.json",
                "manifest_sha256": platform["manifest_sha256"],
                "closure_path": f"{PLATFORM_TOOLS_RELATIVE}/closure-report.json",
                "closure_sha256": platform["closure_sha256"],
                "adb_path": f"{PLATFORM_TOOLS_RELATIVE}/adb",
                "adb_sha256": platform["adb_sha256"],
                "source_archive": platform["source_archive"],
                "build_recipe_path": f"{PLATFORM_TOOLS_RELATIVE}/{platform['recipe_path']}",
                "build_recipe_sha256": platform["recipe_sha256"],
                "build_receipt_path": str(build_receipt_path),
                "build_receipt_sha256": platform["build_receipt_sha256"],
            },
            "static_build_receipt": platform["build_receipt"],
            "changed_platform_tools_paths": changed_platform,
            "policy": {
                "canonical_package_mutated": False,
                "guest_preserved": True,
                "gpu0043_lineage_preserved": True,
                "gpu0045_lineage_preserved": True,
                "backend_preserved": True,
                "images_preserved": True,
                "vm_started": False,
                "adb_used": False,
                "gui_used": False,
                "production_rollout_accepted": False,
            },
        }
        rebind_receipt_path = staging / REBIND_RECEIPT_RELATIVE
        write_json(rebind_receipt_path, rebind_receipt, create_only=True)
        rebind_receipt_sha = sha256_file(rebind_receipt_path, "platform-tools rebind receipt")

        candidate_host = copy.deepcopy(base_host)
        candidate_host["platform_tools_rebind"] = {
            "schema": REBINDS_SCHEMA,
            "release_id": args.release_id,
            "base_release_id": manifest.get("release_id"),
            "base_manifest_sha256": sha256_bytes(manifest_bytes),
            "base_host_provenance_sha256": base_host_sha,
            "base_platform_tools_inventory_sha256": old_platform_inventory_sha,
            "base_adb_sha256": rebind_receipt["base_system"]["adb_sha256"],
            "candidate_platform_tools_inventory_sha256": platform["inventory_sha256"],
            "candidate_adb_sha256": platform["adb_sha256"],
            "candidate_manifest_sha256": platform["manifest_sha256"],
            "candidate_closure_sha256": platform["closure_sha256"],
            "candidate_source_archive": platform["source_archive"],
            "candidate_build_recipe_path": f"{PLATFORM_TOOLS_RELATIVE}/{platform['recipe_path']}",
            "candidate_build_recipe_sha256": platform["recipe_sha256"],
            "candidate_build_receipt_sha256": platform["build_receipt_sha256"],
            "candidate_receipt_path": REBIND_RECEIPT_RELATIVE,
            "candidate_receipt_sha256": rebind_receipt_sha,
            "delta_provenance_path": REBIND_DELTA_RELATIVE,
            "guest_preserved": True,
            "gpu0043_lineage_preserved": True,
            "gpu0045_lineage_preserved": True,
            "backend_preserved": True,
            "images_preserved": True,
            "production_rollout_accepted": False,
        }
        host_path = staging / HOST_RELATIVE
        write_json(host_path, candidate_host)
        candidate_host_sha = sha256_file(host_path, "candidate host provenance")

        delta = {
            "schema": DELTA_SCHEMA,
            "status": "candidate_only_not_installed",
            "release_id": args.release_id,
            "base_system": {
                "path": str(base),
                "manifest_sha256": sha256_bytes(manifest_bytes),
                "host_provenance_sha256": base_host_sha,
                "platform_tools_inventory_sha256": old_platform_inventory_sha,
                "adb_sha256": rebind_receipt["base_system"]["adb_sha256"],
                "backend_sha256": base_backend_sha,
                "guest_provenance_sha256": base_guest_sha,
            },
            "candidate_system": {
                "path": str(output),
                "host_provenance_path": HOST_RELATIVE,
                "host_provenance_sha256": candidate_host_sha,
                "platform_tools_inventory_sha256": platform["inventory_sha256"],
                "adb_sha256": platform["adb_sha256"],
                "backend_sha256": sha256_file(staging / BACKEND_RELATIVE, "candidate backend"),
                "guest_provenance_sha256": sha256_file(staging / GUEST_RELATIVE, "candidate guest provenance"),
            },
            "platform_tools": {
                "changed_paths": [f"{PLATFORM_TOOLS_RELATIVE}/{relative}" for relative in changed_platform],
                "old_inventory_sha256": old_platform_inventory_sha,
                "new_inventory_sha256": platform["inventory_sha256"],
                "old_adb_sha256": rebind_receipt["base_system"]["adb_sha256"],
                "new_adb_sha256": platform["adb_sha256"],
                "new_manifest_sha256": platform["manifest_sha256"],
                "new_closure_sha256": platform["closure_sha256"],
                "source_archive": platform["source_archive"],
                "build_recipe_path": f"{PLATFORM_TOOLS_RELATIVE}/{platform['recipe_path']}",
                "build_recipe_sha256": platform["recipe_sha256"],
                "build_receipt_sha256": platform["build_receipt_sha256"],
            },
            "changed_paths": sorted(
                [
                    *[f"{PLATFORM_TOOLS_RELATIVE}/{relative}" for relative in changed_platform],
                    HOST_RELATIVE,
                    REBIND_RECEIPT_RELATIVE,
                    REBIND_DELTA_RELATIVE,
                    "system.json",
                ]
            ),
            "policy": {
                "canonical_package_mutated": False,
                "non_platform_tools_preserved": True,
                "gpu0043_lineage_preserved": True,
                "gpu0045_lineage_preserved": True,
                "guest_preserved": True,
                "backend_preserved": True,
                "images_preserved": True,
                "vm_started": False,
                "adb_used": False,
                "gui_used": False,
                "production_rollout_accepted": False,
            },
        }
        delta_path = staging / REBIND_DELTA_RELATIVE
        write_json(delta_path, delta, create_only=True)

        if sha256_file(staging / BACKEND_RELATIVE, "candidate backend") != base_backend_sha:
            fail("rebind changed the GPU backend")
        if sha256_file(staging / GUEST_RELATIVE, "candidate guest provenance") != base_guest_sha:
            fail("rebind changed guest provenance")
        candidate_entries = inventory(staging)
        validate_output_preservation(base_entries, candidate_entries)

        final_manifest = copy.deepcopy(manifest)
        final_manifest["release_id"] = args.release_id
        final_manifest["host_source_provenance"] = {
            "path": HOST_RELATIVE,
            "sha256": candidate_host_sha,
        }
        final_manifest["files"] = candidate_entries
        write_json(staging / "system.json", final_manifest)
        if canonical_inventory(inventory(staging), "final inventory") != canonical_inventory(candidate_entries, "candidate inventory"):
            fail("rebind final inventory changed while writing system.json")
        # The delta is the only record that carries the post-write host hash;
        # keeping the manifest hash out of it avoids a receipt/host/delta
        # circular dependency.  The final system manifest binds the delta by
        # its ordinary inventory row above.
        if os.path.lexists(output):
            fail(f"rebind output appeared during staging; refusing to replace it: {output}")
        os.replace(staging, output)
        staging = output
        published = True
        return {
            "status": "staged_candidate_only_not_installed",
            "package": str(output),
            "release_id": args.release_id,
            "manifest": str(output / "system.json"),
            "manifest_sha256": sha256_file(output / "system.json", "candidate system manifest"),
            "host_provenance": str(output / HOST_RELATIVE),
            "host_provenance_sha256": sha256_file(output / HOST_RELATIVE, "candidate host provenance"),
            "rebind_receipt": str(output / REBIND_RECEIPT_RELATIVE),
            "rebind_delta": str(output / REBIND_DELTA_RELATIVE),
            "old_adb_sha256": rebind_receipt["base_system"]["adb_sha256"],
            "new_adb_sha256": platform["adb_sha256"],
            "new_platform_tools_manifest_sha256": platform["manifest_sha256"],
            "new_platform_tools_closure_sha256": platform["closure_sha256"],
            "new_source_archive_sha256": platform["source_archive"]["sha256"],
            "new_build_recipe_sha256": platform["recipe_sha256"],
            "new_build_receipt_sha256": platform["build_receipt_sha256"],
            "old_platform_tools_inventory_sha256": old_platform_inventory_sha,
            "new_platform_tools_inventory_sha256": platform["inventory_sha256"],
            "canonical_package_mutated": False,
            "guest_preserved": True,
            "gpu0043_lineage_preserved": True,
            "gpu0045_lineage_preserved": True,
            "vm_started": False,
            "adb_used": False,
            "gui_used": False,
        }
    finally:
        if not published and os.path.lexists(staging):
            shutil.rmtree(staging)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", required=True, type=Path)
    parser.add_argument("--platform-tools", required=True, type=Path)
    parser.add_argument("--build-receipt", required=True, type=Path)
    parser.add_argument("--source-archive", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--release-id", required=True)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    try:
        args = parse_args(sys.argv[1:] if argv is None else argv)
        print(json.dumps(derive(args), indent=2, sort_keys=True))
        return 0
    except RebindError as exc:
        print(f"rebind-managed-platform-tools.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
