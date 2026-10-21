#!/usr/bin/env python3
"""Stage one host-only IOSurface candidate from a verified managed package.

This is a candidate packager, not an installer.  It clones an existing
``.meomeosystem`` with APFS copy-on-write, replaces exactly the managed
gfxstream backend, verifies the candidate's existing Mach-O code signature,
copies the source build receipt as evidence, and regenerates the package
inventory through the same ``system.json`` contract consumed by
``ManagedAndroidSystem.load``.

The candidate is deliberately marked ``production_rollout_accepted=false``.
The native IOSurface path therefore requires the explicit QA override
``MEOMEOPLAYER_IOSURFACE=1``; the normal app path remains fail-closed until a
fresh full-build and runtime acceptance receipt promotes the candidate.  The
script never installs a package, starts a VM, edits the source checkout, or
writes the canonical package.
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
import stat
import subprocess
import sys
import uuid
from typing import Any, NoReturn


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
HOST_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
CANDIDATE_RECEIPT_SCHEMA = "meomeoplayer.android-engine.iosurface-new0017-candidate-build.v1"
CANDIDATE_PACKAGE_SCHEMA = "meomeoplayer.android-engine.iosurface-new0017-candidate-package.v1"
CANDIDATE_HOST_SCHEMA = "meomeoplayer.managed-android-host-iosurface-candidate.v1"
BACKEND_RELATIVE = "emulator/lib64/libgfxstream_backend.dylib"
HOST_RELATIVE = "provenance/host/managed-host-provenance.json"
CANDIDATE_RECEIPT_RELATIVE = "provenance/host/new0017-iosurface-candidate-receipt.json"
CANDIDATE_DELTA_RELATIVE = "provenance/host/new0017-iosurface-candidate-delta.json"
HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,255}$")
MAX_INVENTORY = 100_000


class CandidateError(RuntimeError):
    """A candidate packaging or provenance failure."""


def fail(message: str) -> NoReturn:
    raise CandidateError(message)


def absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be absolute: {path}")
    if "\x00" in os.fspath(path) or "\\" in os.fspath(path):
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(os.fspath(path)))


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


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")
    return digest.hexdigest()


def sha256_bytes(payload: bytes) -> str:
    return hashlib.sha256(payload).hexdigest()


def require_hash(value: Any, label: str) -> str:
    if not isinstance(value, str) or not HASH_RE.fullmatch(value):
        fail(f"{label} is not a SHA-256 digest: {value!r}")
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


def write_json(path: Path, value: dict[str, Any], mode: int = 0o600) -> None:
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
    target = os.readlink(path)
    if os.path.isabs(target):
        fail(f"package symlink has an absolute target: {path}")
    resolved = Path(os.path.realpath(path))
    root_real = Path(os.path.realpath(root))
    try:
        resolved.relative_to(root_real)
    except ValueError:
        fail(f"package symlink escapes its root: {path} -> {target}")
    if not resolved.exists():
        fail(f"package symlink target is missing: {path} -> {target}")
    return target


def relative(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        fail(f"path is outside package root: {path}")


def inventory(root: Path) -> list[dict[str, Any]]:
    """Recompute the managed package inventory, excluding self-referential system.json."""

    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in [*dirs, *files]:
            path = current_path / name
            rel = relative(path, root)
            if rel == "system.json":
                continue
            if path.is_symlink():
                target = ensure_internal_symlink(path, root)
                target_bytes = target.encode("utf-8")
                entries.append({
                    "path": rel,
                    "kind": "symlink",
                    "size": len(target_bytes),
                    "sha256": sha256_bytes(target_bytes),
                    "target": target,
                })
            elif path.is_file():
                entries.append({
                    "path": rel,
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


def entry_map(entries: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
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


def run_codesign(path: Path, label: str) -> dict[str, str]:
    """Verify an existing Mach-O signature; never create or replace one."""

    verify = subprocess.run(
        ["/usr/bin/codesign", "--verify", "--strict", "--verbose=2", str(path)],
        check=False,
        text=True,
        capture_output=True,
    )
    if verify.returncode != 0:
        detail = (verify.stderr or verify.stdout).strip()
        fail(f"{label} code signature verification failed: {detail}")
    describe = subprocess.run(
        ["/usr/bin/codesign", "-dv", "--verbose=4", str(path)],
        check=False,
        text=True,
        capture_output=True,
    )
    if describe.returncode != 0:
        detail = (describe.stderr or describe.stdout).strip()
        fail(f"{label} code signature inspection failed: {detail}")
    fields: dict[str, str] = {}
    for line in (describe.stderr or describe.stdout).splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key.strip()] = value.strip()
    if "CodeDirectory v" not in (describe.stderr or describe.stdout):
        fail(f"{label} has no CodeDirectory signature")
    if fields.get("Signature", "").lower() not in {"adhoc", "ad-hoc"}:
        fail(f"{label} must retain its existing ad-hoc Mach-O signature")
    return {
        key: fields[key]
        for key in ("Identifier", "Format", "CodeDirectory v", "CandidateCDHashFull", "Signature", "TeamIdentifier")
        if key in fields
    }


def validate_receipt(receipt_path: Path, staged_backend: Path, base_backend_sha: str, expected_backend_sha: str) -> tuple[dict[str, Any], dict[str, str]]:
    receipt = read_json(receipt_path, "new0017 candidate receipt")
    if receipt.get("schema") != CANDIDATE_RECEIPT_SCHEMA:
        fail(f"candidate receipt schema is not {CANDIDATE_RECEIPT_SCHEMA}")
    if receipt.get("status") != "built_candidate_external_incremental":
        fail("candidate receipt status is not an external incremental build")
    if receipt.get("scope_status") != "candidate_only_not_installed":
        fail("candidate receipt is not marked candidate_only_not_installed")
    source_checkout = receipt.get("source_checkout")
    if not isinstance(source_checkout, dict) or source_checkout.get("shared_checkout_mutated") is not False:
        fail("candidate receipt does not prove the shared source checkout was preserved")
    build = receipt.get("build")
    if not isinstance(build, dict):
        fail("candidate receipt has no build record")
    for key in ("full_release_build", "install", "runtime_launch", "software_rendering_fallback"):
        if build.get(key) is not False:
            fail(f"candidate receipt build.{key} must be false")
    dylib = build.get("dylib")
    if not isinstance(dylib, dict):
        fail("candidate receipt has no dylib record")
    receipt_backend_sha = require_hash(dylib.get("sha256"), "candidate receipt dylib.sha256")
    actual_backend_sha = sha256_file(staged_backend)
    if actual_backend_sha != receipt_backend_sha:
        fail(f"candidate dylib differs from its receipt: {actual_backend_sha} != {receipt_backend_sha}")
    if actual_backend_sha != expected_backend_sha:
        fail(f"candidate dylib is not the requested candidate hash: {actual_backend_sha} != {expected_backend_sha}")
    receipt_base_sha = require_hash(dylib.get("baseline_sha256"), "candidate receipt dylib.baseline_sha256")
    if receipt_base_sha != base_backend_sha:
        fail(f"candidate receipt baseline backend differs from package: {receipt_base_sha} != {base_backend_sha}")
    candidate_source = receipt.get("candidate_source")
    if not isinstance(candidate_source, dict):
        fail("candidate receipt has no candidate_source record")
    require_hash(candidate_source.get("target_sha256"), "candidate source target_sha256")
    require_hash(candidate_source.get("target_sha256_before_apply"), "candidate source target_sha256_before_apply")
    patch = receipt.get("patch")
    if not isinstance(patch, dict):
        fail("candidate receipt has no patch record")
    require_hash(patch.get("sha256"), "candidate patch sha256")
    signature = run_codesign(staged_backend, "candidate gfxstream backend")
    return receipt, signature


def apfs_clone(base: Path, staging: Path) -> None:
    staging.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if lexists(staging):
        fail(f"candidate staging path already exists: {staging}")
    result = subprocess.run(["/bin/cp", "-cR", str(base), str(staging)], check=False, text=True, capture_output=True)
    if result.returncode != 0:
        fail(f"APFS copy-on-write clone failed: {(result.stderr or result.stdout).strip()}")
    directory(staging, "APFS clone")


def verify_changed_paths(base_entries: list[dict[str, Any]], candidate_entries: list[dict[str, Any]]) -> None:
    base_map = entry_map(base_entries)
    candidate_map = entry_map(candidate_entries)
    allowed_changed = {BACKEND_RELATIVE, HOST_RELATIVE}
    allowed_added = {CANDIDATE_RECEIPT_RELATIVE, CANDIDATE_DELTA_RELATIVE}
    missing = sorted(set(base_map) - set(candidate_map))
    if missing:
        fail(f"candidate lost baseline inventory entries: {missing[:5]}")
    unexpected = sorted(set(candidate_map) - set(base_map) - allowed_added)
    if unexpected:
        fail(f"candidate contains unexpected new inventory entries: {unexpected[:5]}")
    for path, base_entry in base_map.items():
        if path in allowed_changed:
            continue
        if candidate_map[path] != base_entry:
            fail(f"candidate changed an unapproved baseline entry: {path}")


def derive(args: argparse.Namespace) -> dict[str, Any]:
    base = absolute(args.base_system, "base managed system")
    staged_backend = absolute(args.staged_backend, "staged backend")
    receipt_path = absolute(args.candidate_receipt, "candidate receipt")
    output = absolute(args.output, "candidate output")
    if not RELEASE_RE.fullmatch(args.release_id):
        fail(f"release ID contains unsafe characters: {args.release_id!r}")
    directory(base, "base managed system")
    regular(staged_backend, "staged backend")
    regular(receipt_path, "candidate receipt")
    if output == base or base in output.parents or output in base.parents:
        fail("candidate output must not overlap the canonical package")
    if lexists(output):
        fail(f"candidate output already exists; packaging is create-only: {output}")
    if Path.home() / "Documents" in output.parents:
        fail("candidate output must be outside Documents")

    base_manifest, base_manifest_bytes, base_entries = validate_manifest(base)
    base_manifest_sha = sha256_bytes(base_manifest_bytes)
    base_backend = base / BACKEND_RELATIVE
    regular(base_backend, "base gfxstream backend")
    base_map = entry_map(base_entries)
    base_entry = base_map.get(BACKEND_RELATIVE)
    if not base_entry or base_entry.get("kind") != "regular":
        fail("base system manifest does not inventory the gfxstream backend")
    base_backend_sha = sha256_file(base_backend)
    if base_backend_sha != require_hash(base_entry.get("sha256"), "base backend inventory"):
        fail("base backend hash does not match system.json")
    expected_backend_sha = require_hash(args.expected_backend_sha256, "expected candidate backend hash")
    receipt, signature = validate_receipt(receipt_path, staged_backend, base_backend_sha, expected_backend_sha)

    output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
    apfs_clone(base, staging)
    published = False
    try:
        cloned_backend = staging / BACKEND_RELATIVE
        regular(cloned_backend, "cloned gfxstream backend")
        if sha256_file(cloned_backend) != base_backend_sha:
            fail("APFS clone changed the baseline backend before replacement")
        shutil.copy2(staged_backend, cloned_backend)
        os.chmod(cloned_backend, stat.S_IMODE(base_backend.stat().st_mode))
        if sha256_file(cloned_backend) != expected_backend_sha:
            fail("candidate backend copy does not match the requested digest")
        copied_signature = run_codesign(cloned_backend, "cloned candidate gfxstream backend")

        candidate_receipt = staging / CANDIDATE_RECEIPT_RELATIVE
        candidate_receipt.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        shutil.copy2(receipt_path, candidate_receipt)
        os.chmod(candidate_receipt, 0o600)
        candidate_receipt_sha = sha256_file(candidate_receipt)

        host_path = staging / HOST_RELATIVE
        host = read_json(host_path, "cloned host provenance")
        if host.get("schema") != HOST_SCHEMA:
            fail("cloned host provenance has an unexpected schema")
        old_layer = host.get("derived_iosurface_transport_layer")
        if not isinstance(old_layer, dict):
            fail("cloned host provenance has no IOSurface layer to disable for candidate QA")
        # The existing accepted layer names the canonical backend.  Disable
        # promotion on this candidate and preserve its old values as lineage;
        # the explicit candidate layer below binds the replacement instead.
        old_layer["production_rollout_accepted"] = False
        old_layer["candidate_only_reason"] = "new0017 external incremental candidate; full release graph and runtime gates pending"
        host["derived_iosurface_transport_layer"] = old_layer
        candidate_layer = {
            "schema": CANDIDATE_HOST_SCHEMA,
            "release_id": args.release_id,
            "base_release_id": base_manifest["release_id"],
            "base_manifest_sha256": base_manifest_sha,
            "base_host_provenance_sha256": sha256_file(base / HOST_RELATIVE),
            "base_backend_path": BACKEND_RELATIVE,
            "base_backend_sha256": base_backend_sha,
            "candidate_backend_path": BACKEND_RELATIVE,
            "candidate_backend_sha256": expected_backend_sha,
            "candidate_receipt_path": CANDIDATE_RECEIPT_RELATIVE,
            "candidate_receipt_sha256": candidate_receipt_sha,
            "candidate_delta_path": CANDIDATE_DELTA_RELATIVE,
            "production_rollout_accepted": False,
            "host_gpu_required": True,
            "software_rendering_fallback": False,
            "runtime_launch": False,
            "installation_performed": False,
            "user_data_changed": False,
        }
        host["candidate_iosurface_layer"] = candidate_layer
        write_json(host_path, host)
        candidate_host_sha = sha256_file(host_path)

        delta_path = staging / CANDIDATE_DELTA_RELATIVE
        delta = {
            "schema": CANDIDATE_PACKAGE_SCHEMA,
            "status": "candidate_only_not_installed",
            "release_id": args.release_id,
            "base_release_id": base_manifest["release_id"],
            "base_system": {
                "path": str(base),
                "manifest_sha256": base_manifest_sha,
                "host_provenance_sha256": sha256_file(base / HOST_RELATIVE),
                "backend_path": BACKEND_RELATIVE,
                "backend_sha256": base_backend_sha,
            },
            "candidate_backend": {
                "path": BACKEND_RELATIVE,
                "sha256": expected_backend_sha,
                "bytes": cloned_backend.stat().st_size,
                "codesign": copied_signature,
            },
            "candidate_receipt": {
                "path": CANDIDATE_RECEIPT_RELATIVE,
                "sha256": candidate_receipt_sha,
                "schema": receipt["schema"],
                "external_receipt_path": str(receipt_path),
                "candidate_root": receipt.get("candidate_root"),
                "patch_sha256": require_hash(receipt["patch"].get("sha256"), "candidate patch sha256"),
                "source_postimage_sha256": require_hash(receipt["candidate_source"].get("target_sha256"), "candidate source target sha256"),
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
                HOST_RELATIVE,
                CANDIDATE_RECEIPT_RELATIVE,
                CANDIDATE_DELTA_RELATIVE,
                "system.json",
            ],
            "candidate_host_provenance": {
                "path": HOST_RELATIVE,
                "base_sha256": sha256_file(base / HOST_RELATIVE),
                "candidate_sha256": candidate_host_sha,
            },
            "policy": {
                "canonical_system_mutated": False,
                "canonical_receipts_mutated": False,
                "base_engine_lineage_preserved": True,
                "base_guest_preserved": True,
                "guest_files_changed": False,
                "host_gpu_required": True,
                "software_rendering_fallback_added": False,
                "production_rollout_accepted": False,
                "installation_performed": False,
                "runtime_launched": False,
                "user_data_changed": False,
            },
            "limitations": [
                "new0017 is an external incremental gfxstream candidate, not a full darwin_aarch64 release build",
                "the shared source/build checkout and canonical package were not modified",
                "the normal app path will not enable native IOSurface transport from this candidate metadata",
                "QA requires MEOMEOPLAYER_IOSURFACE=1 and a separate stopped-instance clone",
            ],
        }
        write_json(delta_path, delta)
        delta_sha = sha256_file(delta_path)

        candidate_entries = inventory(staging)
        verify_changed_paths(base_entries, candidate_entries)
        candidate_map = entry_map(candidate_entries)
        if candidate_map[BACKEND_RELATIVE]["sha256"] != expected_backend_sha:
            fail("candidate inventory does not bind the requested backend hash")
        if candidate_map[HOST_RELATIVE]["sha256"] != candidate_host_sha:
            fail("candidate inventory does not bind the candidate host provenance hash")

        manifest = copy.deepcopy(base_manifest)
        manifest["release_id"] = args.release_id
        manifest["host_source_provenance"] = {
            "path": HOST_RELATIVE,
            "sha256": candidate_host_sha,
        }
        manifest["files"] = candidate_entries
        write_json(staging / "system.json", manifest)
        manifest_sha = sha256_file(staging / "system.json")
        final_entries = inventory(staging)
        if final_entries != candidate_entries:
            fail("candidate inventory changed while writing system.json")
        if manifest["host_source_provenance"]["sha256"] != candidate_host_sha:
            fail("candidate manifest host provenance binding is wrong")
        if sha256_file(staging / HOST_RELATIVE) != candidate_host_sha:
            fail("candidate host provenance changed after manifest write")
        if sha256_file(staging / CANDIDATE_DELTA_RELATIVE) != delta_sha:
            fail("candidate delta changed after manifest write")
        if lexists(output):
            fail(f"candidate output appeared while staging: {output}")
        os.replace(staging, output)
        published = True
        return {
            "status": "staged_candidate_only_not_installed",
            "package": str(output),
            "manifest": str(output / "system.json"),
            "release_id": args.release_id,
            "manifest_sha256": manifest_sha,
            "base_manifest_sha256": base_manifest_sha,
            "backend_path": BACKEND_RELATIVE,
            "base_backend_sha256": base_backend_sha,
            "candidate_backend_sha256": expected_backend_sha,
            "candidate_receipt": str(output / CANDIDATE_RECEIPT_RELATIVE),
            "candidate_receipt_sha256": candidate_receipt_sha,
            "candidate_delta": str(output / CANDIDATE_DELTA_RELATIVE),
            "candidate_delta_sha256": delta_sha,
            "host_provenance": str(output / HOST_RELATIVE),
            "host_provenance_sha256": candidate_host_sha,
            "inventory_entries": len(final_entries),
            "canonical_mutated": False,
            "installation_performed": False,
            "runtime_launched": False,
            "production_rollout_accepted": False,
            "native_iosurface_qa_override": "MEOMEOPLAYER_IOSURFACE=1",
        }
    finally:
        if not published and lexists(staging):
            shutil.rmtree(staging)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-system", required=True, type=Path)
    parser.add_argument("--staged-backend", required=True, type=Path)
    parser.add_argument("--candidate-receipt", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--release-id", required=True)
    parser.add_argument("--expected-backend-sha256", default="c1383347a9ef33d987b7e5544d35d94332151d061e654fb9285b1ec89d294c60")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    try:
        args = parse_args(sys.argv[1:] if argv is None else argv)
        print(json.dumps(derive(args), indent=2, sort_keys=True))
        return 0
    except CandidateError as exc:
        print(f"derive-iosurface-candidate-system.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
