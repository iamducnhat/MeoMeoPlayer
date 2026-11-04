#!/usr/bin/env python3
"""Validate the patched QEMU in a disposable managed-system clone.

The ordinary ANGLE soak harness clones only the emulator directory.  This
regression additionally clones the complete installed managed system with
APFS copy-on-write, replaces exactly the headless QEMU executable, signs that
replacement with the managed entitlements, and regenerates ``system.json``
using the same inventory contract.  The package is never installed.

The run is intentionally bounded.  It proves a real guest boot, uid 0 ADB,
the Play Store package, ANGLE/Metal hardware rendering, a two-minute MMAP
frame stream with Settings/Home transitions, and a clean QEMU shutdown.  It
does not treat a Vulkan-only startup as an ANGLE result and never falls back
to software rendering.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import uuid
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
HOME = Path.home()
CANONICAL_SYSTEM = HOME / "Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem"
OWNED_INSTANCE = HOME / "Library/Application Support/MeoMeoPlayer/Runtime/instances/D53B5E9D-2953-4C9F-AAB0-2B74824B9E73"
PATCHED_QEMU = ROOT / "output/native-shutdown-fix/qemu-system-aarch64-headless"
NATIVE_FIX_PROVENANCE_SCHEMA = "meomeoplayer.android-engine.netsim-callback-fix.v1"
NATIVE_FIX_PROVENANCE_SCHEMAS = frozenset({
    NATIVE_FIX_PROVENANCE_SCHEMA,
    "meomeoplayer.android-engine.netsim-callback-fix.v2",
})
VALIDATION_OUTPUT = ROOT / "output/gpu-fix/validation"
MANAGED_SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
GUEST_PROVENANCE_REL = "provenance/guest/managed-guest-provenance.json"
HOST_PROVENANCE_REL = "provenance/host/managed-host-provenance.json"
ANGLE_PROVENANCE_REL = "provenance/host/angle-metal-delta-provenance.json"
NATIVE_PROVENANCE_REL = "provenance/host/native-shutdown-regression.json"
QEMU_REL = "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"
BACKEND_REL = "emulator/lib64/libgfxstream_backend.dylib"
ANGLE_MARKER_REL = "emulator/lib64/meomeo-angle-metal.json"
MIN_PREPARATION_FREE_BYTES = 1 * 1024 * 1024 * 1024
REFERENCE_FREE_GIB = 19.0
AVD_TEMPLATE_FILES = ("config.ini", "hardware-qemu.ini")
AVD_FORBIDDEN_COPY_NAMES = {
    "userdata-qemu.img",
    "userdata-qemu.img.qcow2",
    "cache.img",
    "cache.img.qcow2",
    "encryptionkey.img",
    "encryptionkey.img.qcow2",
    "snapshots",
}
FRESH_DATA_PARTITION_SIZE = "8g"
PLAY_STORE_APK_BASENAMES = ("MeoMeoPlayStore.apk", "com.android.vending.apk")
DEFAULT_HOME_COMPONENT = "dev.meomeoplayer.home/.MainActivity"


def load_soak_module():
    path = ROOT / "Scripts/soak-angle-metal.py"
    spec = importlib.util.spec_from_file_location("meomeo_angle_soak", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load soak harness: {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


SOAK = load_soak_module()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def validate_native_fix_provenance(provenance_path: Path, artifact_path: Path) -> dict[str, Any]:
    """Bind a native-QEMU metadata record to the exact artifact being used.

    A QEMU hash on its own is not enough for the final candidate: an older
    native-shutdown artifact can otherwise be relabelled as a newer netsim
    callback fix.  The new worker provenance must name the same regular file,
    record its byte count and SHA-256, and declare that it was built as an
    isolated artifact without production or guest mutation.
    """

    provenance_input = provenance_path.expanduser()
    artifact_input = artifact_path.expanduser()
    if provenance_input.is_symlink() or not provenance_input.is_file():
        raise RuntimeError(f"native-fix provenance is missing or a symlink: {provenance_input}")
    if artifact_input.is_symlink() or not artifact_input.is_file():
        raise RuntimeError(f"native-fix artifact is missing or a symlink: {artifact_input}")
    provenance = read_json(provenance_input)
    provenance_schema = provenance.get("schema")
    if provenance_schema not in NATIVE_FIX_PROVENANCE_SCHEMAS:
        raise RuntimeError(
            "native-fix provenance schema is not an accepted netsim callback-fix record: "
            f"{provenance_schema!r}"
        )
    artifact = provenance.get("artifact")
    if not isinstance(artifact, dict):
        raise RuntimeError("native-fix provenance has no artifact record")
    recorded_path_value = artifact.get("path")
    if not isinstance(recorded_path_value, str) or not recorded_path_value:
        raise RuntimeError("native-fix provenance artifact has no path")
    recorded_path = Path(recorded_path_value).expanduser()
    expected_artifact = artifact_input.resolve(strict=True)
    if recorded_path.is_absolute():
        recorded_path_candidates = (recorded_path,)
    else:
        # V1 records commonly used a path relative to the provenance file,
        # while the V2 build receipt records paths from the repository root.
        # Accept both explicit conventions only when one resolves to the exact
        # artifact supplied by --patched-qemu.
        recorded_path_candidates = (
            provenance_input.parent / recorded_path,
            ROOT / recorded_path,
        )
    matching_recorded_path: Path | None = None
    for candidate in recorded_path_candidates:
        try:
            if candidate.resolve(strict=True) == expected_artifact:
                matching_recorded_path = candidate
                break
        except OSError:
            continue
    if matching_recorded_path is None:
        raise RuntimeError(
            "native-fix provenance artifact path does not match --patched-qemu: "
            f"{recorded_path_value!r} != {expected_artifact}"
        )
    actual_sha256 = sha256(expected_artifact)
    recorded_sha256 = artifact.get("sha256")
    if not isinstance(recorded_sha256, str) or recorded_sha256 != actual_sha256:
        raise RuntimeError(
            "native-fix provenance artifact SHA-256 does not match --patched-qemu: "
            f"recorded={recorded_sha256!r} actual={actual_sha256}"
        )
    actual_bytes = expected_artifact.stat().st_size
    recorded_bytes = artifact.get("bytes")
    if not isinstance(recorded_bytes, int) or recorded_bytes != actual_bytes:
        raise RuntimeError(
            "native-fix provenance artifact size does not match --patched-qemu: "
            f"recorded={recorded_bytes!r} actual={actual_bytes}"
        )
    scope = provenance.get("scope")
    required_scope = (
        "artifact_only",
        "production_artifact_installed",
        "production_runtime_started",
        "guest_images_modified",
        "guest_userdata_modified",
    )
    if not isinstance(scope, dict) or any(key not in scope for key in required_scope):
        raise RuntimeError("native-fix provenance has incomplete isolation scope")
    if scope["artifact_only"] is not True:
        raise RuntimeError("native-fix provenance is not marked artifact-only")
    for key in required_scope[1:]:
        if scope[key] is not False:
            raise RuntimeError(f"native-fix provenance isolation scope is unsafe: {key}={scope[key]!r}")
    return {
        "path": str(provenance_input.resolve(strict=True)),
        "sha256": sha256(provenance_input),
        "schema": provenance_schema,
        "recorded_at_utc": provenance.get("recorded_at_utc"),
        "artifact_path": str(expected_artifact),
        "artifact_sha256": actual_sha256,
        "artifact_recorded_sha256": recorded_sha256,
        "artifact_bytes": actual_bytes,
        "artifact_recorded_bytes": recorded_bytes,
        "scope": {key: scope[key] for key in required_scope},
        "validation_status": "passed",
    }


def play_store_evidence_valid(exit_code: int, output: str) -> bool:
    """Validate ``pm path com.android.vending`` without trusting a prefix alone.

    The managed guest keeps the standard package name but ships its APK under
    the product-owned ``MeoMeoPlayStore.apk`` basename.  A stock image may
    instead expose ``com.android.vending.apk``.  Requiring one of those exact
    path basenames prevents a successful but unrelated ``package:/`` response
    from satisfying the Play Store gate.
    """

    if exit_code != 0:
        return False
    for line in output.splitlines():
        path = line.strip()
        if not path.startswith("package:/"):
            continue
        if any(path.endswith("/" + basename) for basename in PLAY_STORE_APK_BASENAMES):
            return True
    return False


def read_json(path: Path) -> dict[str, Any]:
    value = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(value, dict):
        raise RuntimeError(f"expected JSON object: {path}")
    return value


def write_json(path: Path, value: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def path_is_within(path: Path, parent: Path) -> bool:
    """Return whether *path* is equal to or below *parent* after resolution."""

    try:
        path.resolve(strict=False).relative_to(parent.resolve(strict=False))
        return True
    except ValueError:
        return False


def clone_package_to(source: Path, destination: Path) -> Path:
    """Publish an exact-path APFS clone without replacing an existing path.

    ``soak-angle-metal.clone_with_apfs`` intentionally takes a destination
    *parent* because the normal harness uses a generated directory.  Package
    preparation needs a caller-selected P0/P1/P2 pathname.  Cloning through a
    private sibling staging directory preserves the same ``cp -cR`` copy-on-
    write semantics and makes publication an atomic same-volume rename.
    """

    source_input = source.expanduser()
    destination_input = destination.expanduser()
    if source_input.is_symlink() or not source_input.is_dir():
        raise RuntimeError(f"source managed system must be a real directory: {source_input}")
    if destination_input.is_symlink() or os.path.lexists(destination_input):
        raise RuntimeError(f"destination already exists or is a symlink; refusing replacement: {destination_input}")
    source = source_input.resolve(strict=True)
    # ``absolute`` retains a not-yet-created destination's spelling, while
    # overlap checks below resolve it for the safety decision.
    destination = Path(os.path.abspath(os.fspath(destination_input)))
    if destination.resolve(strict=False) == source or path_is_within(destination, source) or path_is_within(source, destination):
        raise RuntimeError(f"source and destination overlap: {source} -> {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging_parent = destination.parent / f".{destination.name}.{uuid.uuid4().hex}.staging"
    staging_parent.mkdir(mode=0o700)
    try:
        cloned = SOAK.clone_with_apfs(source, staging_parent)
        if cloned.name != source.name or not cloned.is_dir():
            raise RuntimeError(f"APFS clone returned unexpected path: {cloned}")
        os.replace(cloned, destination)
        staging_parent.rmdir()
        return destination
    except Exception:
        shutil.rmtree(staging_parent, ignore_errors=True)
        if os.path.lexists(destination):
            shutil.rmtree(destination, ignore_errors=True)
        raise


def package_path(package: Path, relative: str, label: str) -> Path:
    path = package / relative
    if not path.is_file() or path.is_symlink():
        raise RuntimeError(f"{label} is missing or not a regular file: {path}")
    return path


def validate_source_package(source: Path) -> dict[str, Any]:
    """Validate the source package before any clone or executable mutation.

    This is deliberately read-only.  It binds the P1/P2 derivation to the
    managed-system manifest, guest provenance, and existing ANGLE host layer;
    a stale or hand-built directory cannot silently become a derived package.
    """

    source_input = source.expanduser()
    if source_input.is_symlink() or not source_input.is_dir():
        raise RuntimeError(f"source managed system is not a real directory: {source_input}")
    source = source_input.resolve(strict=True)
    manifest_path = package_path(source, "system.json", "source manifest")
    manifest = read_json(manifest_path)
    if manifest.get("schema") != MANAGED_SYSTEM_SCHEMA:
        raise RuntimeError(f"unsupported managed-system schema: {manifest.get('schema')!r}")
    required_fields = ("product", "product_id", "variant", "abi", "api_level", "release_id", "files")
    missing = [field for field in required_fields if field not in manifest]
    if missing:
        raise RuntimeError(f"source manifest is missing required fields: {missing}")
    if not isinstance(manifest["files"], list) or not manifest["files"]:
        raise RuntimeError("source manifest contains no managed file inventory")
    actual_inventory = inventory(source)
    if actual_inventory != manifest["files"]:
        raise RuntimeError("source package inventory does not match system.json")
    inventory_by_path = {entry["path"]: entry for entry in actual_inventory}

    qemu = package_path(source, QEMU_REL, "source headless QEMU")
    backend = package_path(source, BACKEND_REL, "source ANGLE backend")
    marker = package_path(source, ANGLE_MARKER_REL, "source ANGLE marker")
    guest_provenance = package_path(source, GUEST_PROVENANCE_REL, "source guest provenance")
    host_provenance = package_path(source, HOST_PROVENANCE_REL, "source host provenance")
    for label, relative, path in (
        ("guest", GUEST_PROVENANCE_REL, guest_provenance),
        ("host", HOST_PROVENANCE_REL, host_provenance),
    ):
        record = manifest.get(f"{label}_source_provenance")
        if not isinstance(record, dict) or record.get("path") != relative:
            raise RuntimeError(f"source manifest has no bound {label} provenance record")
        recorded_hash = record.get("sha256")
        actual_hash = inventory_by_path.get(relative, {}).get("sha256")
        if recorded_hash != actual_hash or actual_hash != sha256(path):
            raise RuntimeError(f"source manifest {label} provenance digest is not bound to package bytes")
    guest = read_json(guest_provenance)
    if guest.get("schema") != "meomeoplayer.managed-android-guest-provenance.v1":
        raise RuntimeError(f"source guest provenance schema is invalid: {guest.get('schema')!r}")
    guest_gates = {
        "root_service": guest.get("root_service"),
        "root_client": guest.get("root_client"),
        "google_bundle_status": guest.get("google_bundle_status"),
        "google_bundle_sha256": guest.get("google_bundle_sha256"),
        "play_store": guest.get("play_store"),
        "play_integrity": guest.get("play_integrity"),
    }
    for field in ("root_service", "root_client", "google_bundle_status", "google_bundle_sha256"):
        if not guest_gates[field]:
            raise RuntimeError(f"source guest provenance has no {field} gate")
    if guest_gates["google_bundle_status"] != "PREBAKED_IN_GUEST":
        raise RuntimeError("source guest does not declare prebaked Google components")
    host = read_json(host_provenance)
    if host.get("schema") != "meomeoplayer.managed-android-host-provenance.v1":
        raise RuntimeError(f"source host provenance schema is invalid: {host.get('schema')!r}")
    if not isinstance(host.get("derived_host_layer"), dict):
        raise RuntimeError("source host provenance has no derived ANGLE host layer")
    angle_path = source / ANGLE_PROVENANCE_REL
    angle = read_json(angle_path) if angle_path.is_file() and not angle_path.is_symlink() else None
    if angle is None:
        raise RuntimeError("source package has no ANGLE host-delta provenance; derive P1 before native-QEMU P2")
    backend_delta = angle.get("backend_delta")
    marker_record = angle.get("angle_metal_marker")
    if not isinstance(backend_delta, dict) or backend_delta.get("derived_sha256") != sha256(backend):
        raise RuntimeError("source ANGLE provenance does not bind the derived backend bytes")
    if not isinstance(marker_record, dict) or marker_record.get("sha256") != sha256(marker):
        raise RuntimeError("source ANGLE provenance does not bind the ANGLE marker bytes")
    source_manifest_sha = sha256(manifest_path)
    return {
        "system": str(source),
        "manifest": str(manifest_path),
        "manifest_sha256": source_manifest_sha,
        "manifest_release_id": manifest["release_id"],
        "manifest_product": manifest["product"],
        "manifest_product_id": manifest["product_id"],
        "manifest_variant": manifest["variant"],
        "manifest_abi": manifest["abi"],
        "manifest_api_level": manifest["api_level"],
        "file_count": len(actual_inventory),
        "qemu": str(qemu),
        "qemu_sha256": sha256(qemu),
        "backend": str(backend),
        "backend_sha256": sha256(backend),
        "angle_marker": str(marker),
        "angle_marker_sha256": sha256(marker),
        "guest_provenance": str(guest_provenance),
        "guest_provenance_sha256": sha256(guest_provenance),
        "guest_gates": guest_gates,
        "host_provenance": str(host_provenance),
        "host_provenance_sha256": sha256(host_provenance),
        "angle_provenance": str(angle_path) if angle is not None else None,
        "angle_provenance_sha256": sha256(angle_path) if angle is not None else None,
        "angle_provenance_present": angle is not None,
    }


def system_snapshot(system: Path) -> dict[str, str]:
    """Hash the package files used by the no-mutation guard."""

    result: dict[str, str] = {}
    for relative in ("system.json", QEMU_REL, BACKEND_REL, ANGLE_MARKER_REL,
                     GUEST_PROVENANCE_REL, HOST_PROVENANCE_REL, ANGLE_PROVENANCE_REL,
                     NATIVE_PROVENANCE_REL):
        path = system / relative
        if path.is_file() and not path.is_symlink():
            result[relative] = sha256(path)
    return result


def avd_template_snapshot(avd: Path) -> dict[str, str]:
    """Hash only the configuration files read from an AVD template."""

    result: dict[str, str] = {}
    for relative in AVD_TEMPLATE_FILES:
        path = avd / relative
        if path.is_file() and not path.is_symlink():
            result[relative] = sha256(path)
    return result


def _live_avd_processes(avd_name: str, *, ps_output: str | None = None) -> list[str]:
    """Return command lines that claim the AVD name.

    The command-line marker is intentionally narrow.  It prevents the
    clone-mode fallback from reading a running guest while allowing the
    fresh-AVD mode to read a configuration template without touching its
    userdata or qcow2 files.
    """

    if ps_output is None:
        result = subprocess.run(
            ["/bin/ps", "-axo", "pid=,command="],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=10.0,
            check=False,
        )
        ps_output = result.stdout or ""
    marker = f"-avd {avd_name}"
    current_pid = str(os.getpid())
    return [
        line.strip()
        for line in ps_output.splitlines()
        if marker in line and not line.lstrip().startswith(current_pid + " ")
    ]


def _qcow2_chain(qemu_img: Path, image: Path) -> list[Path]:
    """Read and validate one qcow2 backing chain without modifying it."""

    if not qemu_img.is_file() or qemu_img.is_symlink():
        raise RuntimeError(f"verified qemu-img is missing: {qemu_img}")
    try:
        result = subprocess.run(
            [str(qemu_img), "info", "--output=json", "--backing-chain", str(image)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20.0,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise RuntimeError(f"could not inspect qcow2 chain for {image}: {error}") from error
    if result.returncode != 0:
        raise RuntimeError(f"qemu-img rejected qcow2 chain for {image}: {result.stdout[-1000:]}")
    try:
        records = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise RuntimeError(f"qemu-img returned invalid chain JSON for {image}") from error
    if not isinstance(records, list) or not records:
        raise RuntimeError(f"qemu-img returned no chain records for {image}")
    chain: list[Path] = []
    root = image.parent.resolve(strict=True)
    for record in records:
        if not isinstance(record, dict):
            raise RuntimeError(f"qemu-img returned an invalid chain record for {image}")
        filename = record.get("filename")
        if not isinstance(filename, str) or not filename:
            raise RuntimeError(f"qcow2 chain has no filename for {image}")
        path = Path(filename)
        if not path.is_absolute():
            path = image.parent / path
        path = path.resolve(strict=False)
        if not path_is_within(path, root):
            raise RuntimeError(f"qcow2 backing escapes the source AVD: {path}")
        if not path.is_file() or path.is_symlink():
            raise RuntimeError(f"qcow2 backing is missing or a symlink: {path}")
        image_format = record.get("format")
        if image_format not in {"qcow2", "raw", "file"}:
            raise RuntimeError(f"unsupported qcow2 chain format {image_format!r}: {path}")
        chain.append(path)
    return chain


def validate_clone_avd_source(source_avd: Path, qemu_img: Path) -> dict[str, Any]:
    """Require a stopped, unlocked AVD with a local inspectable disk chain."""

    live = _live_avd_processes(source_avd.name)
    if live:
        raise RuntimeError(
            f"source AVD is live ({live[0][:240]!r}); stop D53 before clone mode or use --fresh-avd"
        )
    locks = sorted(path.relative_to(source_avd).as_posix() for path in source_avd.rglob("*.lock"))
    if locks:
        raise RuntimeError(f"source AVD still has lock files {locks[:8]}; use --fresh-avd")
    chains: dict[str, list[str]] = {}
    for image in sorted(source_avd.glob("*.qcow2")):
        chains[image.name] = [str(path) for path in _qcow2_chain(qemu_img, image)]
    return {
        "source_avd": str(source_avd),
        "live_processes": [],
        "lock_files": [],
        "qcow2_chains": chains,
        "safe_for_clone": True,
    }


def _config_path_values(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        match = re.match(r"^\s*([^=#\s]+)\s*=\s*(.*?)\s*$", line)
        if match:
            values[match.group(1)] = match.group(2)
    return values


def prepare_fresh_avd(
    source_avd: Path,
    destination: Path,
    *,
    avd_name: str,
    avd_home: Path,
    package: Path,
    display_name: str,
    data_partition_size: str = FRESH_DATA_PARTITION_SIZE,
) -> dict[str, Any]:
    """Create a config-only AVD and leave all userdata to the emulator.

    The source AVD is used as a read-only configuration template.  No
    userdata, qcow2 overlay, cache, encryption key, lock, snapshot, modem
    state, or generated runtime file is copied.
    """

    if source_avd.is_symlink() or not source_avd.is_dir():
        raise RuntimeError(f"source AVD template is not a real directory: {source_avd}")
    if destination.exists() or os.path.lexists(destination):
        raise RuntimeError(f"fresh AVD destination already exists: {destination}")
    image_root = package / "system-images/android-36/meomeo/arm64-v8a"
    if not (image_root / "userdata.img").is_file():
        raise RuntimeError(f"candidate package has no userdata seed: {image_root / 'userdata.img'}")
    for relative in AVD_TEMPLATE_FILES:
        source = source_avd / relative
        if source.is_symlink() or not source.is_file():
            raise RuntimeError(f"source AVD template is missing {relative}: {source}")

    destination.mkdir(parents=True, exist_ok=False, mode=0o700)
    try:
        for relative in AVD_TEMPLATE_FILES:
            shutil.copyfile(source_avd / relative, destination / relative)
        values = {
            "AvdId": avd_name,
            "avd.name": avd_name,
            "avd.id": avd_name,
            "avd.ini.displayname": display_name,
            "disk.dataPartition.path": str(destination / "userdata-qemu.img"),
            # Fresh validation runs use an isolated lightweight userdata
            # partition.  This keeps the disposable proof runnable on a
            # development Mac with limited free space; the production D53
            # AVD remains unchanged at its own configured size.
            "disk.dataPartition.size": data_partition_size,
            "disk.cachePartition.path": str(destination / "cache.img"),
            "disk.encryptionKeyPartition.path": str(destination / "encryptionkey.img"),
            "android.sdk.root": str(package),
            "android.avd.home": str(avd_home),
            # Keep the image selector relative to the derived SDK root.  The
            # source template may point at an older/removed system image;
            # leaving it in place would make a "fresh" AVD depend on source
            # package state even though its disk paths were rewritten.
            "image.sysdir.1": "system-images/android-36/meomeo/arm64-v8a/",
            "kernel.path": str(image_root / "kernel-ranchu"),
            "disk.ramdisk.path": str(image_root / "ramdisk.img"),
            "disk.systemPartition.initPath": str(image_root / "system.img"),
            "disk.vendorPartition.initPath": str(image_root / "vendor.img"),
            "fastboot.forceColdBoot": "yes",
            "fastboot.forceFastBoot": "no",
            "firstboot.bootFromDownloadableSnapshot": "false",
            "firstboot.bootFromLocalSnapshot": "false",
            "firstboot.saveToLocalSnapshot": "false",
        }
        for relative in AVD_TEMPLATE_FILES:
            SOAK.replace_config_values(destination / relative, values)

        path_keys = {
            key: value
            for relative in AVD_TEMPLATE_FILES
            for key, value in _config_path_values(destination / relative).items()
            if key.endswith(".path") or key.endswith("initPath") or key in {"android.sdk.root", "android.avd.home"}
        }
        image_selector = _config_path_values(destination / "config.ini").get("image.sysdir.1")
        if image_selector != "system-images/android-36/meomeo/arm64-v8a/":
            raise RuntimeError(f"fresh AVD image selector was not rewritten: {image_selector!r}")
        # ``android.avd.home`` points at the private parent that owns this
        # destination, while disk files live below the AVD directory and
        # immutable image paths live below the candidate package.
        allowed_roots = (destination.resolve(), avd_home.resolve(), package.resolve())
        for key, value in path_keys.items():
            candidate = Path(value)
            if not candidate.is_absolute():
                continue
            if not any(path_is_within(candidate, allowed) for allowed in allowed_roots):
                raise RuntimeError(f"fresh AVD path {key} escapes candidate package/runtime: {value}")

        forbidden = sorted(
            path.relative_to(destination).as_posix()
            for path in destination.rglob("*")
            if path.name in AVD_FORBIDDEN_COPY_NAMES or path.name.endswith(".lock") or path.name == "snapshots"
        )
        if forbidden:
            raise RuntimeError(f"fresh AVD copied forbidden state: {forbidden[:8]}")
        files = sorted(path.relative_to(destination).as_posix() for path in destination.rglob("*") if path.is_file())
        if files != sorted(AVD_TEMPLATE_FILES):
            raise RuntimeError(f"fresh AVD contains unexpected files: {files}")
        return {
            "source_template": str(source_avd),
            "copied_files": sorted(AVD_TEMPLATE_FILES),
            "destination": str(destination),
            "userdata_copied": False,
            "snapshots_copied": False,
            "locks_copied": False,
            "source_backing_chain_used": False,
            "candidate_userdata_seed": str(image_root / "userdata.img"),
            "candidate_userdata_seed_sha256": sha256(image_root / "userdata.img"),
            "data_partition_size": data_partition_size,
            "image_sysdir_1": image_selector,
            "config_paths_rewritten": path_keys,
        }
    except Exception:
        shutil.rmtree(destination, ignore_errors=True)
        raise


def inventory(root: Path) -> list[dict[str, Any]]:
    """Regenerate the managed package inventory, excluding system.json."""

    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in [*dirs, *files]:
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if relative == "system.json":
                continue
            if path.is_symlink():
                target = os.readlink(path)
                resolved = Path(os.path.realpath(path))
                try:
                    resolved.relative_to(Path(os.path.realpath(root)))
                except ValueError as error:
                    raise RuntimeError(f"package symlink escapes root: {path} -> {target}") from error
                if not resolved.exists():
                    raise RuntimeError(f"package symlink target is missing: {path} -> {target}")
                payload = target.encode("utf-8")
                entries.append({
                    "path": relative,
                    "kind": "symlink",
                    "size": len(payload),
                    "sha256": hashlib.sha256(payload).hexdigest(),
                    "target": target,
                })
            elif path.is_file():
                entries.append({
                    "path": relative,
                    "kind": "regular",
                    "size": path.stat().st_size,
                    "sha256": sha256(path),
                })
            elif path.is_dir():
                continue
            else:
                raise RuntimeError(f"unsupported special file in package: {path}")
    return sorted(entries, key=lambda entry: entry["path"])


def run_checked(args: list[str], *, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    if result.returncode != 0:
        raise RuntimeError(f"command failed ({result.returncode}): {' '.join(args)}\n{result.stdout[-2000:]}")
    return result


def diagnostics_snapshot() -> dict[str, tuple[int, int]]:
    directory = HOME / "Library/Logs/DiagnosticReports"
    result: dict[str, tuple[int, int]] = {}
    if not directory.is_dir():
        return result
    for path in directory.glob("*.ips"):
        try:
            stat = path.stat()
            result[str(path)] = (stat.st_mtime_ns, stat.st_size)
        except OSError:
            continue
    return result


def diagnostic_report_is_engine_related(path: str) -> bool:
    """Classify reports that can plausibly belong to this validation engine.

    The strict all-IPS snapshot remains in the report, but macOS may emit an
    unrelated first-party report while the host UI is being exercised.  Keep
    that observable fact while making the QEMU shutdown verdict independently
    reviewable.
    """

    basename = Path(path).name.lower()
    return any(token in basename for token in (
        "qemu-system",
        "meomeoplayer",
        "androidemulator",
    ))


class FullGuestRegression(SOAK.HardwareSoak):
    """Reuse the proven gRPC/MMAP machinery with a complete package clone.

    ``source_system`` is read-only input for a P1/P2 derivation.  When
    ``output_system`` is supplied the managed package is published at that
    exact path using an APFS copy-on-write clone; the default keeps the old
    run-scoped package location for disposable full validation.
    """

    def __init__(
        self,
        duration: float,
        root: Path,
        console: int,
        grpc: int,
        adb: int,
        *,
        source_system: Path = CANONICAL_SYSTEM,
        output_system: Path | None = None,
        patched_qemu: Path = PATCHED_QEMU,
        native_fix_provenance: Path | None = None,
        prepare_only: bool = False,
        fresh_avd: bool = False,
    ) -> None:
        SOAK.CONSOLE_PORT = console
        SOAK.GRPC_PORT = grpc
        SOAK.ADB_PORT = adb
        self.source_system = Path(os.path.abspath(os.fspath(source_system.expanduser())))
        self.output_system = (
            Path(os.path.abspath(os.fspath(output_system.expanduser())))
            if output_system is not None else None
        )
        self.patched_qemu = Path(os.path.abspath(os.fspath(patched_qemu.expanduser())))
        self.native_fix_provenance = (
            Path(os.path.abspath(os.fspath(native_fix_provenance.expanduser())))
            if native_fix_provenance is not None else None
        )
        self.native_fix_metadata: dict[str, Any] | None = None
        self.prepare_only = prepare_only
        self.fresh_avd = fresh_avd
        super().__init__(duration=duration, root=root, backend=self.source_system / BACKEND_REL)
        self.package: Path | None = None
        self.package_manifest_sha256: str | None = None
        self.qemu_destination: Path | None = None
        self.context_actions: list[str] = []
        self.ips_before = diagnostics_snapshot()
        self.test_started_at = time.time()
        self.final_report_path = VALIDATION_OUTPUT / f"full-guest-shutdown-{self.work.name.removeprefix('angle-metal-')}.json"
        self.source_metadata: dict[str, Any] | None = None
        self.canonical_guard_before: dict[str, str] = {}
        self.source_guard_before: dict[str, str] = {}
        self.source_avd: Path | None = None
        self.source_avd_template_before: dict[str, str] = {}
        self.report["preparation_request"] = {
            "source_system": str(self.source_system),
            "output_system": str(self.output_system) if self.output_system is not None else None,
            "patched_qemu": str(self.patched_qemu),
            "native_fix_provenance": str(self.native_fix_provenance) if self.native_fix_provenance is not None else None,
            "prepare_only": self.prepare_only,
            "fresh_avd": self.fresh_avd,
            "copy_method": "cp -cR (APFS copy-on-write clone)",
        }

    def prepare(self) -> None:
        # Capture the canonical guard before validating or cloning anything;
        # even a rejected source must produce a useful no-mutation record.
        self.canonical_guard_before = system_snapshot(CANONICAL_SYSTEM)
        self.source_metadata = validate_source_package(self.source_system)
        self.source_guard_before = system_snapshot(self.source_system)
        if not self.patched_qemu.is_file() or self.patched_qemu.is_symlink():
            raise RuntimeError(f"patched QEMU is missing or not a regular file: {self.patched_qemu}")
        if self.patched_qemu.stat().st_size == 0:
            raise RuntimeError(f"patched QEMU is empty: {self.patched_qemu}")
        default_patched_qemu = PATCHED_QEMU.resolve(strict=False)
        if self.native_fix_provenance is None and self.patched_qemu.resolve(strict=False) != default_patched_qemu:
            raise RuntimeError(
                "a non-default --patched-qemu requires --native-fix-provenance so the exact native build is bound"
            )
        if self.native_fix_provenance is not None:
            self.native_fix_metadata = validate_native_fix_provenance(
                self.native_fix_provenance,
                self.patched_qemu,
            )
            self.report["native_fix_provenance"] = self.native_fix_metadata
        else:
            self.report["native_fix_provenance"] = {
                "status": "not_supplied",
                "artifact_path": str(self.patched_qemu),
                "artifact_sha256": sha256(self.patched_qemu),
                "reason": "default legacy patched-qemu input; no new native-fix claim",
            }

        destination_parent = self.output_system.parent if self.output_system is not None else self.work
        destination_parent.mkdir(parents=True, exist_ok=True)
        free_bytes = shutil.disk_usage(destination_parent).free
        self.report["preparation_storage"] = {
            "destination_parent": str(destination_parent),
            "free_bytes_before": free_bytes,
            "free_gib_before": round(free_bytes / (1024 ** 3), 3),
            "reference_free_gib_target": REFERENCE_FREE_GIB,
            "fits_reference_free_gib_target": free_bytes >= REFERENCE_FREE_GIB * (1024 ** 3),
            "minimum_free_bytes_guard": MIN_PREPARATION_FREE_BYTES,
            "patched_qemu_bytes": self.patched_qemu.stat().st_size,
            "copy_method": "cp -cR (APFS copy-on-write clone)",
            "sparse_images_preserved": True,
            "full_sparse_image_materialization": False,
        }
        if free_bytes < MIN_PREPARATION_FREE_BYTES:
            raise RuntimeError(
                f"insufficient free space for preparation guard: {free_bytes} bytes; "
                f"need at least {MIN_PREPARATION_FREE_BYTES}"
            )
        if self.output_system is not None:
            if self.output_system == CANONICAL_SYSTEM or path_is_within(self.output_system, CANONICAL_SYSTEM):
                raise RuntimeError(f"output package may not replace or live inside canonical system: {self.output_system}")
            if self.output_system == self.source_system or path_is_within(self.output_system, self.source_system):
                raise RuntimeError(f"output package overlaps source system: {self.output_system}")

        source_avd: Path | None = None
        clone_gate: dict[str, Any] | None = None
        if not self.prepare_only:
            if not OWNED_INSTANCE.is_dir():
                raise RuntimeError(f"owned AVD source is missing: {OWNED_INSTANCE}")
            source_avd_home = OWNED_INSTANCE / "avd-home"
            source_avds = list(source_avd_home.glob("*.avd"))
            if len(source_avds) != 1:
                raise RuntimeError(f"expected one owned AVD, found {len(source_avds)} under {source_avd_home}")
            source_avd = source_avds[0]
            self.source_avd = source_avd
            self.source_avd_template_before = avd_template_snapshot(source_avd)
            if set(self.source_avd_template_before) != set(AVD_TEMPLATE_FILES):
                raise RuntimeError(f"source AVD lacks the complete config template: {source_avd}")
            if not self.fresh_avd:
                clone_gate = validate_clone_avd_source(
                    source_avd,
                    self.source_system / "emulator/qemu-img",
                )

        # Keep sparse disk images as APFS copy-on-write extents.  Only the
        # signed QEMU and small provenance/manifest files consume new blocks.
        if self.output_system is not None:
            self.package = clone_package_to(self.source_system, self.output_system)
            package_location = "requested_output_path"
        else:
            self.package = SOAK.clone_with_apfs(self.source_system, self.work / "package-parent")
            package_location = "run_scoped_staging_path"
        self.sdk = self.package / "emulator"
        if not self.sdk.is_dir():
            raise RuntimeError("APFS package clone has no emulator directory")

        self.qemu_destination = self.package / QEMU_REL
        original_qemu_sha256 = sha256(self.qemu_destination)
        patched_input_sha256 = sha256(self.patched_qemu)
        temporary_qemu = self.qemu_destination.with_name(
            f".{self.qemu_destination.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp"
        )
        try:
            shutil.copy2(self.patched_qemu, temporary_qemu)
            os.chmod(temporary_qemu, self.qemu_destination.stat().st_mode & 0o7777)
            run_checked([
                "/usr/bin/codesign", "--force", "--sign", "-",
                "--entitlements", str(self.package / "_codesign/entitlements.xml"),
                str(temporary_qemu),
            ])
            os.replace(temporary_qemu, self.qemu_destination)
        finally:
            temporary_qemu.unlink(missing_ok=True)
        run_checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(self.qemu_destination)])
        patched_signed_sha256 = sha256(self.qemu_destination)
        signature_detail = run_checked(["/usr/bin/codesign", "-d", "--verbose=4", str(self.qemu_destination)]).stdout

        source = self.source_metadata
        assert source is not None
        regression_path = self.package / NATIVE_PROVENANCE_REL
        regression = {
            "schema": "meomeoplayer.native-shutdown-regression.v1",
            "recorded_at": dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
            "clone": {
                "method": "cp -cR (APFS copy-on-write clone)",
                "base_system_path": str(self.source_system),
                "source_system_path": str(self.source_system),
                "base_manifest_sha256": source["manifest_sha256"],
                "base_guest_provenance_sha256": source["guest_provenance_sha256"],
                "base_host_provenance_sha256": source["host_provenance_sha256"],
                "base_angle_provenance_sha256": source["angle_provenance_sha256"],
                "base_release_id": source["manifest_release_id"],
                "canonical_mutated": False,
            },
            "engine_identity": {
                "qemu_relative_path": QEMU_REL,
                # This legacy key is retained for readers of the first proof
                # format; it now means the immutable source package QEMU.
                "canonical_qemu_sha256": source["qemu_sha256"],
                "source_qemu_sha256": source["qemu_sha256"],
                "source_patched_qemu_path": str(self.patched_qemu),
                "source_patched_qemu_sha256": patched_input_sha256,
                "package_qemu_sha256": patched_signed_sha256,
                "package_emulator_sha256": sha256(self.sdk / "emulator"),
                "angle_backend_sha256": sha256(self.sdk / "lib64/libgfxstream_backend.dylib"),
                "angle_marker_sha256": sha256(self.sdk / "lib64/meomeo-angle-metal.json"),
                "package_manifest_sha256_before_regression": source["manifest_sha256"],
            },
            "native_fix_provenance": self.native_fix_metadata or {
                "status": "not_supplied",
                "artifact_path": str(self.patched_qemu),
                "artifact_sha256": patched_input_sha256,
                "reason": "default legacy patched-qemu input; no new native-fix claim",
            },
            "signature": {
                "tool": "/usr/bin/codesign",
                "command": "codesign --force --sign - --entitlements _codesign/entitlements.xml qemu-system-aarch64-headless",
                "verification": "codesign --verify --deep --strict passed",
                "detail": signature_detail[-4000:],
            },
            "policy": {
                "only_qemu_replaced": True,
                "backend_replaced": False,
                "guest_files_changed": False,
                "installed": False,
                "software_fallback": False,
            },
        }
        write_json(regression_path, regression)
        manifest = read_json(self.package / "system.json")
        source_release = str(manifest.get("release_id", "managed"))
        suffix = "-native-shutdown-regression"
        manifest["release_id"] = source_release if source_release.endswith(suffix) else f"{source_release}{suffix}"
        entries = inventory(self.package)
        entry_by_path = {entry["path"]: entry for entry in entries}
        if QEMU_REL not in entry_by_path or NATIVE_PROVENANCE_REL not in entry_by_path:
            raise RuntimeError("package inventory does not contain required QEMU/provenance entries")
        source_entries = {entry["path"]: entry for entry in read_json(self.source_system / "system.json")["files"]}
        guest_prefixes = ("system-images/", "provenance/guest/")
        changed_guest = [
            path for path, entry in source_entries.items()
            if path.startswith(guest_prefixes) and entry_by_path.get(path) != entry
        ]
        if changed_guest:
            raise RuntimeError(f"source guest entries changed during host-only derivation: {changed_guest[:8]}")
        manifest["files"] = entries
        write_json(self.package / "system.json", manifest)
        self.package_manifest_sha256 = sha256(self.package / "system.json")
        if inventory(self.package) != manifest["files"]:
            raise RuntimeError("package inventory changed after system.json write")

        self.report["source"] = {
            **source,
            "system": str(self.source_system),
            "read_only": True,
            "guest_entries_unchanged": not changed_guest,
        }
        self.report["canonical"] = {
            "system": str(CANONICAL_SYSTEM),
            "source_equals_canonical": self.source_system == CANONICAL_SYSTEM,
            "snapshot_before": self.canonical_guard_before,
        }
        self.report["managed_package"] = {
            "package": str(self.package),
            "manifest": str(self.package / "system.json"),
            "manifest_sha256": self.package_manifest_sha256,
            "release_id": manifest.get("release_id"),
            "regression_provenance": str(regression_path),
            "qemu": str(self.qemu_destination),
            "qemu_sha256": patched_signed_sha256,
            "source_qemu_sha256": original_qemu_sha256,
            "source_patched_qemu_sha256": patched_input_sha256,
            "backend_sha256": sha256(self.sdk / "lib64/libgfxstream_backend.dylib"),
            "marker_sha256": sha256(self.sdk / "lib64/meomeo-angle-metal.json"),
            "package_clone_method": "cp -cR (APFS copy-on-write clone)",
            "package_location": package_location,
            "output_published": self.output_system is not None,
            "installed": False,
        }

        if self.prepare_only:
            self.report["isolated"] = {
                "sdk_root": str(self.package),
                "engine": str(self.sdk),
                "prepared_only": True,
                "software_fallback": False,
                "validation_disabled": True,
            }
            self.step(
                "prepared_managed_package_clone",
                package=str(self.package),
                manifest_sha256=self.package_manifest_sha256,
                qemu_sha256=patched_signed_sha256,
                prepare_only=True,
            )
            return

        for port in (SOAK.CONSOLE_PORT, SOAK.CONSOLE_PORT + 1, SOAK.GRPC_PORT, SOAK.ADB_PORT):
            if not SOAK.port_available(port):
                raise RuntimeError(f"private port is already in use: {port}")
        if source_avd is None:
            raise RuntimeError("source AVD was not prepared")
        self.report["canonical"]["owned_avd"] = str(source_avd)

        self.avd_home = self.work / "avd-home"
        self.avd_home.mkdir(parents=True, exist_ok=True)
        if self.fresh_avd:
            self.avd_dir = self.avd_home / f"{self.avd_name}.avd"
            fresh_details = prepare_fresh_avd(
                source_avd,
                self.avd_dir,
                avd_name=self.avd_name,
                avd_home=self.avd_home,
                package=self.package,
                display_name="MeoMeo native shutdown fresh AVD",
            )
            self.report["fresh_avd"] = fresh_details
            if clone_gate is not None:
                raise RuntimeError("fresh AVD unexpectedly ran clone safety validation")
        else:
            if clone_gate is None:
                raise RuntimeError("clone-mode AVD safety gate was not established")
            self.avd_dir = SOAK.clone_with_apfs(source_avd, self.avd_home)
            for lock in self.avd_dir.glob("*.lock"):
                lock.unlink(missing_ok=True)
            for lock in self.avd_dir.glob("**/*.lock"):
                lock.unlink(missing_ok=True)
            values = {
                "AvdId": self.avd_name,
                "avd.name": self.avd_name,
                "avd.id": self.avd_name,
                "avd.ini.displayname": "MeoMeo native shutdown regression",
                "disk.dataPartition.path": str(self.avd_dir / "userdata-qemu.img"),
                "disk.cachePartition.path": str(self.avd_dir / "cache.img"),
                "disk.encryptionKeyPartition.path": str(self.avd_dir / "encryptionkey.img"),
                "android.sdk.root": str(self.package),
                "android.avd.home": str(self.avd_home),
                "image.sysdir.1": "system-images/android-36/meomeo/arm64-v8a/",
            }
            for filename in ("config.ini", "hardware-qemu.ini"):
                SOAK.replace_config_values(self.avd_dir / filename, values)
            self.report["clone_avd_safety"] = clone_gate
        for old in self.avd_home.glob("*.ini"):
            old.unlink(missing_ok=True)
        (self.avd_home / f"{self.avd_name}.ini").write_text(
            f"avd.ini.encoding=UTF-8\npath={self.avd_dir}\ntarget=android-36\n", encoding="utf-8"
        )
        self.report["isolated"] = {
            "sdk_root": str(self.package),
            "engine": str(self.sdk),
            "avd": str(self.avd_dir),
            "avd_name": self.avd_name,
            "new_instance_uuid": self.work.name,
            "fresh_avd": self.fresh_avd,
            "source_userdata_copied": not self.fresh_avd,
            "backend_mode": "host/gfxstream+ANGLE Metal",
            "software_fallback": False,
            "validation_disabled": False,
        }
        self.step(
            "prepared_full_managed_package_fresh_avd" if self.fresh_avd else "prepared_full_managed_package_clone",
            package=str(self.package),
            manifest_sha256=self.package_manifest_sha256,
            qemu_sha256=patched_signed_sha256,
            avd=str(self.avd_dir),
            fresh_avd=self.fresh_avd,
        )
    def record_renderer(self, surfaceflinger: str) -> None:
        log_text = ""
        log_path = self.work / "emulator.log"
        if log_path.is_file():
            log_text = log_path.read_text(encoding="utf-8", errors="replace")
        combined = f"{surfaceflinger}\n{log_text}"
        lowered = combined.lower()
        lines = [
            line.strip() for line in combined.splitlines()
            if re.search(r"EGL implementation|^GLES:|ANGLE|SwiftShader|renderer|Metal|Apple M3", line, re.I)
        ]
        hardware = ("apple m3 pro" in lowered or "apple m3" in lowered) and "swiftshader" not in lowered
        angle = "angle" in lowered or "android emulator opengl es translator" in lowered
        metal = "metal" in lowered
        self.report["renderer"] = {
            "lines": lines[-32:],
            "hardware_metal": hardware and metal,
            "angle_or_translator": angle,
            "metal_text": metal,
            "swiftshader": "swiftshader" in lowered,
            "source": "dumpsys SurfaceFlinger + emulator.log",
        }
        self.step(
            "renderer_observed",
            hardware_metal=hardware and metal,
            angle_or_translator=angle,
            metal_text=metal,
            swiftshader="swiftshader" in lowered,
            lines=lines[-8:],
        )
        if not hardware or not angle or not metal:
            raise RuntimeError("ANGLE Metal hardware renderer proof is incomplete")
        if "swiftshader" in lowered:
            raise RuntimeError("software renderer detected; refusing false hardware result")

    def wait_boot(self, timeout: float = 600.0) -> None:
        super().wait_boot(timeout=timeout)
        # The guest is userdebug, but adbd starts in the ordinary shell
        # domain until the explicit root transition.  Exercise the same ADB
        # root route the product uses, then wait for the restarted daemon.
        root_command_code, root_command_output = self.adb("root", timeout=30.0)
        identity = ""
        code = 1
        root_deadline = time.monotonic() + 30.0
        while time.monotonic() < root_deadline:
            code, identity = self.adb("shell", "id", timeout=10.0)
            if code == 0 and "uid=0(root)" in identity:
                break
            time.sleep(1.0)
        code_props, props = self.adb("shell", "getprop", timeout=20.0)
        code_store, store = self.adb("shell", "pm", "path", "com.android.vending", timeout=30.0)
        root = code == 0 and "uid=0(root)" in identity
        # The guest build exposes the Play Store service through the standard
        # ``com.android.vending`` query, while its prebaked APK is deliberately
        # named ``MeoMeoPlayStore.apk``.  Bind the assertion to an exact known
        # APK basename; a generic ``package:/`` line is insufficient.
        store_present = play_store_evidence_valid(code_store, store)
        self.report["guest_assertions"] = {
            "boot_completed": True,
            "uid0": root,
            "id": identity.strip(),
            "adb_root_exit": root_command_code,
            "adb_root_output": root_command_output.strip(),
            "getprop_exit": code_props,
            "play_store_present": store_present,
            "play_store_paths": store.strip(),
            "ro_build_type": next((line.split("[", 2)[-1].rstrip("]") for line in props.splitlines() if line.startswith("[ro.build.type]")), None),
        }
        self.step("guest_root_and_store_asserted", uid0=root, play_store_present=store_present)
        if not root:
            raise RuntimeError(f"guest ADB shell is not uid 0: {identity.strip()!r}")
        if not store_present:
            raise RuntimeError(f"Play Store package is missing: {store.strip()!r}")

        # A fresh AVD can show Android's launcher chooser even when the
        # managed Home APK is installed.  Pin the product Home on disposable
        # validation guests so the scheduled Settings/Home transitions test
        # the same surface that the host normally presents to a user.
        home_code, home_output = self.adb(
            "shell", "cmd", "package", "set-home-activity", DEFAULT_HOME_COMPONENT,
            timeout=20.0,
        )
        self.report["guest_assertions"]["default_home_component"] = DEFAULT_HOME_COMPONENT
        self.report["guest_assertions"]["default_home_exit"] = home_code
        self.report["guest_assertions"]["default_home_output"] = home_output.strip()
        self.step("default_home_asserted", component=DEFAULT_HOME_COMPONENT, exit_code=home_code)
        if home_code != 0:
            raise RuntimeError(f"managed Home could not be selected: {home_output.strip()!r}")

    def adb(self, *args: str, timeout: float = 20.0) -> tuple[int, str]:
        result = super().adb(*args, timeout=timeout)
        joined = " ".join(args)
        if "android.settings.SETTINGS" in joined:
            self.context_actions.append("settings")
        elif args[:3] == ("shell", "input", "keyevent") and args[-1:] == ("3",):
            self.context_actions.append("home")
        return result

    def mmap_soak(self) -> None:
        """Capture the full requested wall-time, including the final window.

        The older harness leaves its last 30-second checkpoint in the report;
        that made a completed 120-second run look like 90 seconds.  This
        version records the actual end time, frame rate, and changing RGB
        samples so the coverage claim is inspectable.
        """

        stub, pb2, metadata = self.grpc_setup()
        mmap_path = self.work / "frame.rgba"
        frame_bytes = SOAK.WIDTH * SOAK.HEIGHT * 4
        with mmap_path.open("wb") as frame_file:
            frame_file.truncate(frame_bytes)
        frame_fd = mmap_path.open("r+b", buffering=0)
        import mmap
        mapped = mmap.mmap(frame_fd.fileno(), frame_bytes, access=mmap.ACCESS_READ)
        start = time.monotonic()
        deadline = start + self.duration
        next_context = start + 15.0
        next_report = start
        next_frame = start
        frame_times: list[float] = []
        sample_digests: set[str] = set()
        try:
            while True:
                now_mono = time.monotonic()
                if now_mono >= deadline:
                    break
                if now_mono >= next_context:
                    action_index = len(self.context_actions)
                    action = "android.settings.SETTINGS" if action_index % 2 == 0 else "android.intent.category.HOME"
                    if action.startswith("android.settings"):
                        self.adb("shell", "am", "start", "-a", action, timeout=5.0)
                    else:
                        self.adb("shell", "input", "keyevent", "3", timeout=5.0)
                    while next_context <= now_mono:
                        next_context += 15.0
                if now_mono < next_frame:
                    time.sleep(min(next_frame - now_mono, 0.01))
                    continue
                try:
                    image = stub.getScreenshot(
                        pb2.ImageFormat(
                            format=pb2.ImageFormat.RGBA8888,
                            width=SOAK.WIDTH,
                            height=SOAK.HEIGHT,
                            display=0,
                            transport=pb2.ImageTransport(channel=pb2.ImageTransport.MMAP, handle=mmap_path.as_uri()),
                        ),
                        metadata=metadata,
                        timeout=5.0,
                    )
                    width = int(image.format.width or image.width)
                    height = int(image.format.height or image.height)
                    if width == SOAK.WIDTH and height == SOAK.HEIGHT:
                        self.report["counters"]["frames"] += 1
                        sample = bytes(mapped[: min(65536, frame_bytes)])
                        if any(sample):
                            self.report["counters"]["nonzero_frames"] += 1
                        if any(sample[offset] or sample[offset + 1] or sample[offset + 2]
                               for offset in range(0, len(sample) - 3, 4)):
                            self.report["counters"]["nonzero_rgb_frames"] += 1
                        # A changing digest gives a compact indication that
                        # the display stream is live across UI transitions.
                        if len(frame_times) % 30 == 0:
                            sample_digests.add(hashlib.sha256(sample).hexdigest())
                    else:
                        self.report.setdefault("frame_shape_mismatches", []).append({"width": width, "height": height})
                    frame_times.append(time.monotonic())
                except Exception as error:
                    self.report["counters"]["rpc_errors"] += 1
                    message = str(error)
                    self.report.setdefault("rpc_error_samples", []).append(message[:400])
                next_frame += 1.0 / 60.0
                if next_frame < time.monotonic() - 0.25:
                    # A slow RPC should not create a busy backlog that starves
                    # the UI-transition and health checkpoints.
                    next_frame = time.monotonic() + 1.0 / 60.0
                checkpoint_now = time.monotonic()
                if checkpoint_now >= next_report:
                    elapsed = checkpoint_now - start
                    self.report["soak"] = {
                        "elapsed_seconds": elapsed,
                        "target_seconds": self.duration,
                        "frames": self.report["counters"]["frames"],
                        "nonzero_frames": self.report["counters"]["nonzero_frames"],
                        "nonzero_rgb_frames": self.report["counters"]["nonzero_rgb_frames"],
                        "rpc_errors": self.report["counters"]["rpc_errors"],
                    }
                    self.capture_health()
                    self.checkpoint()
                    print(f"[{SOAK.now()}] soak {elapsed:.0f}/{self.duration:.0f}s frames={self.report['counters']['frames']} errors={self.report['counters']['rpc_errors']}", flush=True)
                    next_report += 30.0
        finally:
            mapped.close()
            frame_fd.close()
        elapsed = time.monotonic() - start
        frames = self.report["counters"]["frames"]
        fps = frames / elapsed if elapsed > 0 else 0.0
        self.report["soak"] = {
            "elapsed_seconds": elapsed,
            "target_seconds": self.duration,
            "frames": frames,
            "nonzero_frames": self.report["counters"]["nonzero_frames"],
            "nonzero_rgb_frames": self.report["counters"]["nonzero_rgb_frames"],
            "rpc_errors": self.report["counters"]["rpc_errors"],
            "completed": self.report["counters"]["rpc_errors"] == 0 and elapsed >= self.duration - 1.0,
            "measured_fps": fps,
            "frame_sample_digest_count": len(sample_digests),
            "context_actions": list(self.context_actions),
            "context_cycles_observed": len(self.context_actions),
            "context_cycles_required": 3,
            "three_context_cycles_pass": len(self.context_actions) >= 3,
        }
        self.step("mmap_soak_completed", **self.report["soak"])
        if elapsed < self.duration - 1.0:
            raise RuntimeError(f"MMAP soak ended early at {elapsed:.2f}s; requested {self.duration:.2f}s")
        if self.report["counters"]["rpc_errors"]:
            raise RuntimeError(f"MMAP soak had {self.report['counters']['rpc_errors']} gRPC errors")
        if len(self.context_actions) < 3:
            raise RuntimeError(f"only {len(self.context_actions)} Settings/Home context transitions observed")

    def cleanup(self) -> None:
        super().cleanup()
        after = diagnostics_snapshot()
        new_ips = sorted(set(after) - set(self.ips_before))
        related_new_ips = [path for path in new_ips if diagnostic_report_is_engine_related(path)]
        unrelated_new_ips = [path for path in new_ips if path not in related_new_ips]
        exit_code = self.engine_process.poll() if self.engine_process is not None else None
        log_path = self.work / "emulator.log"
        graphics_errors: list[str] = []
        if log_path.is_file():
            graphics_errors = [
                line.strip() for line in log_path.read_text(encoding="utf-8", errors="replace").splitlines()
                if re.search(r"Failed to find ColorBuffer|Failed to bind to texture", line, re.I)
            ]
        self.report["shutdown"] = {
            "engine_exit_code": exit_code,
            "clean_exit_zero": exit_code == 0,
            "new_diagnostic_reports": new_ips,
            "no_new_ips": not new_ips,
            "engine_related_diagnostic_reports": related_new_ips,
            "unrelated_diagnostic_reports": unrelated_new_ips,
            "no_engine_related_ips": not related_new_ips,
        }
        self.report["graphics_log"] = {
            "known_nonfatal_colorbuffer_errors": graphics_errors,
            "known_nonfatal_colorbuffer_error_count": len(graphics_errors),
            "error_free": not graphics_errors,
            "does_not_change_renderer_verdict": True,
        }
        if exit_code != 0:
            self.report.setdefault("errors", []).append(f"engine exit code was {exit_code}, expected 0")
        if related_new_ips:
            self.report.setdefault("errors", []).append(
                f"engine-related macOS diagnostic reports appeared: {related_new_ips}"
            )
        if unrelated_new_ips:
            self.report.setdefault("warnings", []).append(
                f"unrelated macOS diagnostic reports appeared during validation: {unrelated_new_ips}"
            )
        self.record_immutability()
        self.checkpoint()
        self.write_final_report()

    def record_immutability(self) -> None:
        """Record package and source-AVD template hashes after preparation."""

        source_after = system_snapshot(self.source_system)
        canonical_after = system_snapshot(CANONICAL_SYSTEM)
        source_unchanged = bool(self.source_guard_before) and source_after == self.source_guard_before
        canonical_unchanged = bool(self.canonical_guard_before) and canonical_after == self.canonical_guard_before
        self.report["source_immutability_check"] = {
            "system": str(self.source_system),
            "before": self.source_guard_before,
            "after": source_after,
            "source_unchanged": source_unchanged,
            "read_only_source": True,
        }
        self.report["canonical_immutability_check"] = {
            "system": str(CANONICAL_SYSTEM),
            "before": self.canonical_guard_before,
            "after": canonical_after,
            "canonical_unchanged": canonical_unchanged,
            # Keep these names for existing report readers.
            "canonical_manifest_unchanged": canonical_unchanged and (
                self.canonical_guard_before.get("system.json") == canonical_after.get("system.json")
            ),
            "canonical_qemu_unchanged": canonical_unchanged and (
                self.canonical_guard_before.get(QEMU_REL) == canonical_after.get(QEMU_REL)
            ),
        }
        if self.source_avd is not None and self.source_avd_template_before:
            template_after = avd_template_snapshot(self.source_avd)
            template_unchanged = template_after == self.source_avd_template_before
            self.report["source_avd_immutability_check"] = {
                "source_avd": str(self.source_avd),
                "before": self.source_avd_template_before,
                "after": template_after,
                "template_unchanged": template_unchanged,
                "userdata_copied": bool(self.report.get("isolated", {}).get("source_userdata_copied", False)),
                "fresh_avd": self.fresh_avd,
            }
            if not template_unchanged:
                self.report.setdefault("errors", []).append(
                    "source AVD configuration template changed during preparation/validation"
                )
        if not source_unchanged:
            self.report.setdefault("errors", []).append("source managed package changed during preparation/validation")
        if not canonical_unchanged:
            self.report.setdefault("errors", []).append("canonical managed package changed during preparation/validation")

    def write_final_report(self) -> None:
        VALIDATION_OUTPUT.mkdir(parents=True, exist_ok=True)
        self.final_report_path.write_text(json.dumps(self.report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(f"final validation report: {self.final_report_path}", flush=True)

    def run_prepare_only(self) -> int:
        """Prepare and prove a package derivation without starting an engine."""

        try:
            self.prepare()
            self.record_immutability()
            self.report["preparation"] = {
                "completed": True,
                "runtime_started": False,
                "installed": False,
                "output_system": str(self.output_system) if self.output_system is not None else None,
            }
            self.step("preparation_completed_without_runtime", package=str(self.package))
            self.write_final_report()
            return 0 if not self.report.get("errors") else 1
        except Exception as error:
            message = str(error)
            self.report.setdefault("errors", []).append(message[:2000])
            self.step("preparation_failed", error=message[:2000])
            # A requested output path is a publication target, so remove a
            # partial clone on preparation failure while leaving the source
            # package and canonical installation untouched.
            if self.output_system is not None and self.package == self.output_system and os.path.lexists(self.output_system):
                shutil.rmtree(self.output_system, ignore_errors=True)
            self.record_immutability()
            self.report["preparation"] = {
                "completed": False,
                "runtime_started": False,
                "installed": False,
                "output_system": str(self.output_system) if self.output_system is not None else None,
            }
            self.write_final_report()
            return 1

    def run(self) -> int:
        # HardwareSoak.run evaluates its return value before ``finally``;
        # cleanup adds the shutdown/diagnostic verdict, so evaluate errors
        # once more after the parent lifecycle has completed.
        super().run()
        return 0 if not self.report.get("errors") else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--duration", type=float, default=120.0)
    parser.add_argument("--root", type=Path, default=HOME / "Library/Developer/MeoMeoPlayer/GPUValidation")
    parser.add_argument("--console", type=int, default=5672)
    parser.add_argument("--grpc", type=int, default=8672)
    parser.add_argument("--adb", type=int, default=5072)
    parser.add_argument(
        "--source-system",
        type=Path,
        default=CANONICAL_SYSTEM,
        help="read-only managed-system package used as the P1/P2 base (default: canonical installation)",
    )
    parser.add_argument(
        "--output-system",
        type=Path,
        help="exact new managed-system package path; published with an APFS copy-on-write clone",
    )
    parser.add_argument(
        "--patched-qemu",
        type=Path,
        default=PATCHED_QEMU,
        help="signed/native-shutdown QEMU input to place in the derived package",
    )
    parser.add_argument(
        "--native-fix-provenance",
        type=Path,
        help=(
            "exact provenance JSON for a non-default native QEMU artifact; its schema, path, size, "
            "and SHA-256 must bind the --patched-qemu bytes"
        ),
    )
    parser.add_argument(
        "--prepare-only",
        action="store_true",
        help="prepare and prove the package clone without starting QEMU, ADB, or gRPC",
    )
    parser.add_argument(
        "--fresh-avd",
        action="store_true",
        help=(
            "use a new config-only AVD from config.ini/hardware-qemu.ini and let the candidate "
            "system image seed userdata (recommended; no source userdata/snapshots/locks are copied)"
        ),
    )
    args = parser.parse_args()
    if args.duration <= 0:
        parser.error("--duration must be greater than zero")
    if len({args.console, args.console + 1, args.grpc, args.adb}) != 4:
        parser.error("--console/--grpc/--adb must select distinct private ports")
    if args.prepare_only and args.output_system is None:
        parser.error("--prepare-only requires --output-system so the derived package has an explicit publication path")
    required_venv = (ROOT / "RuntimeBridge/.runtime-venv").resolve()
    if not args.prepare_only and required_venv.is_dir() and Path(sys.prefix).resolve() != required_venv:
        print(f"run with {required_venv}/bin/python", file=sys.stderr)
        return 2
    regression = FullGuestRegression(
        args.duration,
        args.root,
        args.console,
        args.grpc,
        args.adb,
        source_system=args.source_system,
        output_system=args.output_system,
        patched_qemu=args.patched_qemu,
        native_fix_provenance=args.native_fix_provenance,
        prepare_only=args.prepare_only,
        fresh_avd=args.fresh_avd,
    )
    return regression.run_prepare_only() if args.prepare_only else regression.run()


if __name__ == "__main__":
    raise SystemExit(main())
