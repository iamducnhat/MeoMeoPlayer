#!/usr/bin/env python3
"""Create a QA-only managed-system package for the GPU0042 backend.

This is a packaging boundary, not a build, installer, VM launcher, or runtime
test.  It consumes the create-only receipt written by
``build-gpu0042-candidate.py`` and the backend named by that receipt, clones
the accepted GPU0041 managed package with APFS copy-on-write, and replaces one
host library while refreshing its explicit GPU identity marker.  The donor,
canonical engine, source checkout, and current managed package are never
modified.

The receipt contract is intentionally separate from the older IOSurface
derive helper.  A GPU0042 receipt is accepted only after its own SDK 27,
strict-signature, Mach-O, 27-export, RTLD_NOW, and input-fingerprint gates
are present and passing.  The resulting package remains QA-only and requires
the explicit ``MEOMEOPLAYER_IOSURFACE=1`` launch opt-in.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import uuid
from typing import Any, Iterable, NoReturn


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
RECEIPT_SCHEMA = "meomeoplayer.android-engine.gpu0042-candidate-build.v1"
DELTA_SCHEMA = "meomeoplayer.android-engine.gpu0042-candidate-system-delta.v1"
HOST_LAYER_SCHEMA = "meomeoplayer.managed-android-host-gpu0042-candidate-reference.v1"
BACKEND_RELATIVE = "emulator/lib64/libgfxstream_backend.dylib"
GPU_MODEL_MARKER_RELATIVE = "emulator/lib64/meomeo-gpu-model.json"
GPU_MODEL_SCHEMA = "meomeoplayer.gpu-model.v1"
GPU_MODEL_BACKEND = "gfxstream"
GPU_MODEL_LIBRARY_RELATIVE = "lib64/libgfxstream_backend.dylib"
GPU_MODEL_OVERRIDES = ("GL_RENDERER", "GL_VENDOR")
HOST_RELATIVE = "provenance/host/managed-host-provenance.json"
CANDIDATE_RECEIPT_RELATIVE = "provenance/host/new0042-gpu-model-candidate-receipt.json"
CANDIDATE_DELTA_RELATIVE = "provenance/host/new0042-gpu-model-candidate-delta.json"
IOSURFACE_ENVIRONMENT = {"MEOMEOPLAYER_IOSURFACE": "1"}
IOSURFACE_OVERRIDE = "MEOMEOPLAYER_IOSURFACE=1"
SUPPORT_ARCHIVE_SCHEMA = "meomeoplayer.android-engine.gpu0042-support-archive-fingerprint.v1"
INPUT_FINGERPRINT_SCHEMA = "meomeoplayer.android-engine.gpu0042-input-fingerprint.v1"
MAX_INVENTORY = 100_000
HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,255}$")


class DeriveError(RuntimeError):
    """A candidate packaging or provenance contract failure."""


CandidateError = DeriveError


def fail(message: str) -> NoReturn:
    raise DeriveError(message)


def absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be an absolute path: {path}")
    spelling = os.fspath(path)
    if "\x00" in spelling or "\\" in spelling:
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(spelling))


def lexists(path: Path) -> bool:
    return os.path.lexists(path)


def regular(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} must be a regular non-symlink file: {path}")
    return path


def directory(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} must be a regular non-symlink directory: {path}")
    return path


def sha256_bytes(payload: bytes) -> str:
    return hashlib.sha256(payload).hexdigest()


def sha256_file(path: Path, label: str = "file") -> str:
    regular(path, label)
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {label} {path}: {exc}")
    return digest.hexdigest()


def require_hash(value: Any, label: str) -> str:
    if not isinstance(value, str) or not HASH_RE.fullmatch(value):
        fail(f"{label} is not a SHA-256 digest")
    return value.lower()


def read_json(path: Path, label: str) -> dict[str, Any]:
    regular(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object: {path}")
    return value


def write_json(path: Path, value: dict[str, Any], mode: int = 0o644) -> None:
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    payload = (json.dumps(value, indent=2, sort_keys=True) + "\n").encode("utf-8")
    try:
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        os.chmod(path, mode)
    except OSError as exc:
        try:
            temporary.unlink()
        except OSError:
            pass
        fail(f"could not write JSON {path}: {exc}")


def ensure_internal_symlink(path: Path, root: Path) -> str:
    try:
        target = os.readlink(path)
    except OSError as exc:
        fail(f"could not read package symlink {path}: {exc}")
    resolved = Path(os.path.realpath(path))
    try:
        resolved.relative_to(Path(os.path.realpath(root)))
    except ValueError:
        fail(f"package symlink escapes the package root: {path} -> {target}")
    if not resolved.exists():
        fail(f"package symlink target is missing: {path} -> {target}")
    return target


def relative_path(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        fail(f"package path escapes root: {path}")


def inventory(root: Path) -> list[dict[str, Any]]:
    """Recompute the managed package inventory, excluding system.json."""

    directory(root, "managed package")
    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in [*dirs, *files]:
            path = current_path / name
            relative = relative_path(path, root)
            if relative == "system.json":
                continue
            if path.is_symlink():
                target = ensure_internal_symlink(path, root)
                target_bytes = target.encode("utf-8")
                entries.append({
                    "path": relative,
                    "kind": "symlink",
                    "size": len(target_bytes),
                    "sha256": sha256_bytes(target_bytes),
                    "target": target,
                })
            elif path.is_file():
                entries.append({
                    "path": relative,
                    "kind": "regular",
                    "size": path.stat().st_size,
                    "sha256": sha256_file(path),
                })
            elif path.is_dir():
                continue
            else:
                fail(f"package contains an unsupported special file: {path}")
            if len(entries) > MAX_INVENTORY:
                fail(f"package inventory exceeds {MAX_INVENTORY} entries")
    return sorted(entries, key=lambda item: item["path"])


def entry_map(entries: Iterable[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {str(entry["path"]): entry for entry in entries}


def validate_manifest(base: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]]]:
    manifest_path = base / "system.json"
    regular(manifest_path, "base system manifest")
    try:
        manifest_bytes = manifest_path.read_bytes()
        manifest = json.loads(manifest_bytes)
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read base system manifest: {exc}")
    if not isinstance(manifest, dict) or manifest.get("schema") != SYSTEM_SCHEMA:
        fail(f"base system manifest does not use {SYSTEM_SCHEMA}")
    if not isinstance(manifest.get("release_id"), str) or not manifest["release_id"]:
        fail("base system manifest has no release_id")
    entries = manifest.get("files")
    if not isinstance(entries, list) or not entries:
        fail("base system manifest has no files inventory")
    if inventory(base) != entries:
        fail("base system inventory does not match system.json before cloning")
    return manifest, manifest_bytes, entries


def validate_gpu_model_marker(
    root: Path,
    expected_backend_sha: str | None = None,
    *,
    label: str = "GPU model marker",
) -> tuple[dict[str, Any], str]:
    """Validate the guest-facing GL identity marker and return its digest.

    The marker is deliberately checked as a separate managed member.  Older
    QA packages can contain a stale backend digest because they predate the
    external GPU0042 replacement; that is a donor condition which this
    create-only derive step repairs in its clone.  The derived package itself
    must always bind the marker to the replacement backend.
    """

    marker_path = root / GPU_MODEL_MARKER_RELATIVE
    marker = read_json(marker_path, label)
    if marker.get("schema") != GPU_MODEL_SCHEMA:
        fail(f"{label} has an unexpected schema")
    if marker.get("backend") != GPU_MODEL_BACKEND:
        fail(f"{label}.backend must be {GPU_MODEL_BACKEND!r}")
    overrides = marker.get("overrides")
    if overrides != list(GPU_MODEL_OVERRIDES):
        fail(f"{label}.overrides must be {list(GPU_MODEL_OVERRIDES)!r}")
    library = marker.get("library")
    if not isinstance(library, dict):
        fail(f"{label} has no library record")
    if library.get("path") != GPU_MODEL_LIBRARY_RELATIVE:
        fail(f"{label}.library.path must be {GPU_MODEL_LIBRARY_RELATIVE}")
    marker_backend_sha = require_hash(library.get("sha256"), f"{label}.library.sha256")
    if expected_backend_sha is not None and marker_backend_sha != require_hash(
        expected_backend_sha, f"{label} expected backend"
    ):
        fail(f"{label}.library.sha256 does not match the derived backend")
    return marker, sha256_file(marker_path, label)


def refresh_gpu_model_marker(
    root: Path,
    backend_sha: str,
) -> tuple[dict[str, Any], str]:
    """Refresh only the backend binding in an existing, validated marker."""

    marker_path = root / GPU_MODEL_MARKER_RELATIVE
    marker, _ = validate_gpu_model_marker(root, label="cloned GPU model marker")
    refreshed = copy.deepcopy(marker)
    refreshed["library"]["sha256"] = require_hash(backend_sha, "candidate backend")
    write_json(marker_path, refreshed)
    return validate_gpu_model_marker(
        root,
        expected_backend_sha=backend_sha,
        label="candidate GPU model marker",
    )


def validate_donor(base: Path) -> tuple[dict[str, Any], bytes, list[dict[str, Any]], dict[str, Any], str]:
    manifest, manifest_bytes, entries = validate_manifest(base)
    base_map = entry_map(entries)
    backend_entry = base_map.get(BACKEND_RELATIVE)
    if not isinstance(backend_entry, dict) or backend_entry.get("kind") != "regular":
        fail("accepted GPU0041 donor does not inventory the exact gfxstream backend")
    backend = regular(base / BACKEND_RELATIVE, "accepted GPU0041 donor backend")
    backend_sha = sha256_file(backend, "accepted GPU0041 donor backend")
    if backend_sha != require_hash(backend_entry.get("sha256"), "donor backend inventory"):
        fail("accepted GPU0041 donor backend hash does not match system.json")
    # Validate the marker's schema and identity contract, but do not require
    # its digest to match the donor backend.  Existing QA packages may carry a
    # stale GPU0041 marker; the derived clone refreshes it atomically below.
    validate_gpu_model_marker(base)
    host_record = manifest.get("host_source_provenance")
    if not isinstance(host_record, dict) or host_record.get("path") != HOST_RELATIVE:
        fail("accepted GPU0041 donor does not bind managed host provenance")
    host_path = base / HOST_RELATIVE
    host = read_json(host_path, "accepted GPU0041 host provenance")
    if host.get("schema") != HOST_SCHEMA:
        fail("accepted GPU0041 host provenance has an unexpected schema")
    if sha256_file(host_path, "accepted GPU0041 host provenance") != require_hash(
        host_record.get("sha256"), "donor host provenance inventory"
    ):
        fail("accepted GPU0041 host provenance hash does not match system.json")
    layer = host.get("derived_gpu_model_0041_layer")
    if not isinstance(layer, dict):
        fail("accepted GPU0041 donor has no derived_gpu_model_0041_layer")
    if layer.get("production_rollout_accepted") is not False:
        fail("accepted GPU0041 donor must remain a non-production candidate")
    recorded_backend = layer.get("backend_sha256")
    if recorded_backend is not None and require_hash(recorded_backend, "GPU0041 layer backend") != backend_sha:
        fail("GPU0041 host provenance backend hash differs from donor")
    return manifest, manifest_bytes, entries, host, backend_sha


def validate_bool_false(record: dict[str, Any], keys: Iterable[str], label: str) -> None:
    for key in keys:
        if key in record and record.get(key) is not False:
            fail(f"{label}.{key} must be false")


def resolve_receipt_backend(receipt: dict[str, Any], receipt_path: Path) -> Path:
    link = receipt.get("link")
    if not isinstance(link, dict) or not isinstance(link.get("path"), str):
        fail("GPU0042 receipt has no link.path")
    path = Path(link["path"]).expanduser()
    if not path.is_absolute():
        # The builder emits an absolute path, but relative paths are resolved
        # only next to the receipt so the packaging boundary remains explicit.
        path = receipt_path.parent / path
    return absolute(path, "GPU0042 receipt link.path")


def validate_sdk27(signature: dict[str, Any], toolchain: dict[str, Any]) -> None:
    sdk = signature.get("VersionSDK")
    sdk_text = str(sdk) if sdk is not None else ""
    # codesign reports 27.0 as 1769472 (0x1b0000); synthetic receipts and
    # future toolchains may report the human-readable value instead.
    if sdk_text not in {"1769472", "27", "27.0", "27.0.0", "macOS 27", "macOS 27.0"}:
        raw_sdk = str(toolchain.get("sdk", ""))
        if not re.search(r"(?:macosx|macOS|sdk)[^0-9]*27(?:\.0)?", raw_sdk, re.I):
            fail("GPU0042 receipt does not prove SDK 27")


def validate_input_fingerprint(receipt: dict[str, Any]) -> dict[str, Any]:
    fence = receipt.get("input_fence")
    if not isinstance(fence, dict):
        fence = receipt.get("input_fingerprint")
    if not isinstance(fence, dict):
        fail("GPU0042 receipt has no input fingerprint fence")
    if fence.get("all_equal") is not True:
        fail("GPU0042 receipt input fingerprint is not all_equal")
    hashes = [fence.get(key) for key in (
        "plan_sha256",
        "before_build_sha256",
        "after_staging_sha256",
        "after_compile_sha256",
        "before_relink_sha256",
        "postlink_sha256",
    )]
    if any(not isinstance(value, str) or not HASH_RE.fullmatch(value) for value in hashes):
        fail("GPU0042 receipt input fingerprint fence is incomplete")
    if len(set(hashes)) != 1:
        fail("GPU0042 receipt input fingerprint hashes drifted")
    contract = fence.get("contract")
    if not isinstance(contract, dict) or contract.get("schema") != INPUT_FINGERPRINT_SCHEMA:
        fail("GPU0042 receipt input fingerprint has an unexpected contract schema")
    # The fence is also the source/preimage boundary.  Requiring these
    # sections prevents a receipt from claiming stable hashes while omitting
    # the source, patch, member, or link records that those hashes cover.
    required_contract_sections = (
        "source_root",
        "source_commit",
        "inventory",
        "preimages",
        "members",
        "link",
    )
    for key in required_contract_sections:
        if key not in contract:
            fail(f"GPU0042 receipt input fingerprint contract has no {key} section")
    if not isinstance(contract.get("source_root"), str) or not contract["source_root"]:
        fail("GPU0042 receipt input fingerprint source_root is invalid")
    if not isinstance(contract.get("source_commit"), str) or not contract["source_commit"]:
        fail("GPU0042 receipt input fingerprint source_commit is invalid")
    for key in ("inventory", "preimages", "members"):
        if not isinstance(contract.get(key), list):
            fail(f"GPU0042 receipt input fingerprint {key} section is invalid")
    if not isinstance(contract.get("link"), dict):
        fail("GPU0042 receipt input fingerprint link section is invalid")
    return {"sha256": hashes[-1], "contract": contract}


def validate_support_archive(receipt: dict[str, Any], input_contract: dict[str, Any]) -> None:
    """Require the GPU0042 v2 fresh-support provenance contract.

    The backend receipt must carry the support archive fingerprint itself.  We
    deliberately validate the recorded contract rather than resolving the
    builder's temporary files, so packaging remains reproducible after the
    build workspace is cleaned up.
    """

    support = receipt.get("support_archive")
    if not isinstance(support, dict) or support.get("schema") != SUPPORT_ARCHIVE_SCHEMA:
        fail("GPU0042 receipt has no support archive v2 fingerprint")
    contract_support = input_contract.get("support_archive")
    if not isinstance(contract_support, dict) or contract_support.get("schema") != SUPPORT_ARCHIVE_SCHEMA:
        fail("GPU0042 input fingerprint has no support archive v2 contract")
    if support.get("replacement_not_historical_restoration") is not True:
        fail("GPU0042 support archive is not marked as a fresh replacement")
    if contract_support.get("replacement_not_historical_restoration") is not True:
        fail("GPU0042 input fingerprint support archive is not marked as a fresh replacement")
    manifest = support.get("manifest")
    if not isinstance(manifest, dict):
        fail("GPU0042 support archive has no manifest fingerprint")
    if manifest.get("kind") != "regular" or manifest.get("role") != "manifest":
        fail("GPU0042 support archive manifest fingerprint is invalid")
    manifest_path = manifest.get("path")
    if not isinstance(manifest_path, str) or not Path(manifest_path).is_absolute():
        fail("GPU0042 support archive manifest path is invalid")
    require_hash(manifest.get("sha256"), "GPU0042 support archive manifest")
    if not isinstance(manifest.get("size_bytes"), int) or manifest["size_bytes"] <= 0:
        fail("GPU0042 support archive manifest size is invalid")
    replacements = support.get("replacements")
    if not isinstance(replacements, list) or len(replacements) != 2:
        fail("GPU0042 support archive must record exactly two fresh replacements")
    roles: set[str] = set()
    for replacement in replacements:
        if not isinstance(replacement, dict):
            fail("GPU0042 support archive replacement record is invalid")
        role = replacement.get("role")
        if role not in {"gl_server", "gles_v2"} or role in roles:
            fail("GPU0042 support archive replacement roles are invalid")
        roles.add(role)
        for record_name in ("fresh_archive", "fresh_receipt"):
            record = replacement.get(record_name)
            if not isinstance(record, dict) or record.get("kind") != "regular" or record.get("role") != record_name:
                fail(f"GPU0042 support archive {record_name} record is invalid")
            record_path = record.get("path")
            if not isinstance(record_path, str) or not Path(record_path).is_absolute():
                fail(f"GPU0042 support archive {record_name} path is invalid")
            require_hash(record.get("sha256"), f"GPU0042 support archive {record_name}")
            if not isinstance(record.get("size_bytes"), int) or record["size_bytes"] <= 0:
                fail(f"GPU0042 support archive {record_name} size is invalid")
    if roles != {"gl_server", "gles_v2"}:
        fail("GPU0042 support archive is missing a required fresh replacement")


def validate_native_identity_lineage(
    receipt: dict[str, Any],
    baseline_candidate: Path,
) -> dict[str, Any]:
    """Require the native GL identity source/object lineage in the receipt.

    GPU0042 is an incremental relink over the GPU0041 identity patch.  The
    receipt must therefore bind the compiled ``render_control.cpp`` member to
    the accepted GPU0041 source tree and that tree must contain the identity
    header used by the implementation.  The object and depfile paths are
    build-staging paths and may have been cleaned, so their recorded hashes and
    compile metadata are checked without pretending the staging directory is
    still available.
    """

    source_root = baseline_candidate / "source"
    render_source = source_root / "hardware/google/gfxstream/host/render_control.cpp"
    identity_header = source_root / "hardware/google/gfxstream/host/include/gfxstream/host/guest_gpu_identity.h"
    regular(render_source, "GPU0042 native identity render_control source")
    regular(identity_header, "GPU0042 native identity header")
    try:
        render_text = render_source.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        fail(f"could not read GPU0042 native identity render_control source: {exc}")
    if "guest_gpu_identity" not in render_text:
        fail("GPU0042 native identity render_control source does not reference guest_gpu_identity")

    overlay = receipt.get("overlay")
    mirrored = overlay.get("mirrored_affected_sources") if isinstance(overlay, dict) else None
    if not isinstance(mirrored, list):
        fail("GPU0042 receipt has no native identity overlay source lineage")
    render_record = next(
        (
            item
            for item in mirrored
            if isinstance(item, dict)
            and item.get("member") == "render_control.cpp.o"
            and item.get("path") == "host/render_control.cpp"
        ),
        None,
    )
    if not isinstance(render_record, dict):
        fail("GPU0042 receipt has no render_control.cpp native identity overlay record")
    source_value = render_record.get("source")
    if not isinstance(source_value, str) or not Path(source_value).is_absolute():
        fail("GPU0042 native identity overlay source path is invalid")
    recorded_source = Path(source_value).expanduser()
    if Path(os.path.realpath(recorded_source)) != Path(os.path.realpath(render_source)):
        fail("GPU0042 native identity overlay source is outside the accepted baseline candidate")
    if require_hash(render_record.get("sha256"), "GPU0042 native identity source") != sha256_file(
        render_source, "GPU0042 native identity render_control source"
    ):
        fail("GPU0042 native identity source hash differs from the accepted baseline")
    if not isinstance(render_record.get("size_bytes"), int) or render_record["size_bytes"] != render_source.stat().st_size:
        fail("GPU0042 native identity source size differs from the accepted baseline")

    compile_results = receipt.get("compile_results")
    if not isinstance(compile_results, list):
        fail("GPU0042 receipt has no native identity compile results")
    compile_record = next(
        (item for item in compile_results if isinstance(item, dict) and item.get("member") == "render_control.cpp.o"),
        None,
    )
    if not isinstance(compile_record, dict):
        fail("GPU0042 receipt has no compiled render_control.cpp native identity member")
    if compile_record.get("status") != "compiled":
        fail("GPU0042 render_control.cpp native identity member was not compiled")
    if compile_record.get("architecture") != "arm64":
        fail("GPU0042 render_control.cpp native identity member is not arm64")
    require_hash(compile_record.get("object_sha256"), "GPU0042 native identity object")
    require_hash(compile_record.get("depfile_sha256"), "GPU0042 native identity depfile")
    if not isinstance(compile_record.get("object_size_bytes"), int) or compile_record["object_size_bytes"] <= 0:
        fail("GPU0042 native identity object size is invalid")
    if not isinstance(compile_record.get("depfile_size_bytes"), int) or compile_record["depfile_size_bytes"] <= 0:
        fail("GPU0042 native identity depfile size is invalid")

    depfile_contract = receipt.get("depfile_contract")
    if not isinstance(depfile_contract, dict):
        fail("GPU0042 receipt has no native identity depfile contract")
    if depfile_contract.get("all_10_postimages_used") is not True:
        fail("GPU0042 native identity depfile contract does not use all postimages")
    if not isinstance(depfile_contract.get("compiled_member_count"), int) or depfile_contract["compiled_member_count"] < 14:
        fail("GPU0042 native identity depfile contract has an incomplete compiled member count")
    depfiles = depfile_contract.get("depfiles")
    render_depfile = next(
        (
            item
            for item in depfiles
            if isinstance(item, dict)
            and item.get("member") == "render_control.cpp.o"
            and item.get("source") == "host/render_control.cpp"
        ),
        None,
    ) if isinstance(depfiles, list) else None
    if not isinstance(render_depfile, dict):
        fail("GPU0042 native identity depfile contract has no render_control.cpp member")
    require_hash(render_depfile.get("sha256"), "GPU0042 native identity depfile contract")
    return {
        "source_path": render_source.as_posix(),
        "source_sha256": sha256_file(render_source, "GPU0042 native identity render_control source"),
        "identity_header_path": identity_header.as_posix(),
        "identity_header_sha256": sha256_file(identity_header, "GPU0042 native identity header"),
        "member": "render_control.cpp.o",
        "object_sha256": require_hash(compile_record.get("object_sha256"), "GPU0042 native identity object"),
        "depfile_sha256": require_hash(compile_record.get("depfile_sha256"), "GPU0042 native identity depfile"),
    }


def validate_receipt(
    receipt_path: Path,
    donor_backend_sha: str,
) -> tuple[dict[str, Any], Path, str, dict[str, Any], dict[str, Any]]:
    receipt = read_json(receipt_path, "GPU0042 candidate receipt")
    if receipt.get("schema") != RECEIPT_SCHEMA:
        fail(f"GPU0042 receipt schema is not {RECEIPT_SCHEMA}")
    if receipt.get("status") != "built_candidate_external_incremental":
        fail("GPU0042 receipt is not a verified external incremental build")
    if receipt.get("scope_status") != "candidate_only_not_installed":
        fail("GPU0042 receipt is not candidate_only_not_installed")
    if receipt.get("candidate") != "GPU0042":
        fail("GPU0042 receipt names another candidate")
    validate_bool_false(
        receipt,
        ("installed", "installation_performed", "runtime_launch", "vm_modified", "adb_performed", "gui_performed", "production_rollout_accepted", "software_rendering_fallback"),
        "GPU0042 receipt",
    )

    verification = receipt.get("verification")
    if not isinstance(verification, dict):
        fail("GPU0042 receipt has no verification record")
    required_passes = (
        "adhoc_codesign_strict_verify",
        "macho_load_command_contract",
        "rtld_now_dlsym",
        "input_fence_all_equal",
    )
    for key in required_passes:
        if verification.get(key) is not True:
            fail(f"GPU0042 receipt verification.{key} is not true")
    validate_bool_false(
        verification,
        ("full_engine_build", "vm_adb_gui_performed", "installed", "software_rendering_fallback", "runtime_launch", "installation_performed"),
        "GPU0042 receipt verification",
    )

    link = receipt.get("link")
    if not isinstance(link, dict) or link.get("status") != "verified":
        fail("GPU0042 receipt link is not verified")
    candidate = resolve_receipt_backend(receipt, receipt_path)
    regular(candidate, "GPU0042 receipt candidate backend")
    candidate_sha = sha256_file(candidate, "GPU0042 candidate backend")
    if candidate_sha != require_hash(link.get("sha256"), "GPU0042 receipt link.sha256"):
        fail("GPU0042 candidate backend differs from receipt")

    source_inputs = receipt.get("source_inputs")
    if not isinstance(source_inputs, dict) or not isinstance(source_inputs.get("baseline_candidate"), str):
        fail("GPU0042 receipt has no baseline candidate source input")
    baseline_candidate = absolute(source_inputs["baseline_candidate"], "GPU0042 baseline candidate")
    baseline_candidates = [
        baseline_candidate / "build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib",
        baseline_candidate / "emulator/lib64/libgfxstream_backend.dylib",
    ]
    baseline_path = next((path for path in baseline_candidates if lexists(path)), None)
    if baseline_path is None:
        fail("GPU0042 receipt baseline candidate has no GPU0041 backend")
    regular(baseline_path, "GPU0042 build baseline backend")
    build_baseline_sha = sha256_file(baseline_path, "GPU0042 build baseline backend")
    if build_baseline_sha != donor_backend_sha:
        fail("GPU0042 build baseline backend differs from accepted donor")
    explicit_baseline = (
        receipt.get("baseline_backend_sha256")
        or source_inputs.get("baseline_backend_sha256")
        or link.get("baseline_sha256")
    )
    if explicit_baseline is not None and require_hash(explicit_baseline, "GPU0042 baseline backend") != donor_backend_sha:
        fail("GPU0042 receipt baseline backend hash differs from accepted donor")
    native_identity_lineage = validate_native_identity_lineage(receipt, baseline_candidate)

    signature = link.get("signature")
    if not isinstance(signature, dict):
        fail("GPU0042 receipt link has no signature contract")
    if signature.get("strict_verify") is not True or str(signature.get("signing", "")).lower() not in {"adhoc", "ad-hoc"}:
        fail("GPU0042 receipt does not prove strict ad-hoc signing")
    signature_details = signature.get("signature")
    if not isinstance(signature_details, dict) or str(signature_details.get("Signature", "")).lower() not in {"adhoc", "ad-hoc"}:
        fail("GPU0042 receipt signature details are not ad-hoc")
    validate_sdk27(signature_details, receipt.get("toolchain") if isinstance(receipt.get("toolchain"), dict) else {})
    if str(signature.get("architecture", "")) not in {"arm64", "darwin_aarch64", "Mach-O thin (arm64)"}:
        fail("GPU0042 receipt candidate is not arm64 Mach-O")
    exports = signature.get("exports")
    if not isinstance(exports, list) or len(exports) != 27 or len(set(exports)) != 27:
        fail("GPU0042 receipt does not prove the required 27 exports")
    loads = signature.get("load_commands")
    if not isinstance(loads, dict):
        fail("GPU0042 receipt has no Mach-O load-command contract")
    code_signature = loads.get("code_signature")
    if not isinstance(code_signature, dict) or int(code_signature.get("datasize", 0)) <= 0:
        fail("GPU0042 receipt has no embedded Mach-O code signature")
    if loads.get("id_dylib") not in {None, "@rpath/libgfxstream_backend.dylib"}:
        fail("GPU0042 receipt LC_ID_DYLIB is outside the backend contract")
    validate_input = validate_input_fingerprint(receipt)
    validate_support_archive(receipt, validate_input["contract"])

    rtld = link.get("rtld_now_probe")
    if not isinstance(rtld, dict) or rtld.get("status") != "pass" or rtld.get("load") != "RTLD_NOW" or rtld.get("scope") != "RTLD_LOCAL" or rtld.get("missing") not in ([], None):
        fail("GPU0042 receipt RTLD_NOW/RTLD_LOCAL probe did not pass")
    if isinstance(rtld.get("found_count"), int) and rtld["found_count"] < 27:
        fail("GPU0042 receipt RTLD probe did not resolve the required exports")
    if require_hash(link.get("sha256"), "GPU0042 receipt link.sha256") != candidate_sha:
        fail("GPU0042 candidate hash changed during receipt validation")
    return receipt, candidate, candidate_sha, validate_input, native_identity_lineage


def apfs_clone(base: Path, staging: Path) -> None:
    """Create an APFS COW clone; byte-copy fallback is deliberately forbidden."""

    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if lexists(staging):
        fail(f"candidate staging path already exists: {staging}")
    result = subprocess.run(
        ["/bin/cp", "-cR", str(base), str(staging)],
        check=False,
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        fail(f"APFS copy-on-write clone failed: {detail}")
    directory(staging, "APFS clone")


def verify_changed_paths(
    base_entries: list[dict[str, Any]],
    candidate_entries: list[dict[str, Any]],
) -> None:
    base_map = entry_map(base_entries)
    candidate_map = entry_map(candidate_entries)
    allowed_changed = {BACKEND_RELATIVE, GPU_MODEL_MARKER_RELATIVE, HOST_RELATIVE}
    allowed_added = {CANDIDATE_RECEIPT_RELATIVE, CANDIDATE_DELTA_RELATIVE}
    missing = sorted(set(base_map) - set(candidate_map))
    if missing:
        fail(f"candidate lost donor inventory entries: {missing[:5]}")
    unexpected = sorted(set(candidate_map) - set(base_map) - allowed_added)
    if unexpected:
        fail(f"candidate has unexpected new inventory entries: {unexpected[:5]}")
    for path, base_entry in base_map.items():
        if path in allowed_changed:
            continue
        if candidate_map[path] != base_entry:
            fail(f"candidate changed an unapproved donor entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = absolute(args.base_system, "accepted GPU0041 donor")
    receipt_path = absolute(args.candidate_receipt, "GPU0042 candidate receipt")
    output = absolute(args.output, "GPU0042 candidate output")
    if not RELEASE_RE.fullmatch(str(args.release_id)):
        fail(f"release ID contains unsafe characters: {args.release_id!r}")
    directory(base, "accepted GPU0041 donor")
    regular(receipt_path, "GPU0042 candidate receipt")
    if output == base or base in output.parents or output in base.parents:
        fail("candidate output must not overlap the accepted donor")
    if lexists(output):
        fail(f"candidate output already exists; packaging is create-only: {output}")

    manifest, manifest_bytes, base_entries, base_host, base_backend_sha = validate_donor(base)
    _, base_marker_sha = validate_gpu_model_marker(base, label="donor GPU model marker")
    receipt, staged_backend, candidate_backend_sha, input_fingerprint, native_identity_lineage = validate_receipt(
        receipt_path, base_backend_sha
    )
    base_manifest_sha = sha256_bytes(manifest_bytes)
    output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    published = False
    try:
        apfs_clone(base, staging)
        if inventory(staging) != base_entries:
            fail("APFS clone changed the donor inventory before replacement")
        cloned_backend = regular(staging / BACKEND_RELATIVE, "cloned donor backend")
        if sha256_file(cloned_backend, "cloned donor backend") != base_backend_sha:
            fail("APFS clone changed the donor backend before replacement")
        shutil.copy2(staged_backend, cloned_backend)
        if cloned_backend.is_symlink() or not cloned_backend.is_file():
            fail("candidate backend replacement is not a regular file")
        if sha256_file(cloned_backend, "candidate backend") != candidate_backend_sha:
            fail("candidate backend copy does not match the GPU0042 receipt")
        _, candidate_marker_sha = refresh_gpu_model_marker(staging, candidate_backend_sha)

        candidate_receipt = staging / CANDIDATE_RECEIPT_RELATIVE
        if lexists(candidate_receipt):
            fail(f"reserved GPU0042 receipt path already exists: {CANDIDATE_RECEIPT_RELATIVE}")
        shutil.copy2(receipt_path, candidate_receipt)
        os.chmod(candidate_receipt, 0o600)
        candidate_receipt_sha = sha256_file(candidate_receipt, "copied GPU0042 receipt")

        host_path = staging / HOST_RELATIVE
        host = copy.deepcopy(base_host)
        layer = {
            "schema": HOST_LAYER_SCHEMA,
            "release_id": str(args.release_id),
            "base_release_id": manifest["release_id"],
            "base_manifest_sha256": base_manifest_sha,
            "base_host_provenance_sha256": sha256_file(base / HOST_RELATIVE, "donor host provenance"),
            "base_backend_path": BACKEND_RELATIVE,
            "base_backend_sha256": base_backend_sha,
            "base_gpu_model_marker_path": GPU_MODEL_MARKER_RELATIVE,
            "base_gpu_model_marker_sha256": base_marker_sha,
            "derived_backend_path": BACKEND_RELATIVE,
            "derived_backend_sha256": candidate_backend_sha,
            "derived_gpu_model_marker_path": GPU_MODEL_MARKER_RELATIVE,
            "derived_gpu_model_marker_sha256": candidate_marker_sha,
            "derived_gpu_model_marker_library_sha256": candidate_backend_sha,
            "native_identity_lineage": native_identity_lineage,
            "candidate_receipt_path": CANDIDATE_RECEIPT_RELATIVE,
            "candidate_receipt_sha256": candidate_receipt_sha,
            "delta_provenance_path": CANDIDATE_DELTA_RELATIVE,
            "input_fingerprint_sha256": input_fingerprint["sha256"],
            "diagnostics_environment": dict(IOSURFACE_ENVIRONMENT),
            "host_gpu_required": True,
            "software_rendering_fallback": False,
            "runtime_verified": False,
            "installation_performed": False,
            "runtime_launch": False,
            "guest_preserved": True,
            "qa_only": True,
            "production_rollout_accepted": False,
        }
        host["derived_gpu_model_0042_layer"] = layer
        write_json(host_path, host)
        candidate_host_sha = sha256_file(host_path, "candidate host provenance")

        delta = {
            "schema": DELTA_SCHEMA,
            "status": "candidate_only_not_installed",
            "release_id": str(args.release_id),
            "base_release_id": manifest["release_id"],
            "base_system": {
                "path": str(base),
                "manifest_sha256": base_manifest_sha,
                "host_provenance_sha256": sha256_file(base / HOST_RELATIVE, "donor host provenance"),
                "backend_path": BACKEND_RELATIVE,
                "backend_sha256": base_backend_sha,
            },
            "candidate_backend": {
                "path": BACKEND_RELATIVE,
                "sha256": candidate_backend_sha,
                "bytes": cloned_backend.stat().st_size,
            },
            "candidate_gpu_model_marker": {
                "path": GPU_MODEL_MARKER_RELATIVE,
                "sha256": candidate_marker_sha,
                "schema": GPU_MODEL_SCHEMA,
                "backend": GPU_MODEL_BACKEND,
                "overrides": list(GPU_MODEL_OVERRIDES),
                "library_path": GPU_MODEL_LIBRARY_RELATIVE,
                "library_sha256": candidate_backend_sha,
                "base_sha256": base_marker_sha,
            },
            "native_identity_lineage": native_identity_lineage,
            "candidate_receipt": {
                "path": CANDIDATE_RECEIPT_RELATIVE,
                "sha256": candidate_receipt_sha,
                "schema": RECEIPT_SCHEMA,
                "external_receipt_path": str(receipt_path),
                "candidate_root": receipt.get("candidate_root"),
                "input_fingerprint_sha256": input_fingerprint["sha256"],
            },
            "clone": {
                "method": "cp -cR (APFS copy-on-write clone)",
                "base_package_path": str(base),
                "base_manifest_sha256": base_manifest_sha,
                "base_guest_unchanged": True,
                "canonical_package_mutated": False,
            },
            "changed_paths": [
                BACKEND_RELATIVE,
                GPU_MODEL_MARKER_RELATIVE,
                HOST_RELATIVE,
                CANDIDATE_RECEIPT_RELATIVE,
                CANDIDATE_DELTA_RELATIVE,
                "system.json",
            ],
            "candidate_host_provenance": {
                "path": HOST_RELATIVE,
                "base_sha256": sha256_file(base / HOST_RELATIVE, "donor host provenance"),
                "candidate_sha256": candidate_host_sha,
            },
            "policy": {
                "canonical_system_mutated": False,
                "canonical_receipts_mutated": False,
                "base_engine_lineage_preserved": True,
                "base_guest_preserved": True,
                "guest_files_changed": False,
                "host_gpu_required": True,
                "software_rendering_fallback": False,
                "production_rollout_accepted": False,
                "installation_performed": False,
                "runtime_launched": False,
                "vm_started": False,
                "adb_used": False,
                "gui_used": False,
            },
            "qa_gate": {
                "production_rollout": False,
                "environment": dict(IOSURFACE_ENVIRONMENT),
                "override": IOSURFACE_OVERRIDE,
            },
            "limitations": [
                "GPU0042 is an external incremental host backend candidate, not a full release build",
                "the shared source/build checkout and accepted donor were not modified",
                "runtime QA, VM launch, ADB, installation, and promotion are separate steps",
            ],
        }
        delta_path = staging / CANDIDATE_DELTA_RELATIVE
        if lexists(delta_path):
            fail(f"reserved GPU0042 delta path already exists: {CANDIDATE_DELTA_RELATIVE}")
        write_json(delta_path, delta)
        delta_sha = sha256_file(delta_path, "GPU0042 candidate delta")

        candidate_entries = inventory(staging)
        verify_changed_paths(base_entries, candidate_entries)
        candidate_map = entry_map(candidate_entries)
        if candidate_map[BACKEND_RELATIVE]["sha256"] != candidate_backend_sha:
            fail("candidate inventory does not bind the GPU0042 backend hash")
        if candidate_map[GPU_MODEL_MARKER_RELATIVE]["sha256"] != candidate_marker_sha:
            fail("candidate inventory does not bind the GPU0042 GPU model marker hash")
        if candidate_map[HOST_RELATIVE]["sha256"] != candidate_host_sha:
            fail("candidate inventory does not bind the GPU0042 host provenance hash")
        if candidate_map[CANDIDATE_RECEIPT_RELATIVE]["sha256"] != candidate_receipt_sha:
            fail("candidate inventory does not bind the copied GPU0042 receipt")

        final_manifest = copy.deepcopy(manifest)
        final_manifest["release_id"] = str(args.release_id)
        final_manifest["host_source_provenance"] = {
            "path": HOST_RELATIVE,
            "sha256": candidate_host_sha,
        }
        final_manifest["files"] = candidate_entries
        write_json(staging / "system.json", final_manifest)
        final_manifest_sha = sha256_file(staging / "system.json", "candidate system manifest")
        if inventory(staging) != candidate_entries:
            fail("candidate inventory changed while writing system.json")
        if sha256_file(staging / HOST_RELATIVE, "candidate host provenance") != candidate_host_sha:
            fail("candidate host provenance changed after manifest write")
        if sha256_file(staging / CANDIDATE_DELTA_RELATIVE, "candidate delta") != delta_sha:
            fail("candidate delta changed after manifest write")
        if lexists(output):
            fail(f"candidate output appeared while staging; refusing replacement: {output}")
        os.replace(staging, output)
        published = True
        return {
            "status": "staged_candidate_only_not_installed",
            "package": str(output),
            "release_id": str(args.release_id),
            "manifest": str(output / "system.json"),
            "manifest_sha256": final_manifest_sha,
            "base_manifest_sha256": base_manifest_sha,
            "backend_path": BACKEND_RELATIVE,
            "gpu_model_marker_path": GPU_MODEL_MARKER_RELATIVE,
            "base_backend_sha256": base_backend_sha,
            "candidate_backend_sha256": candidate_backend_sha,
            "base_gpu_model_marker_sha256": base_marker_sha,
            "candidate_gpu_model_marker_sha256": candidate_marker_sha,
            "candidate_receipt": str(output / CANDIDATE_RECEIPT_RELATIVE),
            "candidate_receipt_sha256": candidate_receipt_sha,
            "candidate_delta": str(output / CANDIDATE_DELTA_RELATIVE),
            "candidate_delta_sha256": delta_sha,
            "host_provenance": str(output / HOST_RELATIVE),
            "host_provenance_sha256": candidate_host_sha,
            "inventory_entries": len(candidate_entries),
            "production_rollout_accepted": False,
            "native_iosurface_qa_override": IOSURFACE_OVERRIDE,
            "canonical_mutated": False,
            "installation_performed": False,
            "runtime_launched": False,
        }
    finally:
        if not published and lexists(staging):
            shutil.rmtree(staging)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", required=True, type=Path)
    parser.add_argument("--candidate-receipt", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--release-id", required=True)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    try:
        args = parse_args(sys.argv[1:] if argv is None else argv)
        print(json.dumps(derive(args), indent=2, sort_keys=True))
        return 0
    except DeriveError as exc:
        print(f"derive-gpu0042-candidate-system.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
