#!/usr/bin/env python3
"""Finalize a previously built Linux guest without reusing stale provenance.

The normal AOSP builder writes its provenance after ``emu_img_zip``.  An
incremental build that invokes ``m`` directly can therefore produce valid
images while leaving the metadata from the previous source tree in
``PRODUCT_OUT``.  This command repairs that boundary in a new, immutable run
directory:

* copy a previously frozen source staging tree;
* validate and apply the exact source-delta archive under a private run lock;
* run the existing ``build-android-guest.sh`` pipeline (which owns all
  metadata generation and resource validators); and
* copy and hash the selected guest files into a fresh export directory.

It never edits a published export.  The AOSP product output is the builder's
existing working output and is updated only by the reviewed builder invoked by
this command.  A failed run leaves its log and receipt for diagnosis and does
not claim an export.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tarfile
import time
import uuid
from pathlib import Path, PurePosixPath
from typing import Any, Iterable


SCHEMA = "meomeoplayer.home0920.remote-finalization.v1"
SOURCE_DELTA_SCHEMA = "meomeoplayer.home0920.remote-source-delta.v1"
INVENTORY_SCHEMA = "meomeoplayer.selected-guest-remote-inventory.v1"
PRODUCT_REL = Path("out/target/product/emu64a")
OLD_RUN_MARKERS = ("adcdda1b-4c14-4765-8d7e-56dbb39c7871",)

# This is the existing selected export contract.  Keep it explicit: silently
# walking PRODUCT_OUT would export unrelated build outputs and make the
# package boundary depend on cache contents.
SELECTED_FILES = (
    "data/empty_data_disk",
    "data/local.prop",
    "data/misc/GoldfishSkinConfig",
    "data/misc/emulator/config/radioconfig.xml",
    "data/misc/emulator/version.txt",
    "data/misc/modem_simulator/etc/modem_simulator/files/numeric_operator.xml",
    "data/misc/modem_simulator/iccprofile_for_carrierapitests.xml",
    "data/misc/modem_simulator/iccprofile_for_sim0.xml",
    "data/misc/modem_simulator/iccprofile_for_sim_tel_alaska.xml",
    "data/nativetest64/librenderengine_test/librenderengine_test",
    "emulator/arm64-v8a/NOTICE.txt",
    "emulator/arm64-v8a/VerifiedBootParams.textproto",
    "emulator/arm64-v8a/advancedFeatures.ini",
    "emulator/arm64-v8a/build.prop",
    "emulator/arm64-v8a/encryptionkey.img",
    "emulator/arm64-v8a/kernel-ranchu",
    "emulator/arm64-v8a/kernel_cmdline.txt",
    "emulator/arm64-v8a/ramdisk.img",
    "emulator/arm64-v8a/source.properties",
    "emulator/arm64-v8a/system.img",
    "emulator/arm64-v8a/vendor.img",
    "meomeoplayer-app-resources.json",
    "meomeoplayer-artifacts.sha256",
    "meomeoplayer-emulator-inputs.sha256",
    "meomeoplayer-gfxstream-bind-sync-patch.json",
    "meomeoplayer-manifest.lock.xml",
    "meomeoplayer-provenance.txt",
    "meomeoplayer-quickstep-hidden-navigation-patch.json",
    "meomeoplayer-safety-center-patch.json",
    "meomeoplayer-source.sha256",
    "meomeoplayer-systemui-compact-qs-patch.json",
    "meomeoplayer-wallpaper-resources.json",
    "userdata.img",
)

# The status-bar battery patch is optional for historical exports, but it is
# a typed source contract when the current builder emits its records.  Keep
# the receipt outside the legacy tuple so old 33-file exports remain
# reproducible and current exports can add it only as a coherent group.
SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-systemui-statusbar-battery-patch.json"
)
SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.android16-systemui-statusbar-battery-patch.v1"
)
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PATHS = {
    "systemui-statusbar-battery-patch": (
        "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp.patch"
    ),
    "systemui-statusbar-battery-patch-script": (
        "GuestOS/systemui/apply-statusbar-battery-patch.py"
    ),
    "systemui-statusbar-battery-patch-report": (
        ".meomeoplayer-systemui-statusbar-battery-patch.json"
    ),
    "systemui-statusbar-battery-patch-report-export": (
        SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME
    ),
}
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES = frozenset(
    SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PATHS
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-systemui-compact-notification-width-patch.json"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.android16-systemui-compact-notification-width-patch.v1"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PATHS = {
    "systemui-compact-notification-width-patch": (
        "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-width.patch"
    ),
    "systemui-compact-notification-width-patch-script": (
        "GuestOS/systemui/apply-compact-notification-width-patch.py"
    ),
    "systemui-compact-notification-width-patch-report": (
        ".meomeoplayer-systemui-compact-notification-width-patch.json"
    ),
    "systemui-compact-notification-width-patch-report-export": (
        SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME
    ),
}
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES = frozenset(
    SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PATHS
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-systemui-compact-notification-scroll-patch.json"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.android16-systemui-compact-notification-scroll-patch.v1"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PATHS = {
    "systemui-compact-notification-scroll-patch": (
        "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-scroll.patch"
    ),
    "systemui-compact-notification-scroll-patch-script": (
        "GuestOS/systemui/apply-compact-notification-scroll-patch.py"
    ),
    "systemui-compact-notification-scroll-patch-report": (
        ".meomeoplayer-systemui-compact-notification-scroll-patch.json"
    ),
    "systemui-compact-notification-scroll-patch-report-export": (
        SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME
    ),
}
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES = frozenset(
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PATHS
)
# Optional current-build receipt for the high-font-scale Volume Panel fix.
# Legacy exports without this group remain valid; current exports that emit it
# carry all three source/inventory roles and the copied receipt together.
SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME = "meomeoplayer-volume-panel-patch.json"
SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA = "meomeoplayer.volume-panel-accessibility-patch.v1"
SYSTEMUI_VOLUME_PANEL_SOURCE_PATHS = {
    "volume-panel-patch-script": "GuestOS/systemui/patch-volume-panel.py",
    "volume-panel-patch-report": ".meomeoplayer-volume-panel-patch.json",
    "volume-panel-patch-report-export": SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
}
SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES = frozenset(SYSTEMUI_VOLUME_PANEL_SOURCE_PATHS)
PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME = "meomeoplayer-permission-dialog-patch.json"
PERMISSION_DIALOG_PATCH_RECEIPT_SCHEMA = "meomeoplayer-guest-permission-dialog-patch.v1"
PERMISSION_DIALOG_MODULE_REVISION = "e86c3ce11c473fe33c644296363a9d72069f40a3"
PERMISSION_DIALOG_STYLES_BASE_SHA256 = "67017998a6f87b2053998b445c04302d2d8b3b667bfdcbdc14c6282a5f67b84a"
PERMISSION_DIALOG_STYLES_PATCHED_SHA256 = "89ca0d8a7d20d795a8b7cab515f46542a89e87f6c2c8b409aa0b0eb05a01050c"
PERMISSION_DIALOG_SOURCE_PATHS = {
    "permission-dialog-patch-script": "Scripts/patch-guest-permission-dialog.py",
    "permission-dialog-patch-report": ".meomeoplayer-permission-dialog-patch.json",
    "permission-dialog-patch-report-export": PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
    "permission-dialog-styles": "packages/modules/Permission/PermissionController/res/values-v36/styles.xml",
}
PERMISSION_DIALOG_SOURCE_ROLES = frozenset(PERMISSION_DIALOG_SOURCE_PATHS)

# The gfxstream process-name metadata receipt is emitted by the reviewed
# GuestOS helper.  Unlike the older optional UI receipts, its JSON contents
# are part of the engine/guest process-metadata boundary and therefore need a
# strict validation here rather than a schema-only check.
GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-gfxstream-process-metadata-patch.json"
)
GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.gfxstream-process-metadata-patch.v1"
)
GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE = (
    "GuestOS/patches/new0010-gfxstream-process-metadata.patch"
)
GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/patches/apply-gfxstream-process-metadata-patch.py"
)
GFXSTREAM_PROCESS_METADATA_REPORT_RELATIVE = (
    ".meomeoplayer-gfxstream-process-metadata-patch.json"
)
GFXSTREAM_PROCESS_METADATA_PATCH_SHA256 = (
    "6221778acbcc3301e1a0b27e4f51ab7504af2dcb8243d2a6d9ce72674bd2b87d"
)
GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256 = (
    "dbbfca4cee8015715cbce946051fc4e7c02444a725592d86bc0af827dc2586a6"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_PROJECT = "hardware/google/gfxstream"
GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION = (
    "7e9d595b097b23f5fa5c114088245c819e29a9af"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_FILE = (
    "hardware/google/gfxstream/guest/OpenglSystemCommon/HostConnection.cpp"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_BEFORE_SHA256 = (
    "63f95b3cc56085a35dc1736639dc7aacd7dda2c76d29d727e84a90e941eb08b3"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256 = (
    "6c849f26d9f20fc1e96af44a0b289a0b6d3450b77012c3d3681685e01acbdb07"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_PATHS = {
    "gfxstream-process-metadata-patch": GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE,
    "gfxstream-process-metadata-patch-script": GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_RELATIVE,
    "gfxstream-process-metadata-report": GFXSTREAM_PROCESS_METADATA_REPORT_RELATIVE,
    "gfxstream-process-metadata-report-export": GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
}
GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES = frozenset(
    GFXSTREAM_PROCESS_METADATA_SOURCE_PATHS
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-renderengine-context-priority-cache-patch.json"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.renderengine-context-priority-cache-patch.v1"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE = (
    "GuestOS/patches/new0011-renderengine-context-priority-cache.patch"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/patches/apply-renderengine-context-priority-cache-patch.py"
)
RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_RELATIVE = (
    "GuestOS/patches/new0011-renderengine-context-priority-cache.provenance.json"
)
RENDERENGINE_CONTEXT_PRIORITY_REPORT_RELATIVE = (
    ".meomeoplayer-renderengine-context-priority-cache-patch.json"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256 = (
    "a4838ea0deae0dc4ec2a6292aa8c6e45491d35b32606edf811447038f0bca333"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256 = (
    "d42f3713d6a6b415e1674191a09f797250d686414a5e08c83115e9d4658fa833"
)
RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256 = (
    "fbba8da5c69f750051560aeb0b2159fe2f54ed07af913e49f713ab63d074f627"
)
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PROJECT = "frameworks/native"
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION = (
    "fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103"
)
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES = [
    {
        "path": "frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.h",
        "before_sha256": "b4c335b8f17092a4f0b0265908bb9fe5677556b7853e062e5ff912b867c63d65",
        "after_sha256": "4ffe7593bbd411ebaaad5583fdab85a519c94e5f3e72f93ad7b59a713a4673e2",
    },
    {
        "path": "frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.cpp",
        "before_sha256": "f606f08d3236284161e9985a19e7b2dbc3f7b0b01e2ea48beb9658dad90666c3",
        "after_sha256": "bb43c08e415662cfbef899c5f0e71fbf4826dca021527d604b91b8e9296e2f56",
    },
    {
        "path": "frameworks/native/libs/renderengine/tests/RenderEngineThreadedTest.cpp",
        "before_sha256": "ee158e40ba813e7564b1182bcac7efed5675424f2f135ff265f5fbadf2ec9302",
        "after_sha256": "7ce28d720e5dd165db01eca082dd6fef738469143dc53fe33300442b4bb027ae",
    },
]
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PATHS = {
    "renderengine-context-priority-patch": RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE,
    "renderengine-context-priority-patch-script": RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_RELATIVE,
    "renderengine-context-priority-provenance": RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_RELATIVE,
    "renderengine-context-priority-report": RENDERENGINE_CONTEXT_PRIORITY_REPORT_RELATIVE,
    "renderengine-context-priority-report-export": RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
}
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES = frozenset(
    RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PATHS
)
RENDERENGINE_CONTEXT_PRIORITY_DESIGN = {
    "leaf_query": "RenderEngineThreaded::threadMain queries the leaf EGL priority once after factory creation",
    "publication": "mContextPriority is stored before mIsInitialized is released",
    "getter": "getContextPriority waits for initialization then reads the immutable cache without queueing",
    "queue_fence": "RenderEngineThreadedTest uses the existing synchronous dump() queue barrier after primeCache and cleanup",
    "java_async": False,
    "shader_disable": False,
    "timeout_change": False,
}

GFXSTREAM_PROCESS_METADATA_RECEIPT_METADATA = {
    "key": "process_name",
    "source": "gfxstream::guest::getProcessName()",
    "max_utf8_bytes": 255,
    "rejects": ["empty", "NUL", "invalid UTF-8", "overlong UTF-8", "surrogates"],
    "packet_order": "after_rcSetPuid_before_first_GL_string_query",
    "puid_zero_remains_failure_sentinel": True,
    "vulkan_device_name_override": False,
}

# The remote delta receipt uses AOSP paths, while the archive carries the
# separately-owned source paths.  Refuse any other mapping rather than
# allowing an archive to write an arbitrary source file.
SOURCE_DELTA_MAP = {
    "device/meomeo/meomeo_arm64/MeoMeoHome/AndroidManifest.xml": "GuestTools/MeoMeoHome/AndroidManifest.xml",
    "device/meomeo/meomeo_arm64/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java": "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java",
}
SOURCE_ARCHIVE_ROOT = "home0920"


class FinalizationError(RuntimeError):
    """A source, build, metadata, or export invariant failed."""


def fail(message: str) -> None:
    raise FinalizationError(message)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(8 * 1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def regular_file(path: Path, label: str) -> Path:
    if path.is_symlink():
        fail(f"{label} is a symlink: {path}")
    if not path.is_file():
        fail(f"{label} is not a regular file: {path}")
    return path


def directory(path: Path, label: str) -> Path:
    if path.is_symlink():
        fail(f"{label} is a symlink: {path}")
    if not path.is_dir():
        fail(f"{label} is not a directory: {path}")
    return path


def reject_symlinks(root: Path, label: str) -> None:
    directory(root, label)
    for item in root.rglob("*"):
        if item.is_symlink():
            fail(f"{label} contains a symlink: {item}")
        if not item.is_dir() and not item.is_file():
            fail(f"{label} contains a special file: {item}")


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def canonical_digest(value: Any) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def load_json(path: Path, label: str) -> dict[str, Any]:
    regular_file(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"could not read {label}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} is not a JSON object")
    return value


def normalized_archive_name(name: str) -> str:
    candidate = PurePosixPath(name)
    if candidate.is_absolute() or ".." in candidate.parts:
        fail(f"source archive contains an unsafe path: {name!r}")
    normalized = candidate.as_posix()
    if normalized == ".":
        return ""
    return normalized


def normalized_delta_member_name(name: str) -> str:
    """Normalize the recorded tar layout without accepting arbitrary prefixes."""
    normalized = normalized_archive_name(name)
    prefix = f"{SOURCE_ARCHIVE_ROOT}/"
    if normalized == SOURCE_ARCHIVE_ROOT:
        return ""
    if normalized.startswith(prefix):
        return normalized[len(prefix):]
    return normalized


def load_source_delta(path: Path) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    delta = load_json(path, "source delta")
    if delta.get("schema") != SOURCE_DELTA_SCHEMA:
        fail(f"unexpected source delta schema: {delta.get('schema')!r}")
    commit = delta.get("source_commit")
    if not isinstance(commit, str) or len(commit) != 40 or any(c not in "0123456789abcdef" for c in commit):
        fail("source delta has no valid source commit")
    records = delta.get("paths")
    if not isinstance(records, list) or not records:
        fail("source delta has no target paths")
    if len(records) != len(SOURCE_DELTA_MAP):
        fail(f"source delta target count changed: expected {len(SOURCE_DELTA_MAP)}, got {len(records)}")
    seen: set[str] = set()
    for record in records:
        if not isinstance(record, dict):
            fail("source delta contains a non-object target")
        path_value = record.get("path")
        if path_value not in SOURCE_DELTA_MAP or path_value in seen:
            fail(f"source delta contains an unexpected or duplicate target: {path_value!r}")
        seen.add(path_value)
        for key in ("before_sha256", "after_sha256"):
            digest = record.get(key)
            if not isinstance(digest, str) or len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
                fail(f"source delta target {path_value!r} has invalid {key}")
    return delta, records


def extract_delta_archive(archive: Path, destination: Path) -> dict[str, Path]:
    regular_file(archive, "source delta archive")
    destination.mkdir(parents=True, exist_ok=False)
    expected = set(SOURCE_DELTA_MAP.values())
    extracted: dict[str, Path] = {}
    with tarfile.open(archive, "r") as stream:
        members = stream.getmembers()
        regular_members = []
        for member in members:
            name = normalized_delta_member_name(member.name)
            if member.issym() or member.islnk() or member.isdev() or member.isfifo():
                fail(f"source archive contains an unsupported member: {member.name!r}")
            if member.isdir():
                continue
            if not member.isfile() or name not in expected:
                fail(f"source archive contains an unexpected member: {member.name!r}")
            regular_members.append((name, member))
        if {name for name, _ in regular_members} != expected or len(regular_members) != len(expected):
            fail("source archive does not contain exactly the two expected regular files")
        for name, member in regular_members:
            target = destination / name
            target.parent.mkdir(parents=True, exist_ok=True)
            source = stream.extractfile(member)
            if source is None:
                fail(f"could not read source archive member: {name}")
            with target.open("wb") as output:
                shutil.copyfileobj(source, output, length=1024 * 1024)
            os.chmod(target, member.mode & 0o7777 or 0o600)
            extracted[name] = target
    return extracted


def apply_delta(source_root: Path, records: Iterable[dict[str, Any]], extracted: dict[str, Path]) -> list[dict[str, Any]]:
    applied: list[dict[str, Any]] = []
    for record in records:
        aosp_path = str(record["path"])
        source_rel = SOURCE_DELTA_MAP[aosp_path]
        target = source_root / source_rel
        regular_file(target, f"source delta baseline {source_rel}")
        before = sha256_file(target)
        if before != record["before_sha256"]:
            fail(f"source delta baseline mismatch for {source_rel}: {before} != {record['before_sha256']}")
        source = regular_file(extracted[source_rel], f"source delta member {source_rel}")
        after_archive = sha256_file(source)
        if after_archive != record["after_sha256"]:
            fail(f"source delta archive mismatch for {source_rel}: {after_archive} != {record['after_sha256']}")
        temporary = target.with_name(f".{target.name}.{uuid.uuid4().hex}.tmp")
        shutil.copyfile(source, temporary)
        os.chmod(temporary, int(str(record.get("mode", "0600")), 8))
        os.replace(temporary, target)
        after = sha256_file(target)
        if after != record["after_sha256"]:
            fail(f"source delta apply mismatch for {source_rel}: {after} != {record['after_sha256']}")
        applied.append({"aosp_path": aosp_path, "source_path": source_rel, "before_sha256": before, "after_sha256": after, "size": target.stat().st_size})
    return applied


def acquire_lock(path: Path) -> int:
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        descriptor = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        fail(f"another finalization owns the lock: {path}")
    os.write(descriptor, f"pid={os.getpid()}\nutc={utc_now()}\n".encode())
    return descriptor


def utc_now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def copy_regular(source: Path, destination: Path, label: str) -> None:
    regular_file(source, label)
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists() or destination.is_symlink():
        fail(f"refusing to replace {label}: {destination}")
    shutil.copy2(source, destination)


def make_source_copy_buildable(root: Path) -> None:
    """Make the private source clone writable without changing its mode intent."""
    for directory_path, directory_names, file_names in os.walk(root):
        directory = Path(directory_path)
        directory.chmod(directory.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
        for name in file_names:
            path = directory / name
            if path.is_symlink():
                fail(f"source copy unexpectedly contains a symlink: {path}")
            path.chmod(path.stat().st_mode | stat.S_IWUSR)


def parse_hash_lines(path: Path, label: str) -> list[tuple[str, str]]:
    regular_file(path, label)
    entries: list[tuple[str, str]] = []
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2 or len(pieces[0]) != 64 or any(c not in "0123456789abcdef" for c in pieces[0]):
            fail(f"invalid hash entry in {label} at line {number}")
        entries.append((pieces[0], pieces[1].lstrip(" *")))
    if not entries:
        fail(f"{label} is empty")
    return entries


def parse_provenance(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            values[key] = value
    return values


def _valid_sha256(value: str) -> bool:
    return len(value) == 64 and all(character in "0123456789abcdef" for character in value)


def _source_record_path_matches(raw_path: str, expected_suffix: str) -> bool:
    if (
        not raw_path
        or "\x00" in raw_path
        or "\\" in raw_path
        or any(character.isspace() for character in raw_path)
    ):
        return False
    path = PurePosixPath(raw_path)
    if ".." in path.parts or "." in path.parts:
        return False
    return raw_path == expected_suffix or raw_path.endswith("/" + expected_suffix)


def optional_source_receipt_contract(
    product: Path,
    *,
    source_paths: dict[str, str],
    source_roles: frozenset[str],
    receipt_filename: str,
    receipt_schema: str,
    label: str,
    require: bool = False,
) -> dict[str, Any]:
    """Validate an optional three-role source receipt group."""
    source_path = regular_file(
        product / "meomeoplayer-source.sha256", "guest source hash inventory"
    )
    records: dict[str, str] = {}
    for number, line in enumerate(source_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=2)
        role = pieces[0] if pieces else ""
        if role not in source_roles:
            continue
        if len(pieces) != 3:
            fail(f"{label} source record is malformed at line {number}")
        digest, recorded_path = pieces[1:]
        expected_path = source_paths[role]
        if not _valid_sha256(digest):
            fail(f"{label} source record has an invalid digest at line {number}")
        if not _source_record_path_matches(recorded_path, expected_path):
            fail(f"{label} source record has an unexpected path at line {number}")
        if role in records:
            fail(f"{label} source inventory duplicates {role}")
        records[role] = digest

    present = set(records)
    if not present:
        if require:
            fail(f"current guest export requires the complete {label} source group")
        return {"required": require, "present": False, "roles": [], "receipt": None}
    if present != source_roles:
        missing = sorted(source_roles - present)
        fail(f"{label} source group is incomplete; missing {missing[0]}")

    receipt = regular_file(product / receipt_filename, f"{label} exported receipt")
    try:
        receipt_value = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} exported receipt: {exc}")
    if not isinstance(receipt_value, dict) or receipt_value.get("schema") != receipt_schema:
        fail(f"{label} exported receipt has an unexpected schema")
    receipt_sha256 = sha256_file(receipt)
    export_role = next(role for role in source_roles if role.endswith("report-export"))
    if records[export_role] != receipt_sha256:
        fail(f"{label} exported receipt does not match its source inventory digest")

    artifact_inventory = regular_file(product / "meomeoplayer-artifacts.sha256", "artifact inventory")
    for number, line in enumerate(artifact_inventory.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2:
            continue
        digest, recorded_path = pieces
        if PurePosixPath(recorded_path.lstrip(" *")).name != receipt_filename:
            continue
        if digest != receipt_sha256:
            fail(f"artifact inventory {label} receipt digest mismatch at line {number}")
        return {
            "required": require,
            "present": True,
            "roles": sorted(present),
            "receipt": receipt_filename,
            "receipt_sha256": receipt_sha256,
        }
    fail(f"artifact inventory does not contain the exported {label} receipt")


def gfxstream_process_metadata_contract(
    product: Path, *, require: bool = False
) -> dict[str, Any]:
    """Validate the complete gfxstream process-metadata source/receipt group.

    The helper's report contains the source revision and before/after hashes
    that explain exactly which guest boundary was patched.  Checking only the
    receipt schema would allow a self-consistent report from a different
    helper or source tree to cross the export boundary, so this group binds
    the report contents to the pinned patch/helper hashes and all four source
    inventory roles.
    """
    source_path = regular_file(
        product / "meomeoplayer-source.sha256", "guest source hash inventory"
    )
    records: dict[str, str] = {}
    for number, line in enumerate(source_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=2)
        role = pieces[0] if pieces else ""
        if role not in GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES:
            continue
        if len(pieces) != 3:
            fail(f"gfxstream process-metadata source record is malformed at line {number}")
        digest, recorded_path = pieces[1:]
        if not _valid_sha256(digest):
            fail(f"gfxstream process-metadata source record has an invalid digest at line {number}")
        if not _source_record_path_matches(
            recorded_path, GFXSTREAM_PROCESS_METADATA_SOURCE_PATHS[role]
        ):
            fail(f"gfxstream process-metadata source record has an unexpected path at line {number}")
        if role in records:
            fail(f"gfxstream process-metadata source inventory duplicates {role}")
        records[role] = digest

    present = set(records)
    if not present:
        if require:
            fail(
                "current guest export requires the complete gfxstream process-metadata "
                "source/receipt group"
            )
        return {"required": require, "present": False, "roles": [], "receipt": None}
    if present != GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES:
        missing = sorted(GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES - present)
        fail(
            "gfxstream process-metadata source group is incomplete; "
            f"missing {missing[0]}"
        )
    if records["gfxstream-process-metadata-patch"] != GFXSTREAM_PROCESS_METADATA_PATCH_SHA256:
        fail("gfxstream process-metadata patch source hash does not match the pinned patch")
    if records["gfxstream-process-metadata-patch-script"] != GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256:
        fail("gfxstream process-metadata helper source hash does not match the pinned helper")

    receipt = regular_file(
        product / GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
        "gfxstream process-metadata exported receipt",
    )
    try:
        receipt_value = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read gfxstream process-metadata exported receipt: {exc}")
    if not isinstance(receipt_value, dict):
        fail("gfxstream process-metadata exported receipt must be a JSON object")
    expected_keys = {
        "schema",
        "status",
        "patch",
        "source_project",
        "source_revision",
        "expected_source_revision",
        "source_revision_match",
        "changed_files",
        "metadata",
        "verification",
    }
    if set(receipt_value) != expected_keys:
        fail("gfxstream process-metadata exported receipt has unexpected fields")
    if receipt_value["schema"] != GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_SCHEMA:
        fail("gfxstream process-metadata exported receipt has an unexpected schema")
    if receipt_value["status"] not in {"applied", "already_applied"}:
        fail("gfxstream process-metadata exported receipt does not report an applied patch")
    patch = receipt_value["patch"]
    if not isinstance(patch, dict) or set(patch) != {"path", "sha256"}:
        fail("gfxstream process-metadata receipt patch record is malformed")
    patch_path = patch["path"]
    if (
        not isinstance(patch_path, str)
        or "\x00" in patch_path
        or "\\" in patch_path
        or any(character.isspace() for character in patch_path)
        or not PurePosixPath(patch_path).is_absolute()
        or ".." in PurePosixPath(patch_path).parts
        or PurePosixPath(patch_path).name != Path(GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE).name
    ):
        fail("gfxstream process-metadata receipt patch path is invalid")
    if patch["sha256"] != GFXSTREAM_PROCESS_METADATA_PATCH_SHA256:
        fail("gfxstream process-metadata receipt patch hash does not match the pinned patch")
    if (
        receipt_value["source_project"] != GFXSTREAM_PROCESS_METADATA_SOURCE_PROJECT
        or receipt_value["source_revision"] != GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION
        or receipt_value["expected_source_revision"] != GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION
        or receipt_value["source_revision_match"] is not True
    ):
        fail("gfxstream process-metadata receipt source revision is not the pinned revision")
    changed_files = receipt_value["changed_files"]
    if not isinstance(changed_files, list) or len(changed_files) != 1:
        fail("gfxstream process-metadata receipt changed_files is malformed")
    changed = changed_files[0]
    if changed != {
        "path": GFXSTREAM_PROCESS_METADATA_SOURCE_FILE,
        "before_sha256": GFXSTREAM_PROCESS_METADATA_SOURCE_BEFORE_SHA256,
        "after_sha256": GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
    }:
        fail("gfxstream process-metadata receipt changed source does not match the pinned boundary")
    if receipt_value["metadata"] != GFXSTREAM_PROCESS_METADATA_RECEIPT_METADATA:
        fail("gfxstream process-metadata receipt metadata does not match the reviewed contract")
    if receipt_value["verification"] != {
        "source_sha256": GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
        "structural_checks": "passed",
        "runtime_verified": False,
    }:
        fail("gfxstream process-metadata receipt verification is not the reviewed result")

    receipt_sha256 = sha256_file(receipt)
    if records["gfxstream-process-metadata-report"] != receipt_sha256:
        fail("gfxstream process-metadata checkout report does not match the exported receipt")
    if records["gfxstream-process-metadata-report-export"] != receipt_sha256:
        fail("gfxstream process-metadata exported receipt does not match its source inventory digest")
    artifact_inventory = regular_file(
        product / "meomeoplayer-artifacts.sha256", "artifact inventory"
    )
    for number, line in enumerate(artifact_inventory.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2:
            continue
        digest, recorded_path = pieces
        if PurePosixPath(recorded_path.lstrip(" *")).name != GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME:
            continue
        if digest != receipt_sha256:
            fail(f"artifact inventory gfxstream process-metadata receipt digest mismatch at line {number}")
        return {
            "required": require,
            "present": True,
            "roles": sorted(present),
            "receipt": GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
            "receipt_sha256": receipt_sha256,
            "source_hashes": dict(sorted(records.items())),
        }
    fail("artifact inventory does not contain the exported gfxstream process-metadata receipt")


def renderengine_context_priority_contract(
    product: Path, *, require: bool = False
) -> dict[str, Any]:
    """Validate the strict RenderEngine context-priority cache source group."""
    source_path = regular_file(
        product / "meomeoplayer-source.sha256", "guest source hash inventory"
    )
    records: dict[str, str] = {}
    for number, line in enumerate(source_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=2)
        role = pieces[0] if pieces else ""
        if role not in RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES:
            continue
        if len(pieces) != 3:
            fail(f"RenderEngine context-priority source record is malformed at line {number}")
        digest, recorded_path = pieces[1:]
        expected_path = RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PATHS[role]
        if not _valid_sha256(digest):
            fail(f"RenderEngine context-priority source record has an invalid digest at line {number}")
        if not _source_record_path_matches(recorded_path, expected_path):
            fail(f"RenderEngine context-priority source record has an unexpected path at line {number}")
        if role in records:
            fail(f"RenderEngine context-priority source inventory duplicates {role}")
        records[role] = digest

    present = set(records)
    if not present:
        if require:
            fail("current guest export requires the complete RenderEngine context-priority cache source group")
        return {"required": require, "present": False, "roles": [], "receipt": None}
    if present != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES:
        missing = sorted(RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES - present)
        fail(
            "RenderEngine context-priority source group is incomplete; "
            f"missing {missing[0]}"
        )
    if records["renderengine-context-priority-patch"] != RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256:
        fail("RenderEngine context-priority patch hash does not match the pinned patch")
    if records["renderengine-context-priority-patch-script"] != RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256:
        fail("RenderEngine context-priority helper hash does not match the pinned helper")
    if records["renderengine-context-priority-provenance"] != RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256:
        fail("RenderEngine context-priority provenance hash does not match the pinned provenance")

    receipt = regular_file(
        product / RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
        "RenderEngine context-priority exported receipt",
    )
    try:
        receipt_value = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read RenderEngine context-priority exported receipt: {exc}")
    if not isinstance(receipt_value, dict):
        fail("RenderEngine context-priority exported receipt must be a JSON object")
    expected_keys = {
        "schema",
        "status",
        "patch",
        "source_project",
        "source_revision",
        "expected_source_revision",
        "source_revision_match",
        "changed_files",
        "design",
        "verification",
    }
    if set(receipt_value) != expected_keys:
        fail("RenderEngine context-priority exported receipt has unexpected fields")
    if receipt_value["schema"] != RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_SCHEMA:
        fail("RenderEngine context-priority exported receipt has an unexpected schema")
    if receipt_value["status"] not in {"applied", "already_applied"}:
        fail("RenderEngine context-priority exported receipt does not report an applied patch")
    patch = receipt_value["patch"]
    if not isinstance(patch, dict) or set(patch) != {"path", "sha256"}:
        fail("RenderEngine context-priority receipt patch record is malformed")
    patch_path = patch["path"]
    if (
        not isinstance(patch_path, str)
        or "\x00" in patch_path
        or "\\" in patch_path
        or any(character.isspace() for character in patch_path)
        or not PurePosixPath(patch_path).is_absolute()
        or ".." in PurePosixPath(patch_path).parts
        or PurePosixPath(patch_path).name != Path(RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE).name
    ):
        fail("RenderEngine context-priority receipt patch path is invalid")
    if patch["sha256"] != RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256:
        fail("RenderEngine context-priority receipt patch hash does not match the pinned patch")
    if (
        receipt_value["source_project"] != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PROJECT
        or receipt_value["source_revision"] != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION
        or receipt_value["expected_source_revision"] != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION
        or receipt_value["source_revision_match"] is not True
    ):
        fail("RenderEngine context-priority receipt source revision is not pinned")
    if receipt_value["changed_files"] != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES:
        fail("RenderEngine context-priority receipt changed source does not match the pinned boundary")
    if receipt_value["design"] != RENDERENGINE_CONTEXT_PRIORITY_DESIGN:
        fail("RenderEngine context-priority receipt design does not match the reviewed contract")
    expected_verification = {
        "source_sha256": {
            item["path"]: item["after_sha256"] for item in RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES
        },
        "structural_checks": "passed",
        "runtime_verified": False,
    }
    if receipt_value["verification"] != expected_verification:
        fail("RenderEngine context-priority receipt verification is not the reviewed result")

    receipt_sha256 = sha256_file(receipt)
    if records["renderengine-context-priority-report"] != receipt_sha256:
        fail("RenderEngine context-priority checkout report does not match the exported receipt")
    if records["renderengine-context-priority-report-export"] != receipt_sha256:
        fail("RenderEngine context-priority exported receipt does not match its source inventory digest")
    artifact_inventory = regular_file(product / "meomeoplayer-artifacts.sha256", "artifact inventory")
    for number, line in enumerate(artifact_inventory.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2:
            continue
        digest, recorded_path = pieces
        if PurePosixPath(recorded_path.lstrip(" *")).name != RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME:
            continue
        if digest != receipt_sha256:
            fail(f"artifact inventory RenderEngine context-priority receipt digest mismatch at line {number}")
        return {
            "required": require,
            "present": True,
            "roles": sorted(present),
            "receipt": RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
            "receipt_sha256": receipt_sha256,
            "source_hashes": dict(sorted(records.items())),
        }
    fail("artifact inventory does not contain the RenderEngine context-priority exported receipt")


def volume_panel_contract(product: Path, *, require: bool = False) -> dict[str, Any]:
    return optional_source_receipt_contract(
        product,
        source_paths=SYSTEMUI_VOLUME_PANEL_SOURCE_PATHS,
        source_roles=SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES,
        receipt_filename=SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
        receipt_schema=SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA,
        label="Volume Panel",
        require=require,
    )


def statusbar_battery_contract(
    product: Path, *, require: bool = False
) -> dict[str, Any]:
    """Return the selected-export battery contract without hashing images.

    The guest packager owns the complete receipt semantics.  This boundary
    still has to carry a coherent typed group: all four source roles, the
    exported receipt, the source-inventory receipt digest, and the artifact
    inventory entry must agree.  A product with no battery roles remains a
    valid legacy export unless the current build explicitly requires the
    group.
    """
    source_path = regular_file(
        product / "meomeoplayer-source.sha256", "guest source hash inventory"
    )
    records: dict[str, str] = {}
    for number, line in enumerate(source_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=2)
        role = pieces[0] if pieces else ""
        if role not in SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES:
            continue
        if len(pieces) != 3:
            fail(f"status-bar battery source record is malformed at line {number}")
        digest, recorded_path = pieces[1:]
        expected_path = SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PATHS[role]
        if not _valid_sha256(digest):
            fail(f"status-bar battery source record has an invalid digest at line {number}")
        if not _source_record_path_matches(recorded_path, expected_path):
            fail(f"status-bar battery source record has an unexpected path at line {number}")
        if role in records:
            fail(f"status-bar battery source inventory duplicates {role}")
        records[role] = digest

    present = set(records)
    if not present:
        if require:
            fail("current guest export requires the complete status-bar battery source group")
        return {
            "required": require,
            "present": False,
            "roles": [],
            "receipt": None,
        }
    if present != SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES:
        missing = sorted(SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES - present)
        fail(f"status-bar battery source group is incomplete; missing {missing[0]}")

    receipt = regular_file(
        product / SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
        "status-bar battery exported receipt",
    )
    try:
        receipt_value = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read status-bar battery exported receipt: {exc}")
    if not isinstance(receipt_value, dict) or receipt_value.get("schema") != SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA:
        fail("status-bar battery exported receipt has an unexpected schema")
    receipt_sha256 = sha256_file(receipt)
    if records["systemui-statusbar-battery-patch-report-export"] != receipt_sha256:
        fail("status-bar battery exported receipt does not match its source inventory digest")

    artifact_inventory = regular_file(
        product / "meomeoplayer-artifacts.sha256", "artifact inventory"
    )
    artifact_match = False
    for number, line in enumerate(artifact_inventory.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2:
            continue
        digest, recorded_path = pieces
        if PurePosixPath(recorded_path.lstrip(" *")).name != SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME:
            continue
        if digest != receipt_sha256:
            fail(f"artifact inventory battery receipt digest mismatch at line {number}")
        artifact_match = True
        break
    if not artifact_match:
        fail("artifact inventory does not contain the exported status-bar battery receipt")

    return {
        "required": require,
        "present": True,
        "roles": sorted(present),
        "receipt": SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
        "receipt_sha256": receipt_sha256,
    }


def compact_notification_width_contract(
    product: Path, *, require: bool = False
) -> dict[str, Any]:
    """Return the selected-export compact notification-width contract."""
    source_path = regular_file(
        product / "meomeoplayer-source.sha256", "guest source hash inventory"
    )
    records: dict[str, str] = {}
    for number, line in enumerate(source_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=2)
        role = pieces[0] if pieces else ""
        if role not in SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES:
            continue
        if len(pieces) != 3:
            fail(f"compact notification-width source record is malformed at line {number}")
        digest, recorded_path = pieces[1:]
        expected_path = SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PATHS[role]
        if not _valid_sha256(digest):
            fail(f"compact notification-width source record has an invalid digest at line {number}")
        if not _source_record_path_matches(recorded_path, expected_path):
            fail(f"compact notification-width source record has an unexpected path at line {number}")
        if role in records:
            fail(f"compact notification-width source inventory duplicates {role}")
        records[role] = digest

    present = set(records)
    if not present:
        if require:
            fail(
                "current guest export requires the complete compact notification-width "
                "source/receipt group"
            )
        return {"required": require, "present": False, "roles": [], "receipt": None}
    if present != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES:
        missing = sorted(SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES - present)
        fail(
            "compact notification-width source group is incomplete; "
            f"missing {missing[0]}"
        )

    receipt = regular_file(
        product / SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
        "compact notification-width exported receipt",
    )
    try:
        receipt_value = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read compact notification-width exported receipt: {exc}")
    if (
        not isinstance(receipt_value, dict)
        or receipt_value.get("schema")
        != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_SCHEMA
    ):
        fail("compact notification-width exported receipt has an unexpected schema")
    receipt_sha256 = sha256_file(receipt)
    if records["systemui-compact-notification-width-patch-report-export"] != receipt_sha256:
        fail(
            "compact notification-width exported receipt does not match its source "
            "inventory digest"
        )

    artifact_inventory = regular_file(
        product / "meomeoplayer-artifacts.sha256", "artifact inventory"
    )
    artifact_match = False
    for number, line in enumerate(artifact_inventory.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2:
            continue
        digest, recorded_path = pieces
        if PurePosixPath(recorded_path.lstrip(" *")).name != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME:
            continue
        if digest != receipt_sha256:
            fail(
                "artifact inventory compact notification-width receipt digest "
                f"mismatch at line {number}"
            )
        artifact_match = True
        break
    if not artifact_match:
        fail(
            "artifact inventory does not contain the exported compact "
            "notification-width receipt"
        )

    return {
        "required": require,
        "present": True,
        "roles": sorted(present),
        "receipt": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
        "receipt_sha256": receipt_sha256,
    }


def compact_notification_scroll_contract(
    product: Path, *, require: bool = False
) -> dict[str, Any]:
    """Return the selected-export compact-landscape notification-scroll contract."""
    source_path = regular_file(
        product / "meomeoplayer-source.sha256", "guest source hash inventory"
    )
    records: dict[str, str] = {}
    for number, line in enumerate(source_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=2)
        role = pieces[0] if pieces else ""
        if role not in SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES:
            continue
        if len(pieces) != 3:
            fail(f"compact notification-scroll source record is malformed at line {number}")
        digest, recorded_path = pieces[1:]
        expected_path = SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PATHS[role]
        if not _valid_sha256(digest):
            fail(f"compact notification-scroll source record has an invalid digest at line {number}")
        if not _source_record_path_matches(recorded_path, expected_path):
            fail(f"compact notification-scroll source record has an unexpected path at line {number}")
        if role in records:
            fail(f"compact notification-scroll source inventory duplicates {role}")
        records[role] = digest

    present = set(records)
    if not present:
        if require:
            fail(
                "current guest export requires the complete compact notification-scroll "
                "source/receipt group"
            )
        return {"required": require, "present": False, "roles": [], "receipt": None}
    if present != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES:
        missing = sorted(SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES - present)
        fail(
            "compact notification-scroll source group is incomplete; "
            f"missing {missing[0]}"
        )

    receipt = regular_file(
        product / SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
        "compact notification-scroll exported receipt",
    )
    try:
        receipt_value = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read compact notification-scroll exported receipt: {exc}")
    if (
        not isinstance(receipt_value, dict)
        or receipt_value.get("schema")
        != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA
    ):
        fail("compact notification-scroll exported receipt has an unexpected schema")
    receipt_sha256 = sha256_file(receipt)
    if records["systemui-compact-notification-scroll-patch-report-export"] != receipt_sha256:
        fail(
            "compact notification-scroll exported receipt does not match its source "
            "inventory digest"
        )

    artifact_inventory = regular_file(
        product / "meomeoplayer-artifacts.sha256", "artifact inventory"
    )
    artifact_match = False
    for number, line in enumerate(artifact_inventory.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2:
            continue
        digest, recorded_path = pieces
        if PurePosixPath(recorded_path.lstrip(" *")).name != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME:
            continue
        if digest != receipt_sha256:
            fail(
                "artifact inventory compact notification-scroll receipt digest "
                f"mismatch at line {number}"
            )
        artifact_match = True
        break
    if not artifact_match:
        fail(
            "artifact inventory does not contain the exported compact "
            "notification-scroll receipt"
        )

    return {
        "required": require,
        "present": True,
        "roles": sorted(present),
        "receipt": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
        "receipt_sha256": receipt_sha256,
    }


def permission_dialog_contract(product: Path) -> dict[str, Any]:
    """Validate the optional PermissionController expressive resource group."""
    source_path = regular_file(
        product / "meomeoplayer-source.sha256", "guest source hash inventory"
    )
    records: dict[str, str] = {}
    for number, line in enumerate(source_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=2)
        role = pieces[0] if pieces else ""
        if role not in PERMISSION_DIALOG_SOURCE_ROLES:
            continue
        if len(pieces) != 3:
            fail(f"Permission dialog source record is malformed at line {number}")
        digest, recorded_path = pieces[1:]
        expected_path = PERMISSION_DIALOG_SOURCE_PATHS[role]
        if not _valid_sha256(digest):
            fail(f"Permission dialog source record has an invalid digest at line {number}")
        if not _source_record_path_matches(recorded_path, expected_path):
            fail(f"Permission dialog source record has an unexpected path at line {number}")
        if role in records:
            fail(f"Permission dialog source inventory duplicates {role}")
        records[role] = digest
    if not records:
        return {"present": False, "roles": [], "receipt": None}
    if set(records) != PERMISSION_DIALOG_SOURCE_ROLES:
        missing = sorted(PERMISSION_DIALOG_SOURCE_ROLES - set(records))
        fail(f"Permission dialog source group is incomplete; missing {missing[0]}")

    receipt = regular_file(
        product / PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
        "Permission dialog exported receipt",
    )
    try:
        receipt_value = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read Permission dialog exported receipt: {exc}")
    if not isinstance(receipt_value, dict) or receipt_value.get("schema") != PERMISSION_DIALOG_PATCH_RECEIPT_SCHEMA:
        fail("Permission dialog exported receipt has an unexpected schema")
    if receipt_value.get("module_revision") != PERMISSION_DIALOG_MODULE_REVISION:
        fail("Permission dialog exported receipt has an unexpected Permission module revision")
    source = receipt_value.get("source")
    if not isinstance(source, dict) or source.get("path") != PERMISSION_DIALOG_SOURCE_PATHS["permission-dialog-styles"]:
        fail("Permission dialog exported receipt has an unexpected source path")
    if source.get("original_sha256") != PERMISSION_DIALOG_STYLES_BASE_SHA256:
        fail("Permission dialog exported receipt has an unexpected original styles hash")
    if source.get("patched_sha256") != PERMISSION_DIALOG_STYLES_PATCHED_SHA256:
        fail("Permission dialog exported receipt has an unexpected patched styles hash")
    if records["permission-dialog-styles"] != PERMISSION_DIALOG_STYLES_PATCHED_SHA256:
        fail("Permission dialog styles source record has an unexpected patched hash")
    receipt_sha256 = sha256_file(receipt)
    if records["permission-dialog-patch-report"] != receipt_sha256:
        fail("Permission dialog checkout report does not match the exported receipt")
    if records["permission-dialog-patch-report-export"] != receipt_sha256:
        fail("Permission dialog exported receipt does not match its source inventory digest")

    artifact_inventory = regular_file(product / "meomeoplayer-artifacts.sha256", "artifact inventory")
    for number, line in enumerate(artifact_inventory.read_text(encoding="utf-8").splitlines(), 1):
        if not line:
            continue
        pieces = line.split(maxsplit=1)
        if len(pieces) != 2:
            continue
        digest, recorded_path = pieces
        if PurePosixPath(recorded_path.lstrip(" *")).name != PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME:
            continue
        if digest != receipt_sha256:
            fail(f"artifact inventory Permission dialog receipt digest mismatch at line {number}")
        return {
            "present": True,
            "roles": sorted(records),
            "receipt": PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
            "receipt_sha256": receipt_sha256,
        }
    fail("artifact inventory does not contain the exported Permission dialog receipt")


def verify_product_metadata(product: Path, source_root: Path, delta_records: list[dict[str, Any]]) -> dict[str, Any]:
    provenance_path = regular_file(product / "meomeoplayer-provenance.txt", "guest provenance")
    provenance_text = provenance_path.read_text(encoding="utf-8")
    for marker in OLD_RUN_MARKERS:
        if marker in provenance_text:
            fail(f"guest provenance still references old source staging run {marker}")
    provenance = parse_provenance(provenance_path)
    if provenance.get("status") != "BUILT_NOT_BOOT_VERIFIED":
        fail(f"unexpected guest provenance status: {provenance.get('status')!r}")
    for key in ("manifest_lock", "app_resources", "wallpaper_resources", "artifact_hashes", "source_hashes", "emulator_inputs"):
        value = provenance.get(key)
        if not value:
            fail(f"guest provenance does not record {key}")
        regular_file(Path(value), f"provenance {key}")
    source_hashes = Path(provenance["source_hashes"])
    if source_root.as_posix() not in source_hashes.read_text(encoding="utf-8"):
        fail("source hash inventory is not bound to the fresh source clone")
    expected_after = {str(record["path"]): str(record["after_sha256"]) for record in delta_records}
    app_proof = load_json(Path(provenance["app_resources"]), "APK resource proof")
    home = app_proof.get("apps", {}).get("home", {})
    root = app_proof.get("apps", {}).get("root", {})
    browser = app_proof.get("apps", {}).get("browser")
    app_records = [("home", home), ("root", root)]
    if browser is not None:
        if not isinstance(browser, dict):
            fail("Browser APK resource proof record is not an object")
        app_records.append(("browser", browser))
    for name, record in app_records:
        apk = regular_file(Path(record.get("apk_path", "")), f"{name} APK")
        if sha256_file(apk) != record.get("apk_sha256"):
            fail(f"{name} APK resource proof does not match the installed APK")
    home_contract = app_proof.get("source_contracts", {}).get("home", {})
    root_contract = app_proof.get("source_contracts", {}).get("root", {})
    home_manifest = source_root / "GuestTools/MeoMeoHome/AndroidManifest.xml"
    root_manifest = source_root / "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager/AndroidManifest.xml"
    if home_contract.get("manifest_sha256") != sha256_file(home_manifest):
        fail("Home manifest proof does not match the fresh source clone")
    if root_contract.get("manifest_sha256") != sha256_file(root_manifest):
        fail("Root manifest proof does not match the fresh source clone")
    if browser is not None:
        browser_contract = app_proof.get("source_contracts", {}).get("browser", {})
        browser_manifest = source_root / "GuestTools/MeoMeoBrowser/AndroidManifest.xml"
        regular_file(browser_manifest, "fresh browser manifest")
        if browser_contract.get("manifest_sha256") != sha256_file(browser_manifest):
            fail("Browser manifest proof does not match the fresh source clone")
        browser_relative = Path(browser["apk_path"]).resolve().relative_to(product.resolve()).as_posix()
        if browser_relative != "product/app/MeoMeoBrowser/MeoMeoBrowser.apk":
            fail(
                "Browser APK install path mismatch: "
                f"expected product/app/MeoMeoBrowser/MeoMeoBrowser.apk, got {browser_relative}"
            )
    for aosp_path, source_relative in SOURCE_DELTA_MAP.items():
        actual_source = regular_file(source_root / source_relative, f"fresh source target {source_relative}")
        if sha256_file(actual_source) != expected_after.get(aosp_path):
            fail(f"fresh source target does not match source delta after hash: {source_relative}")
    for digest, raw_path in parse_hash_lines(Path(provenance["emulator_inputs"]), "emulator input inventory"):
        relative = raw_path[2:] if raw_path.startswith("./") else raw_path
        actual = regular_file(product / "emulator" / relative, f"emulator input {relative}")
        if sha256_file(actual) != digest:
            fail(f"emulator input hash mismatch: {relative}")
    for digest, raw_path in parse_hash_lines(Path(provenance["artifact_hashes"]), "artifact inventory"):
        actual = regular_file(Path(raw_path), f"artifact {raw_path}")
        if sha256_file(actual) != digest:
            fail(f"artifact hash mismatch: {raw_path}")
    wallpaper = load_json(Path(provenance["wallpaper_resources"]), "wallpaper resource proof")
    overlay = wallpaper.get("overlay", {})
    wallpaper_source = overlay.get("source")
    if not isinstance(wallpaper_source, str):
        fail("wallpaper proof has no source bound to the fresh source clone")
    relative_wallpaper = PurePosixPath(wallpaper_source)
    if relative_wallpaper.is_absolute() or ".." in relative_wallpaper.parts:
        fail("wallpaper proof contains an unsafe source path")
    wallpaper_path = regular_file(
        source_root / "GuestOS/device/meomeo/meomeo_arm64" / Path(*relative_wallpaper.parts),
        "wallpaper source",
    )
    wallpaper_sha = overlay.get("source_sha256")
    if not isinstance(wallpaper_sha, str) or len(wallpaper_sha) != 64 or any(c not in "0123456789abcdef" for c in wallpaper_sha):
        fail("wallpaper proof has no valid source hash")
    if sha256_file(wallpaper_path) != wallpaper_sha:
        fail("wallpaper source hash does not match the fresh source clone")
    return {
        "provenance_sha256": sha256_file(provenance_path),
        "app_resources_sha256": sha256_file(Path(provenance["app_resources"])),
        "wallpaper_resources_sha256": sha256_file(Path(provenance["wallpaper_resources"])),
        "source_hashes_sha256": sha256_file(source_hashes),
        "artifact_hashes_sha256": sha256_file(Path(provenance["artifact_hashes"])),
        "emulator_inputs_sha256": sha256_file(Path(provenance["emulator_inputs"])),
        "home_apk_sha256": home.get("apk_sha256"),
        "root_apk_sha256": root.get("apk_sha256"),
    }


def selected_file_paths(
    *,
    statusbar_battery: dict[str, Any],
    compact_notification_width: dict[str, Any],
    compact_notification_scroll: dict[str, Any],
    volume_panel: dict[str, Any],
    permission_dialog: dict[str, Any],
    gfxstream_process_metadata: dict[str, Any] | None = None,
    renderengine_context_priority: dict[str, Any] | None = None,
) -> list[str]:
    """Return the one explicit selected-file contract for this product.

    The finalizer uses this same list both to enumerate the inventory and to
    check its cardinality after the build.  Keeping the optional receipts in
    one place prevents a contract from being counted twice while still being
    copied only once.
    """
    selected_files = list(SELECTED_FILES)
    optional_contracts = (
        (statusbar_battery, SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME),
        (compact_notification_width, SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME),
        (compact_notification_scroll, SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME),
        (volume_panel, SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME),
        (permission_dialog, PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME),
        (
            gfxstream_process_metadata or {"present": False},
            GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
        ),
        (
            renderengine_context_priority or {"present": False},
            RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
        ),
    )
    for contract, receipt_filename in optional_contracts:
        if contract["present"]:
            selected_files.append(receipt_filename)
    return selected_files


def selected_file_count(inventory: dict[str, Any]) -> int:
    """Return the expected number of explicit selected files."""
    return len(
        selected_file_paths(
            statusbar_battery=inventory["statusbar_battery"],
            compact_notification_width=inventory["compact_notification_width"],
            compact_notification_scroll=inventory["compact_notification_scroll"],
            volume_panel=inventory["volume_panel"],
            permission_dialog=inventory["permission_dialog"],
            gfxstream_process_metadata=inventory.get(
                "gfxstream_process_metadata", {"present": False}
            ),
            renderengine_context_priority=inventory.get(
                "renderengine_context_priority", {"present": False}
            ),
        )
    )


def selected_inventory(
    product: Path,
    *,
    require_statusbar_battery: bool = False,
    require_compact_notification_width: bool = False,
    require_compact_notification_scroll: bool = False,
    require_volume_panel: bool = False,
    require_gfxstream_process_metadata: bool = False,
    require_renderengine_context_priority: bool = False,
) -> dict[str, Any]:
    battery = statusbar_battery_contract(product, require=require_statusbar_battery)
    width = compact_notification_width_contract(
        product, require=require_compact_notification_width
    )
    scroll = compact_notification_scroll_contract(
        product, require=require_compact_notification_scroll
    )
    volume_panel = volume_panel_contract(product, require=require_volume_panel)
    permission_dialog = permission_dialog_contract(product)
    gfxstream_process_metadata = gfxstream_process_metadata_contract(
        product, require=require_gfxstream_process_metadata
    )
    renderengine_context_priority = renderengine_context_priority_contract(
        product, require=require_renderengine_context_priority
    )
    selected_files = selected_file_paths(
        statusbar_battery=battery,
        compact_notification_width=width,
        compact_notification_scroll=scroll,
        volume_panel=volume_panel,
        permission_dialog=permission_dialog,
        gfxstream_process_metadata=gfxstream_process_metadata,
        renderengine_context_priority=renderengine_context_priority,
    )
    files: list[dict[str, Any]] = []
    for relative in selected_files:
        source = product / relative
        if source.is_dir():
            for child in sorted(source.rglob("*")):
                if child.is_symlink():
                    fail(f"selected directory contains a symlink: {child}")
                if child.is_file():
                    rel = child.relative_to(product).as_posix()
                    files.append({"path": rel, "size": child.stat().st_size, "sha256": sha256_file(child)})
                elif not child.is_dir():
                    fail(f"selected directory contains a special file: {child}")
        else:
            regular_file(source, f"selected guest file {relative}")
            files.append({"path": relative, "size": source.stat().st_size, "sha256": sha256_file(source)})
    files.sort(key=lambda value: value["path"])
    payload = {"schema": INVENTORY_SCHEMA, "product_root": str(product), "files": files, "missing": []}
    return {
        "payload": payload,
        "inventory_sha256": canonical_digest(payload),
        "statusbar_battery": battery,
        "compact_notification_width": width,
        "compact_notification_scroll": scroll,
        "volume_panel": volume_panel,
        "permission_dialog": permission_dialog,
        "gfxstream_process_metadata": gfxstream_process_metadata,
        "renderengine_context_priority": renderengine_context_priority,
    }


def copy_selected(product: Path, export: Path, inventory: dict[str, Any]) -> None:
    export.mkdir(parents=True, exist_ok=False)
    for item in inventory["payload"]["files"]:
        source = product / item["path"]
        destination = export / item["path"]
        copy_regular(source, destination, f"selected guest file {item['path']}")
        if destination.stat().st_size != item["size"] or sha256_file(destination) != item["sha256"]:
            fail(f"selected export verification failed: {item['path']}")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-template", required=True, type=Path)
    parser.add_argument("--source-delta", required=True, type=Path)
    parser.add_argument("--source-archive", required=True, type=Path)
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--gms-bundle", required=True, type=Path)
    parser.add_argument("--output-root", required=True, type=Path)
    parser.add_argument("--jobs", type=int, default=28)
    parser.add_argument("--sync-jobs", type=int, default=4)
    parser.add_argument("--min-free-gib", type=int, default=400)
    parser.add_argument("--min-ram-gib", type=int, default=48)
    parser.add_argument(
        "--require-statusbar-battery",
        action="store_true",
        help=(
            "require the complete typed status-bar battery source/receipt group; "
            "without this flag, an absent group remains legacy-compatible"
        ),
    )
    parser.add_argument(
        "--require-compact-notification-width",
        action="store_true",
        help=(
            "require the complete typed compact notification-width source/receipt "
            "group; without this flag, an absent group remains legacy-compatible"
        ),
    )
    parser.add_argument(
        "--require-compact-notification-scroll",
        action="store_true",
        help=(
            "require the complete typed compact notification-scroll source/receipt "
            "group; without this flag, an absent group remains legacy-compatible"
        ),
    )
    parser.add_argument(
        "--require-volume-panel",
        action="store_true",
        help=(
            "require the complete typed Volume Panel source/receipt group; "
            "without this flag, an absent group remains legacy-compatible"
        ),
    )
    parser.add_argument(
        "--require-gfxstream-process-metadata",
        action="store_true",
        help=(
            "require the complete typed gfxstream process-metadata source/receipt "
            "group; without this flag, an absent group remains legacy-compatible"
        ),
    )
    parser.add_argument(
        "--require-renderengine-context-priority",
        action="store_true",
        help=(
            "require the complete typed RenderEngine context-priority cache "
            "source/receipt group; without this flag, an absent group remains "
            "legacy-compatible"
        ),
    )
    parser.add_argument("--json", action="store_true")
    return parser.parse_args(argv)


def run(args: argparse.Namespace) -> dict[str, Any]:
    source_template = directory(args.source_template.resolve(), "source template")
    source_delta_path = regular_file(args.source_delta.resolve(), "source delta")
    source_archive = regular_file(args.source_archive.resolve(), "source delta archive")
    aosp_root = directory(args.aosp_root.resolve(), "AOSP checkout")
    gms_bundle = directory(args.gms_bundle.resolve(), "Google bundle")
    output_root = args.output_root.resolve()
    if output_root.exists() or output_root.is_symlink():
        fail(f"finalization output already exists; creation is create-only: {output_root}")
    if args.jobs <= 0 or args.sync_jobs <= 0 or args.min_free_gib < 0 or args.min_ram_gib < 0:
        fail("jobs and resource floors must be non-negative, with jobs greater than zero")
    delta, records = load_source_delta(source_delta_path)
    reject_symlinks(source_template, "source template")
    output_root.mkdir(parents=True, exist_ok=False)
    os.chmod(output_root, 0o700)
    lock_path = output_root.parent / ".meomeoplayer-android-guest-finalization.lock"
    lock_descriptor = acquire_lock(lock_path)
    try:
        input_root = output_root / "input"
        source_copy = output_root / "source"
        archive_root = input_root / "delta-files"
        shutil.copytree(source_template, source_copy, symlinks=False)
        make_source_copy_buildable(source_copy)
        extracted = extract_delta_archive(source_archive, archive_root)
        applied = apply_delta(source_copy, records, extracted)
        source_receipt = {
            "schema": "meomeoplayer.home0920.source-finalization-input.v1",
            "source_commit": delta["source_commit"],
            "source_delta_sha256": sha256_file(source_delta_path),
            "source_archive_sha256": sha256_file(source_archive),
            "source_template": str(source_template),
            "source_copy": str(source_copy),
            "targets": applied,
            "created_utc": utc_now(),
        }
        write_json(input_root / "source-finalization-input.json", source_receipt)
        build_log = output_root / "build.log"
        command = [
            "/bin/bash",
            str(source_copy / "Scripts/build-android-guest.sh"),
            "--aosp-root",
            str(aosp_root),
            "--jobs",
            str(args.jobs),
            "--sync-jobs",
            str(args.sync_jobs),
            "--min-free-gib",
            str(args.min_free_gib),
            "--min-ram-gib",
            str(args.min_ram_gib),
            "--gms-bundle",
            str(gms_bundle),
            "--no-sync",
        ]
        env = os.environ.copy()
        env["MEOMEOPLAYER_GMS_BUNDLE"] = str(gms_bundle)
        with build_log.open("wb") as stream:
            process = subprocess.run(command, cwd=source_copy, env=env, stdout=stream, stderr=subprocess.STDOUT, check=False)
        if process.returncode != 0:
            fail(f"AOSP finalization build failed with exit {process.returncode}; see {build_log}")
        product = aosp_root / PRODUCT_REL
        directory(product, "final AOSP product output")
        metadata = verify_product_metadata(product, source_copy, records)
        inventory = selected_inventory(
            product,
            require_statusbar_battery=args.require_statusbar_battery,
            require_compact_notification_width=args.require_compact_notification_width,
            require_compact_notification_scroll=args.require_compact_notification_scroll,
            require_volume_panel=args.require_volume_panel,
            require_gfxstream_process_metadata=args.require_gfxstream_process_metadata,
            require_renderengine_context_priority=args.require_renderengine_context_priority,
        )
        expected_file_count = selected_file_count(inventory)
        if len(inventory["payload"]["files"]) != expected_file_count:
            fail(
                "selected guest inventory file count disagrees with its optional "
                f"patch contracts: expected {expected_file_count}, "
                f"got {len(inventory['payload']['files'])}"
            )
        export = output_root / "export" / "product"
        copy_selected(product, export, inventory)
        export_inventory = selected_inventory(
            export,
            require_statusbar_battery=args.require_statusbar_battery,
            require_compact_notification_width=args.require_compact_notification_width,
            require_compact_notification_scroll=args.require_compact_notification_scroll,
            require_volume_panel=args.require_volume_panel,
            require_gfxstream_process_metadata=args.require_gfxstream_process_metadata,
            require_renderengine_context_priority=args.require_renderengine_context_priority,
        )
        if export_inventory["payload"]["files"] != inventory["payload"]["files"]:
            fail("selected export inventory changed after copy")
        receipt = {
            "schema": SCHEMA,
            "status": "BUILT_NOT_BOOT_VERIFIED_EXPORT_READY",
            "created_utc": utc_now(),
            "source_commit": delta["source_commit"],
            "source_delta_sha256": source_receipt["source_delta_sha256"],
            "source_archive_sha256": source_receipt["source_archive_sha256"],
            "source_finalization_input": str(input_root / "source-finalization-input.json"),
            "source_copy": str(source_copy),
            "aosp_root": str(aosp_root),
            "product_root": str(product),
            "build_command": command,
            "build_log": str(build_log),
            "metadata": metadata,
            "inventory": inventory,
            "export_root": str(export),
            "source_delta_targets": applied,
            "statusbar_battery": inventory["statusbar_battery"],
            "compact_notification_width": inventory["compact_notification_width"],
            "compact_notification_scroll": inventory["compact_notification_scroll"],
            "volume_panel": inventory["volume_panel"],
            "permission_dialog": inventory["permission_dialog"],
            "gfxstream_process_metadata": inventory["gfxstream_process_metadata"],
            "renderengine_context_priority": inventory["renderengine_context_priority"],
        }
        write_json(output_root / "finalization-receipt.json", receipt)
        return receipt
    finally:
        os.close(lock_descriptor)
        try:
            lock_path.unlink()
        except FileNotFoundError:
            pass


def main(argv: list[str] | None = None) -> int:
    try:
        result = run(parse_args(sys.argv[1:] if argv is None else argv))
        print(json.dumps({"status": result["status"], "output_root": result["export_root"], "file_count": len(result["inventory"]["payload"]["files"]), "inventory_sha256": result["inventory"]["inventory_sha256"]}, sort_keys=True))
        return 0
    except FinalizationError as exc:
        print(f"finalize-android-guest-export: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
