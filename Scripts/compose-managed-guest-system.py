#!/usr/bin/env python3
"""Compose a create-only managed system from a host and a fresh guest.

The host input supplies the Darwin engine, ADB, host provenance, and every
non-guest byte.  The guest input supplies the complete Android guest prefixes,
including the new seed ``userdata.img``.  This is intentionally a composition
primitive, not an installer, VM launcher, or upgrade helper.

The two inputs are validated with the existing managed-package validator before
any copy starts.  A new ``system.json`` and a composition provenance record are
written in a private staging directory and published with one rename.  The
source packages are checked again before publication so a source mutation
cannot be silently bound to the output.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import sys
import uuid
from typing import Any, Mapping


ROOT = Path(__file__).resolve().parents[1]
VALIDATOR_PATH = ROOT / "Scripts" / "validate-managed-guest-upgrade-clone.py"
PACKAGER_PATH = ROOT / "Scripts" / "package-meomeo-system.py"
MANAGED_SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
GUEST_PREFIXES = ("system-images/", "provenance/guest/")
GUEST_PROVENANCE_REL = "provenance/guest/managed-guest-provenance.json"
HOST_PROVENANCE_REL = "provenance/host/managed-host-provenance.json"
COMPOSITION_REL = "provenance/guest/managed-guest-composition.json"
COMPOSITION_SCHEMA = "meomeoplayer.managed-android-guest-composition.v1"
RELEASE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")


def _load_validator() -> Any:
    spec = importlib.util.spec_from_file_location("managed_guest_validator", VALIDATOR_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load managed package validator: {VALIDATOR_PATH}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_validator = _load_validator()


def _load_packager() -> Any:
    """Load the reviewed package copy primitives without duplicating them."""

    spec = importlib.util.spec_from_file_location("managed_system_packager", PACKAGER_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load managed system packager: {PACKAGER_PATH}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_packager = _load_packager()
COPY_MODE_BYTE_COPY = _packager.COPY_MODE_BYTE_COPY
COPY_MODE_REQUIRED_CLONE = _packager.COPY_MODE_REQUIRED_CLONE
COPY_MODES = _packager.COPY_MODES
CLONE_THRESHOLD_BYTES = _packager.CLONE_THRESHOLD_BYTES


class CompositionError(RuntimeError):
    """A composition invariant failed."""


def fail(message: str) -> "NoReturn":
    raise CompositionError(message)


def _sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def _inventory_digest(entries: list[dict[str, Any]]) -> str:
    encoded = json.dumps(entries, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return _sha256_bytes(encoded)


def _real_directory(value: Path, label: str) -> Path:
    value = value.expanduser()
    if not value.is_absolute():
        fail(f"{label} must be an absolute path: {value}")
    if value.is_symlink() or not value.is_dir():
        fail(f"{label} must be an existing real directory: {value}")
    return value.resolve(strict=True)


def _absolute_output(value: Path, forbidden_roots: Mapping[str, Path] | None = None) -> Path:
    value = value.expanduser()
    if not value.is_absolute():
        fail(f"output must be an absolute path: {value}")
    output = Path(os.path.abspath(value))
    if os.path.lexists(output):
        fail(f"output already exists: {output}")
    try:
        # ``strict=False`` still resolves every existing parent symlink.  This
        # closes the alias case where a lexical path looks private but lands
        # under Documents or an input package.
        resolved = output.resolve(strict=False)
    except (OSError, RuntimeError) as error:
        fail(f"cannot resolve output parent aliases: {output}: {error}")
    if any(part == "Documents" for part in (*output.parts, *resolved.parts)):
        fail(f"output must be outside every Documents directory: {resolved}")
    for label, root in (forbidden_roots or {}).items():
        root_resolved = root.resolve(strict=True)
        if _within(resolved, root_resolved) or _within(root_resolved, resolved):
            fail(f"output resolves into or over {label}: {resolved} / {root_resolved}")
    return output


def _within(path: Path, parent: Path) -> bool:
    try:
        path.resolve(strict=False).relative_to(parent.resolve(strict=False))
        return True
    except ValueError:
        return False


def _reject_overlap(output: Path, label: str, source: Path) -> None:
    if _within(output, source) or _within(source, output):
        fail(f"output overlaps {label}: {output} / {source}")


def _load_package(path: Path, label: str) -> dict[str, Any]:
    try:
        return _validator.validate_package(path, label)
    except Exception as error:
        if isinstance(error, CompositionError):
            raise
        fail(f"{label} failed managed-package validation: {error}")


def _source_snapshot(info: Mapping[str, Any]) -> dict[str, Any]:
    entries = list(info["inventory"])
    return {
        "path": info["path"],
        "manifest_sha256": info["manifest_sha256"],
        "inventory_sha256": _inventory_digest(entries),
        "inventory_entries": len(entries),
    }


def _source_snapshot_path(path: Path, label: str) -> dict[str, Any]:
    manifest = path / "system.json"
    if manifest.is_symlink() or not manifest.is_file():
        fail(f"{label} lost its regular system.json while composing")
    try:
        entries = _validator.inventory(path)
    except Exception as error:
        fail(f"{label} cannot be inventoried after staging: {error}")
    return {
        "path": str(path),
        "manifest_sha256": _validator.sha256(manifest),
        "inventory_sha256": _inventory_digest(entries),
        "inventory_entries": len(entries),
    }


def _verify_sources_unchanged(
    host_path: Path,
    guest_path: Path,
    host_before: Mapping[str, Any],
    guest_before: Mapping[str, Any],
) -> dict[str, Any]:
    before_snapshots = {
        "host": _source_snapshot(host_before),
        "guest": _source_snapshot(guest_before),
    }
    after_snapshots = {
        "host": _source_snapshot_path(host_path, "host system"),
        "guest": _source_snapshot_path(guest_path, "guest system"),
    }
    for label in ("host", "guest"):
        if before_snapshots[label] != after_snapshots[label]:
            fail(f"{label} source changed while composing")
    return {
        "unchanged": True,
        "before": before_snapshots,
        "after": after_snapshots,
    }


def _compare_family(host: Mapping[str, Any], guest: Mapping[str, Any]) -> None:
    identity_fields = ("product", "product_id", "variant", "abi", "api_level")
    for field in identity_fields:
        host_value = host["identity"].get(field)
        guest_value = guest["identity"].get(field)
        if host_value != guest_value:
            fail(f"host/guest identity mismatch for {field}: {host_value!r} != {guest_value!r}")
    for field in ("source_tag", "manifest_commit", "goldfish_commit"):
        host_value = host.get(field)
        guest_value = guest.get(field)
        if host_value != guest_value:
            fail(f"host/guest Android family mismatch for {field}: {host_value!r} != {guest_value!r}")


def _require_candidate_host(host: Mapping[str, Any]) -> None:
    layer = host["host_provenance"].get("derived_iosurface_transport_layer")
    if not isinstance(layer, dict):
        fail("host candidate has no derived_iosurface_transport_layer")
    if layer.get("production_rollout_accepted") is not False:
        fail("host derived IOSurface layer must already have production_rollout_accepted=false")


def _copy_entry(
    source: Path,
    destination: Path,
    source_root: Path,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> None:
    """Copy one validated tree entry without following external symlinks."""

    copy_mode = _packager.validate_copy_mode(copy_mode)
    destination.parent.mkdir(parents=True, exist_ok=True)
    if source.is_symlink():
        target = os.readlink(source)
        resolved = (source.parent / target).resolve(strict=False)
        if not _within(resolved, source_root) or not os.path.lexists(resolved):
            fail(f"source symlink escapes package: {source} -> {target}")
        destination.symlink_to(target, target_is_directory=source.is_dir())
        return
    if source.is_dir():
        destination.mkdir(mode=source.stat().st_mode & 0o777, exist_ok=False)
        for child in sorted(source.iterdir(), key=lambda path: path.name):
            _copy_entry(child, destination / child.name, source_root, copy_mode, copy_report)
        return
    if source.is_file():
        source_stat = source.stat()
        if copy_mode == COPY_MODE_REQUIRED_CLONE and source_stat.st_size >= CLONE_THRESHOLD_BYTES:
            try:
                # This is the same reviewed clonefile(2) primitive used by
                # the package builder.  It fails closed; there is no cp or
                # byte-copy fallback in required-clone mode.
                _packager.clone_regular_file(source, destination, "managed-system composition")
            except _packager.PackagingError as error:
                fail(str(error))
            _packager.record_regular_copy(copy_report, "clonefile")
        else:
            shutil.copyfile(source, destination)
            _packager.record_regular_copy(copy_report, "byte_copy")
        os.chmod(destination, source_stat.st_mode & 0o777 or 0o644)
        os.utime(destination, ns=(source_stat.st_atime_ns, source_stat.st_mtime_ns))
        return
    fail(f"unsupported source entry: {source}")


def _copy_tree_contents(
    source: Path,
    destination: Path,
    source_root: Path,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> None:
    copy_mode = _packager.validate_copy_mode(copy_mode)
    if source.is_symlink() or not source.is_dir():
        fail(f"guest replacement prefix is not a real directory: {source}")
    destination.mkdir(parents=True, exist_ok=True)
    for child in sorted(source.iterdir(), key=lambda path: path.name):
        target = destination / child.name
        if os.path.lexists(target):
            _remove_entry(target)
        _copy_entry(child, target, source_root, copy_mode, copy_report)


def _remove_entry(path: Path) -> None:
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.is_dir():
        shutil.rmtree(path)
    elif os.path.lexists(path):
        fail(f"unsupported staging entry: {path}")


def _clone_host_tree(
    source: Path,
    destination: Path,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> str:
    """Copy the host tree under the selected, recorded copy policy."""

    copy_mode = _packager.validate_copy_mode(copy_mode)
    destination.mkdir(mode=0o700)
    for child in sorted(source.iterdir(), key=lambda path: path.name):
        _copy_entry(child, destination / child.name, source, copy_mode, copy_report)
    return "clonefile(2)" if copy_mode == COPY_MODE_REQUIRED_CLONE else "byte-copy"


def _replace_guest_prefixes(
    staging: Path,
    guest: Path,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> None:
    copy_mode = _packager.validate_copy_mode(copy_mode)
    for relative in GUEST_PREFIXES:
        relative_path = Path(relative.rstrip("/"))
        existing = staging / relative_path
        if os.path.lexists(existing):
            _remove_entry(existing)
        _copy_tree_contents(guest / relative_path, staging / relative_path, guest, copy_mode, copy_report)


def _guest_entries(info: Mapping[str, Any]) -> dict[str, dict[str, Any]]:
    return {
        row["path"]: row
        for row in info["inventory"]
        if any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)
    }


def _non_guest_entries(info: Mapping[str, Any]) -> dict[str, dict[str, Any]]:
    return {
        row["path"]: row
        for row in info["inventory"]
        if not any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)
    }


def _assert_host_bytes_preserved(staging: Path, host: Mapping[str, Any]) -> dict[str, Any]:
    output_entries = {
        row["path"]: row
        for row in _validator.inventory(staging)
        if not any(row["path"].startswith(prefix) for prefix in GUEST_PREFIXES)
    }
    expected = _non_guest_entries(host)
    if output_entries != expected:
        missing = sorted(set(expected) - set(output_entries))
        added = sorted(set(output_entries) - set(expected))
        changed = sorted(path for path in set(expected) & set(output_entries) if expected[path] != output_entries[path])
        fail(f"host bytes changed outside guest prefixes; missing={missing[:5]} added={added[:5]} changed={changed[:5]}")
    host_path = Path(host["path"])
    staging_path = staging
    for relative in (host["host_path"], host["host_provenance"].get("engine_path"), "platform-tools/adb"):
        if not isinstance(relative, str):
            continue
        # host_path is absolute; the other two values are package-relative.
        if relative.startswith(str(host_path)):
            continue
        source = host_path / relative
        target = staging_path / relative
        if source.is_file() and target.is_file() and _validator.sha256(source) != _validator.sha256(target):
            fail(f"host byte preservation failed for {relative}")
    return {
        "unchanged": True,
        "non_guest_inventory_sha256": _inventory_digest(list(expected.values())),
        "non_guest_entries": len(expected),
        "engine_path": host["host_provenance"].get("engine_path"),
        "adb_path": "platform-tools/adb" if (host_path / "platform-tools/adb").is_file() else None,
    }


def _role_hashes(info: Mapping[str, Any]) -> dict[str, str]:
    return {name: info["image_hashes"][name] for name in ("kernel", "ramdisk", "system", "vendor", "userdata")}


def _composition_record(
    *,
    release_id: str,
    host: Mapping[str, Any],
    guest: Mapping[str, Any],
    sources: Mapping[str, Any],
    changed_paths: list[str],
    host_preservation: Mapping[str, Any],
    staging_inventory_count: int,
    copied_guest_paths: list[str],
    removed_guest_paths: list[str],
    copy_strategy: Mapping[str, Any],
) -> dict[str, Any]:
    userdata_rel = _validator.IMAGE_REL["userdata"]
    return {
        "schema": COMPOSITION_SCHEMA,
        "status": "candidate_only_not_installed",
        "release_id": release_id,
        "input_manifests": {
            "host_system": {
                "path": str(Path(host["path"]) / "system.json"),
                "sha256": host["manifest_sha256"],
                "release_id": host["manifest_release_id"],
            },
            "guest_system": {
                "path": str(Path(guest["path"]) / "system.json"),
                "sha256": guest["manifest_sha256"],
                "release_id": guest["manifest_release_id"],
            },
        },
        "identity": host["identity"],
        "family": {
            "source_tag": guest["source_tag"],
            "manifest_commit": guest["manifest_commit"],
            "goldfish_commit": guest["goldfish_commit"],
        },
        "guest_distribution": {
            "mode": guest["distribution_mode"],
            "google_bundle_status": guest["guest_provenance"].get("google_bundle_status"),
            "audit_path": guest["guest_provenance"].get("distribution_audit_path"),
            "audit_sha256": guest.get("aosp_audit_sha256"),
        },
        "replacement": {
            "prefixes": list(GUEST_PREFIXES),
            "copied_guest_paths": copied_guest_paths,
            "removed_guest_paths": removed_guest_paths,
            "userdata": {
                "path": userdata_rel,
                "sha256": guest["image_hashes"]["userdata"],
                "source": "guest_system",
                "replaced_host_seed": True,
            },
            "new_guest_image_roles": _role_hashes(guest),
            "previous_host_image_roles": _role_hashes(host),
            "kernel_ramdisk_match_required": False,
        },
        "host_preservation": {
            **dict(host_preservation),
            "host_provenance_path": HOST_PROVENANCE_REL,
            "host_provenance_sha256": host["host_provenance_sha256"],
            "derived_iosurface_transport_layer_production_rollout_accepted": False,
        },
        "changed_paths": changed_paths,
        "sources_before_after_unchanged": sources["unchanged"],
        "sources_before_after": sources,
        "recomputed_inventory": {
            "algorithm": "managed-package inventory excluding system.json",
            "entry_count": staging_inventory_count,
            "bound_by_output_system_json": True,
        },
        "copy_strategy": copy.deepcopy(dict(copy_strategy)),
        "policy": {
            "fresh_guest_composition": True,
            "guest_userdata_source": "new_guest_seed",
            "canonical_system_mutated": False,
            "installation_performed": False,
            "runtime_launched": False,
            "production_rollout_accepted": False,
            "software_rendering_fallback_added": False,
        },
    }


def compose(
    host_input: Path,
    guest_input: Path,
    output_input: Path,
    release_id: str,
    copy_mode: str = COPY_MODE_BYTE_COPY,
) -> dict[str, Any]:
    if not RELEASE_ID_RE.fullmatch(release_id):
        fail(f"invalid release id: {release_id!r}")
    copy_mode = _packager.validate_copy_mode(copy_mode)
    copy_report = _packager.new_copy_strategy_report(copy_mode)
    host_path = _real_directory(host_input, "host system")
    guest_path = _real_directory(guest_input, "guest system")
    output = _absolute_output(
        output_input,
        {"host system": host_path, "guest system": guest_path},
    )
    _reject_overlap(output, "host system", host_path)
    _reject_overlap(output, "guest system", guest_path)
    if host_path == guest_path:
        fail("host and guest systems must be separate inputs")

    host = _load_package(host_path, "host system")
    guest = _load_package(guest_path, "guest system")
    _compare_family(host, guest)
    _require_candidate_host(host)

    host_guest = _guest_entries(host)
    guest_guest = _guest_entries(guest)
    changed_guest_paths = sorted(
        path
        for path in (set(host_guest) | set(guest_guest))
        if host_guest.get(path) != guest_guest.get(path)
    )
    changed_paths = sorted(set(changed_guest_paths) | {"system.json", COMPOSITION_REL})
    copied_guest_paths = sorted(guest_guest)
    removed_guest_paths = sorted(set(host_guest) - set(guest_guest))

    output.parent.mkdir(parents=True, exist_ok=True)
    if output.parent.is_symlink():
        fail(f"output parent must not be a symlink: {output.parent}")
    staging = output.parent / f".{output.name}.compose-{os.getpid()}-{uuid.uuid4().hex}"
    if os.path.lexists(staging):
        fail(f"composition staging path already exists: {staging}")
    published = False
    try:
        clone_method = _clone_host_tree(host_path, staging, copy_mode, copy_report)
        _replace_guest_prefixes(staging, guest_path, copy_mode, copy_report)
        source_receipt = _verify_sources_unchanged(host_path, guest_path, host, guest)
        host_preservation = _assert_host_bytes_preserved(staging, host)

        composition_path = staging / COMPOSITION_REL
        # The composition record is itself in the guest provenance prefix.  Its
        # inventory entry is included before the final system.json is written.
        provisional_inventory = _validator.inventory(staging)
        provisional_paths = {row["path"] for row in provisional_inventory}
        composition = _composition_record(
            release_id=release_id,
            host=host,
            guest=guest,
            sources=source_receipt,
            changed_paths=changed_paths,
            host_preservation=host_preservation,
            staging_inventory_count=len(provisional_inventory) + (0 if COMPOSITION_REL in provisional_paths else 1),
            copied_guest_paths=copied_guest_paths,
            removed_guest_paths=removed_guest_paths,
            copy_strategy=copy_report,
        )
        _validator.write_json_atomic(composition_path, composition)

        manifest = copy.deepcopy(guest["manifest"])
        manifest["schema"] = MANAGED_SYSTEM_SCHEMA
        manifest["release_id"] = release_id
        manifest["guest_source_provenance"] = {
            "path": GUEST_PROVENANCE_REL,
            "sha256": _validator.sha256(staging / GUEST_PROVENANCE_REL),
        }
        manifest["host_source_provenance"] = {
            "path": HOST_PROVENANCE_REL,
            "sha256": _validator.sha256(staging / HOST_PROVENANCE_REL),
        }
        manifest["files"] = _validator.inventory(staging)
        _validator.write_json_atomic(staging / "system.json", manifest)
        staged = _load_package(staging, "composed staging system")
        source_receipt = _verify_sources_unchanged(host_path, guest_path, host, guest)
        if not source_receipt["unchanged"]:
            fail("source stability gate did not pass")
        final_host_preservation = _assert_host_bytes_preserved(staging, host)
        if final_host_preservation != host_preservation:
            fail("host preservation receipt changed while composing")
        if os.path.lexists(output):
            fail(f"output appeared during composition: {output}")
        os.replace(staging, output)
        published = True
        final = _load_package(output, "published composed system")
        if final["manifest_sha256"] != staged["manifest_sha256"]:
            fail("published manifest changed during atomic publish")
        return {
            "status": "composed_candidate_only_not_installed",
            "package": str(output),
            "release_id": release_id,
            "manifest_sha256": final["manifest_sha256"],
            "inventory_entries": len(final["inventory"]),
            "composition_provenance": str(output / COMPOSITION_REL),
            "composition_schema": COMPOSITION_SCHEMA,
            "host_input_manifest_sha256": host["manifest_sha256"],
            "guest_input_manifest_sha256": guest["manifest_sha256"],
            "host_clone_method": clone_method,
            "copy_strategy": copy_report,
            "guest_prefixes_replaced": list(GUEST_PREFIXES),
            "guest_userdata_sha256": guest["image_hashes"]["userdata"],
            "host_bytes_preserved": True,
            "sources_before_after_unchanged": True,
            "installation_performed": False,
            "runtime_launched": False,
            "production_rollout_accepted": False,
        }
    finally:
        if not published and os.path.lexists(staging):
            _remove_entry(staging)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host-system", required=True, type=Path)
    parser.add_argument("--guest-system", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--release-id", required=True)
    parser.add_argument(
        "--copy-mode",
        choices=COPY_MODES,
        default=COPY_MODE_BYTE_COPY,
        help=(
            "regular-file copy policy: byte-copy copies every regular file; "
            "required-clone uses Darwin clonefile(2) for files of at least "
            f"{CLONE_THRESHOLD_BYTES} bytes and fails without a COW clone"
        ),
    )
    return parser.parse_args(sys.argv[1:] if argv is None else argv)


def main(argv: list[str] | None = None) -> int:
    try:
        args = parse_args(argv)
        print(json.dumps(compose(args.host_system, args.guest_system, args.output, args.release_id, args.copy_mode), indent=2, sort_keys=True))
        return 0
    except CompositionError as error:
        print(f"compose-managed-guest-system.py: error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
