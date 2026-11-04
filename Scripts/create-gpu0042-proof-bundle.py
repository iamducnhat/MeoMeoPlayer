#!/usr/bin/env python3
"""Create a GPU0042 proof-bundle envelope from completed run artifacts.

This tool only joins already-produced evidence.  It does not launch Android,
query ADB, inspect a GUI, read pixels, or turn a requested mode into a claim.
The Swift promotion reviewer remains the authority for the complete package,
900-second lifecycle, native diagnostic, and metric gates.  This producer
performs bounded path/hash/identity joins so the bundle cannot silently point
at a different run after the artifacts were collected.

Typical invocation (all paths are absolute):

  Scripts/create-gpu0042-proof-bundle.py \
    --candidate-package /path/to/current.meomeosystem \
    --lifecycle-proof /path/to/managed-android-long-lifecycle.json \
    --lifecycle-run-id lifecycle-20261025-01 \
    --display-proof /path/to/gpu0042-display-proof.json \
    --display-run-id display-20261025-01 \
    --output /path/to/gpu0042-proof-bundle.json

The create-only output has this shape (angle-bracket values are copied from
the supplied artifacts; they are illustrative placeholders, not accepted
input values):

  {
    "schema": "meomeoplayer.gpu0042-proof-bundle.v1",
    "candidate_manifest_sha256": "<system.json SHA-256>",
    "host_provenance_sha256": "<host provenance SHA-256>",
    "backend_sha256": "<backend SHA-256>",
    "relationship": {
      "identity_scope": "separate_component_runs",
      "candidate_bound": true,
      "host_provenance_bound": true,
      "backend_bound": true,
      "no_shared_process_identity_join": true
    },
    "lifecycle_run": {
      "component": "managed-android-long-lifecycle",
      "run_id": "<lifecycle run ID>",
      "proof": {"path": "<absolute report path>", "sha256": "<report SHA-256>"},
      "identity": {
        "schema": "meomeoplayer.gpu0042-lifecycle-run-identity.v1",
        "identity_fence_verified": true,
        "run_id": "<lifecycle run ID>",
        "instance_id": "<observed instance ID>",
        "session_epoch": "<observed session epoch>",
        "boot_id": "<observed boot ID>",
        "surface_server_pid": 12345,
        "surface_service_name": "<observed service name>"
      }
    },
    "display_run": {
      "component": "native-iosurface-diagnostic",
      "run_id": "<display run ID>",
      "identity_fence_verified": true,
      "proof": {"path": "<absolute report path>", "sha256": "<report SHA-256>"},
      "first": {
        "schema": "meomeoplayer.gpu0042-display-run-identity.v1",
        "identity_fence_verified": true,
        "run_id": "<display run ID>",
        "engine_pid": 12345,
        "engine_pidversion": 67890,
        "player_pid": 12346,
        "player_pidversion": 67891,
        "session_epoch": "<first session epoch>",
        "boot_id": "<first boot ID>",
        "surface_service_name": "<first service name>"
      },
      "second": {
        "schema": "meomeoplayer.gpu0042-display-run-identity.v1",
        "identity_fence_verified": true,
        "run_id": "<display run ID>",
        "engine_pid": 12347,
        "engine_pidversion": 67892,
        "player_pid": 12348,
        "player_pidversion": 67893,
        "session_epoch": "<second session epoch>",
        "boot_id": "<second boot ID>",
        "surface_service_name": "<second service name>"
      }
    }
  }

The lifecycle report must be the completed
``meomeoplayer.managed-android-long-lifecycle.v1`` report.  The display report
must contain ``gpu0042_native`` and its execution-envelope descriptor.  The
script copies identity fields from those reports; it never accepts identity
values as free-form flags and never invents pixel, Metal, lease, or lifecycle
booleans.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path
from typing import Any, Mapping


SCHEMA = "meomeoplayer.gpu0042-proof-bundle.v1"
LIFECYCLE_SCHEMA = "meomeoplayer.managed-android-long-lifecycle.v1"
LIFECYCLE_IDENTITY_SCHEMA = "meomeoplayer.gpu0042-lifecycle-run-identity.v1"
DISPLAY_IDENTITY_SCHEMA = "meomeoplayer.gpu0042-display-run-identity.v1"
ENVELOPE_SCHEMA = "meomeoplayer.gpu0042-native-execution-envelope.v1"
OBSERVER_SCHEMA = "meomeoplayer.gpu0042-native-observer-identity.v1"
NATIVE_SCHEMAS = {
    "meomeoplayer.gpu0042-native-iosurface-proof.v1",
    "meomeoplayer.gpu0042-native-iosurface-proof.v2",
}
NATIVE_V2_SCHEMA = "meomeoplayer.gpu0042-native-iosurface-proof.v2"
MAX_JSON_BYTES = 16 * 1024 * 1024
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
NATIVE_ARTIFACT_KEYS = (
    "native_diagnostic_receipt",
    "native_diagnostic_verification",
    "raw_correctness",
    "host_metal_metrics",
    "host_surface_metrics",
)
LIFECYCLE_CLAIMS = (
    "managed_package_verified",
    "canonical_package_unchanged",
    "boot_fence_verified",
    "root_uid_zero",
    "display_iosurface_verified",
    "frame_sequence_progressed",
    "angle_metal_hardware_verified",
    "no_software_renderer_observed",
    "runtime_exit_status_zero",
    "netsim_process_gone",
    "netsim_ini_removed",
)


class BundleError(Exception):
    """An input failed a bounded producer contract."""


def fail(message: str) -> None:
    raise BundleError(message)


def absolute_path(raw: str, label: str) -> Path:
    path = Path(raw)
    if not path.is_absolute():
        fail(f"{label} must be an absolute local path: {raw}")
    return Path(os.path.normpath(str(path)))


def reject_symlink(path: Path, label: str) -> None:
    if os.path.islink(path):
        fail(f"{label} must not be a symbolic link: {path}")


def require_directory(path: Path, label: str) -> None:
    reject_symlink(path, label)
    if not path.exists() or not path.is_dir():
        fail(f"{label} must be an existing directory: {path}")


def require_regular(path: Path, label: str) -> None:
    reject_symlink(path, label)
    if not path.exists() or not path.is_file():
        fail(f"{label} must be an existing regular file: {path}")


def outside(path: Path, root: Path, label: str) -> None:
    try:
        if os.path.commonpath((os.path.realpath(path), os.path.realpath(root))) == os.path.realpath(root):
            fail(f"{label} must be outside the managed package: {path}")
    except ValueError:
        fail(f"{label} is on an incompatible filesystem root: {path}")


def digest_file(path: Path) -> str:
    hasher = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            while True:
                chunk = stream.read(1024 * 1024)
                if not chunk:
                    return hasher.hexdigest()
                hasher.update(chunk)
    except OSError as error:
        fail(f"could not hash {path}: {error}")


def require_digest(value: Any, label: str) -> str:
    if not isinstance(value, str) or not SHA256_RE.fullmatch(value):
        fail(f"{label} must be a 64-character SHA-256 digest")
    return value.lower()


def read_json(path: Path, label: str) -> dict[str, Any]:
    require_regular(path, label)
    try:
        if path.stat().st_size > MAX_JSON_BYTES:
            fail(f"{label} exceeds the {MAX_JSON_BYTES} byte bound: {path}")
        with path.open("rb") as stream:
            value = json.load(stream)
    except BundleError:
        raise
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        fail(f"could not read {label} as JSON: {error}")
    if not isinstance(value, dict):
        fail(f"{label} must contain a top-level JSON object")
    return value


def object_value(parent: Mapping[str, Any], key: str, label: str) -> dict[str, Any]:
    value = parent.get(key)
    if not isinstance(value, dict):
        fail(f"{label}.{key} must be a JSON object")
    return value


def string_value(parent: Mapping[str, Any], key: str, label: str) -> str:
    value = parent.get(key)
    if not isinstance(value, str) or not value:
        fail(f"{label}.{key} must be a non-empty string")
    return value


def bool_true(parent: Mapping[str, Any], key: str, label: str) -> None:
    if parent.get(key) is not True:
        fail(f"{label}.{key} must be the observed boolean true")


def positive_int(parent: Mapping[str, Any], key: str, label: str) -> int:
    value = parent.get(key)
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        fail(f"{label}.{key} must be a positive integer")
    return value


def descriptor(path: Path, label: str, candidate: Path) -> dict[str, str]:
    outside(path, candidate, label)
    require_regular(path, label)
    return {"path": str(path), "sha256": digest_file(path)}


def package_key_hashes(package: Path, label: str) -> dict[str, str]:
    paths = {
        "manifest_sha256": package / "system.json",
        "host_provenance_sha256": package / "provenance/host/managed-host-provenance.json",
        "backend_sha256": package / "emulator/lib64/libgfxstream_backend.dylib",
    }
    result: dict[str, str] = {}
    for key, path in paths.items():
        require_regular(path, f"{label} {key}")
        result[key] = digest_file(path)
    return result


def bind_observed_package(proof: Mapping[str, Any], candidate: Path, expected: Mapping[str, str], label: str) -> Path:
    package_path = absolute_path(string_value(proof, "package_path", label), f"{label}.package_path")
    require_directory(package_path, f"{label}.package_path")
    observed = package_key_hashes(package_path, label)
    for key, expected_digest in expected.items():
        if observed[key] != expected_digest:
            fail(f"{label}.package_path does not contain the candidate {key}")
    managed = proof.get("managed_system")
    if isinstance(managed, dict):
        if managed.get("manifest_sha256") not in (None, expected["manifest_sha256"]):
            fail(f"{label}.managed_system.manifest_sha256 does not bind the candidate")
    return package_path


def validate_lifecycle(proof_path: Path, candidate: Path, expected: Mapping[str, str], run_id: str) -> dict[str, Any]:
    proof = read_json(proof_path, "lifecycle proof")
    if proof.get("schema") != LIFECYCLE_SCHEMA:
        fail("lifecycle proof has an unsupported schema")
    if proof.get("status") != "passed" or proof.get("stage") != "complete":
        fail("lifecycle proof must be a completed passed report")
    claims = object_value(proof, "claims", "lifecycle proof")
    for claim in LIFECYCLE_CLAIMS:
        bool_true(claims, claim, "lifecycle proof.claims")
    root = object_value(proof, "root", "lifecycle proof")
    bool_true(root, "is_root", "lifecycle proof.root")
    if root.get("adb_uid") != 0:
        fail("lifecycle proof.root.adb_uid must be the observed integer zero")
    session = object_value(proof, "session", "lifecycle proof")
    epoch = string_value(session, "epoch", "lifecycle proof.session")
    service = string_value(session, "surface_service_name", "lifecycle proof.session")
    server_pid = positive_int(session, "surface_server_pid", "lifecycle proof.session")
    process_id = positive_int(session, "process_id", "lifecycle proof.session")
    if process_id != server_pid:
        fail("lifecycle proof session process_id and surface_server_pid differ")
    boot = object_value(proof, "boot", "lifecycle proof")
    boot_id = string_value(boot, "boot_id", "lifecycle proof.boot")
    instance_id = string_value(proof, "instance_id", "lifecycle proof")
    bind_observed_package(proof, candidate, expected, "lifecycle proof")
    if not run_id.strip():
        fail("--lifecycle-run-id must be non-empty")
    return {
        "schema": LIFECYCLE_IDENTITY_SCHEMA,
        # This is a local consistency result: the identity fields below were
        # copied from one passed report and its boot/root claims.  It is not a
        # new runtime observation and the Swift reviewer rechecks the report.
        "identity_fence_verified": True,
        "run_id": run_id,
        "instance_id": instance_id,
        "session_epoch": epoch,
        "boot_id": boot_id,
        "surface_server_pid": server_pid,
        "surface_service_name": service,
    }


def validate_display_identity(identity: Mapping[str, Any], run_id: str, label: str) -> dict[str, Any]:
    if identity.get("schema") != DISPLAY_IDENTITY_SCHEMA:
        fail(f"{label}.schema does not identify a GPU0042 display run")
    bool_true(identity, "identity_fence_verified", label)
    if identity.get("run_id") != run_id:
        fail(f"{label}.run_id does not match --display-run-id")
    for key in ("engine_pid", "engine_pidversion", "player_pid", "player_pidversion"):
        positive_int(identity, key, label)
    for key in ("session_epoch", "boot_id", "surface_service_name"):
        string_value(identity, key, label)
    return {
        key: identity[key]
        for key in (
            "schema",
            "identity_fence_verified",
            "run_id",
            "engine_pid",
            "engine_pidversion",
            "player_pid",
            "player_pidversion",
            "session_epoch",
            "boot_id",
            "surface_service_name",
        )
    }


def identity_fields(identity: Mapping[str, Any]) -> tuple[Any, ...]:
    return tuple(identity[key] for key in (
        "engine_pid",
        "engine_pidversion",
        "player_pid",
        "player_pidversion",
        "session_epoch",
        "boot_id",
        "surface_service_name",
    ))


def validate_artifact_descriptors(native: Mapping[str, Any], label: str, candidate: Path) -> None:
    for key in NATIVE_ARTIFACT_KEYS:
        value = native.get(key)
        if not isinstance(value, dict):
            fail(f"{label}.{key} must be an artifact descriptor")
        path = absolute_path(string_value(value, "path", f"{label}.{key}"), f"{label}.{key}.path")
        expected = require_digest(value.get("sha256"), f"{label}.{key}.sha256")
        actual = descriptor(path, f"{label}.{key}", candidate)["sha256"]
        if actual != expected:
            fail(f"{label}.{key}.sha256 does not match the artifact bytes")


def validate_display(proof_path: Path, candidate: Path, expected: Mapping[str, str], run_id: str) -> dict[str, Any]:
    proof = read_json(proof_path, "display proof")
    native = object_value(proof, "gpu0042_native", "display proof")
    if native.get("schema") not in NATIVE_SCHEMAS:
        fail("display proof has an unsupported gpu0042_native schema")
    if require_digest(native.get("proof_manifest_sha256"), "display proof manifest") != expected["manifest_sha256"]:
        fail("display proof manifest digest does not bind the candidate")
    if require_digest(native.get("proof_host_provenance_sha256"), "display proof host provenance") != expected["host_provenance_sha256"]:
        fail("display proof host provenance digest does not bind the candidate")
    if require_digest(native.get("proof_backend_sha256"), "display proof backend") != expected["backend_sha256"]:
        fail("display proof backend digest does not bind the candidate")
    bool_true(native, "host_gpu", "display proof.gpu0042_native")
    bool_true(native, "angle_metal", "display proof.gpu0042_native")
    iosurface = object_value(native, "iosurface", "display proof.gpu0042_native")
    if iosurface.get("transport") != "iosurface":
        fail("display proof.gpu0042_native.iosurface.transport must be iosurface")
    bool_true(iosurface, "native", "display proof.gpu0042_native.iosurface")
    if native.get("schema") == NATIVE_V2_SCHEMA:
        if any(key in iosurface for key in ("fence_failures", "fence_timeouts", "unsignaled_slot_recycles")):
            fail("v2 display proof must not fabricate global fence counters")
        global_counters = object_value(iosurface, "global_fence_counters", "display proof.gpu0042_native.iosurface")
        if global_counters.get("status") != "unavailable":
            fail("v2 display proof must explicitly mark global fence counters unavailable")
        if global_counters.get("scope") != "native-diagnostic-and-current-metrics":
            fail("v2 display proof has an unsupported global fence counter scope")
        reason = global_counters.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            fail("v2 display proof must explain unavailable global fence counters")
    validate_artifact_descriptors(native, "display proof.gpu0042_native", candidate)

    display_package = bind_observed_package(proof, candidate, expected, "display proof")
    envelope_descriptor = object_value(native, "execution_envelope", "display proof.gpu0042_native")
    envelope_path = absolute_path(string_value(envelope_descriptor, "path", "display envelope"), "display envelope.path")
    envelope_expected = require_digest(envelope_descriptor.get("sha256"), "display envelope.sha256")
    envelope_actual = descriptor(envelope_path, "display envelope", candidate)["sha256"]
    if envelope_actual != envelope_expected:
        fail("display envelope.sha256 does not match the artifact bytes")
    envelope = read_json(envelope_path, "display execution envelope")
    if envelope.get("schema") != ENVELOPE_SCHEMA:
        fail("display execution envelope has an unsupported schema")
    if require_digest(envelope.get("candidate_manifest_sha256"), "display envelope manifest") != expected["manifest_sha256"]:
        fail("display execution envelope is bound to another candidate")
    if absolute_path(string_value(envelope, "proof_path", "display execution envelope"), "display envelope.proof_path") != proof_path:
        fail("display execution envelope.proof_path does not match --display-proof")
    if absolute_path(string_value(envelope, "package_path", "display execution envelope"), "display envelope.package_path") != display_package:
        fail("display execution envelope.package_path does not match display proof")
    observer = object_value(envelope, "observer_identity", "display execution envelope")
    if observer.get("schema") != OBSERVER_SCHEMA or observer.get("source") != "native-runtime-observer":
        fail("display execution envelope observer identity is unsupported")
    bool_true(observer, "identity_fence_verified", "display execution envelope.observer_identity")
    first_run = object_value(envelope, "first", "display execution envelope")
    second_run = object_value(envelope, "second", "display execution envelope")
    first = validate_display_identity(object_value(first_run, "identity", "display envelope.first"), run_id, "display envelope.first.identity")
    second = validate_display_identity(object_value(second_run, "identity", "display envelope.second"), run_id, "display envelope.second.identity")
    if first["session_epoch"] == second["session_epoch"]:
        fail("display execution envelope reuses the same session epoch")
    if (first["engine_pid"], first["engine_pidversion"]) == (second["engine_pid"], second["engine_pidversion"]):
        fail("display execution envelope reuses the same engine process identity")
    if (first["player_pid"], first["player_pidversion"]) == (second["player_pid"], second["player_pidversion"]):
        fail("display execution envelope reuses the same player process identity")
    observer_first = validate_display_identity(object_value(observer, "first", "display observer"), run_id, "display observer.first")
    observer_second = validate_display_identity(object_value(observer, "second", "display observer"), run_id, "display observer.second")
    if identity_fields(observer_first) != identity_fields(first) or identity_fields(observer_second) != identity_fields(second):
        fail("display observer identities do not match the execution identities")
    validate_artifact_descriptors(object_value(first_run, "diagnostics", "display envelope.first"), "display envelope.first.diagnostics", candidate)
    validate_artifact_descriptors(object_value(second_run, "diagnostics", "display envelope.second"), "display envelope.second.diagnostics", candidate)

    # The first identity is copied verbatim from the native proof.  The
    # envelope supplies the second identity.  Both were already compared with
    # their observer records above; no PID or run field is synthesized here.
    first_native = validate_display_identity(object_value(native, "identity", "display proof.gpu0042_native"), run_id, "display proof.gpu0042_native.identity")
    if identity_fields(first_native) != identity_fields(first):
        fail("display proof first identity does not match the execution envelope")
    return {"first": first_native, "second": second}


def build_bundle(args: argparse.Namespace) -> dict[str, Any]:
    candidate = absolute_path(args.candidate_package, "--candidate-package")
    require_directory(candidate, "candidate package")
    expected = package_key_hashes(candidate, "candidate package")
    lifecycle_path = absolute_path(args.lifecycle_proof, "--lifecycle-proof")
    display_path = absolute_path(args.display_proof, "--display-proof")
    output = absolute_path(args.output, "--output")
    outside(lifecycle_path, candidate, "lifecycle proof")
    outside(display_path, candidate, "display proof")
    outside(output, candidate, "output")
    if lifecycle_path == display_path:
        fail("lifecycle and display proofs must be separate artifacts")
    lifecycle_identity = validate_lifecycle(lifecycle_path, candidate, expected, args.lifecycle_run_id)
    display_identities = validate_display(display_path, candidate, expected, args.display_run_id)
    if args.lifecycle_run_id == args.display_run_id:
        fail("lifecycle and display run IDs must be distinct")
    return {
        "schema": SCHEMA,
        "candidate_manifest_sha256": expected["manifest_sha256"],
        "host_provenance_sha256": expected["host_provenance_sha256"],
        "backend_sha256": expected["backend_sha256"],
        "relationship": {
            "identity_scope": "separate_component_runs",
            "candidate_bound": True,
            "host_provenance_bound": True,
            "backend_bound": True,
            "no_shared_process_identity_join": True,
        },
        "lifecycle_run": {
            "component": "managed-android-long-lifecycle",
            "run_id": args.lifecycle_run_id,
            "proof": descriptor(lifecycle_path, "lifecycle proof", candidate),
            "identity": lifecycle_identity,
        },
        "display_run": {
            "component": "native-iosurface-diagnostic",
            "run_id": args.display_run_id,
            # This is derived only after matching the two observed identities
            # to the signed/hashed execution envelope and observer record.
            "identity_fence_verified": True,
            "proof": descriptor(display_path, "display proof", candidate),
            "first": display_identities["first"],
            "second": display_identities["second"],
        },
    }


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(
        description=(
            "Join completed GPU0042 lifecycle and native IOSurface artifacts into "
            "a create-only proof-bundle envelope. No VM, ADB, GUI, or pixel capture."
        )
    )
    result.add_argument("--candidate-package", required=True, help="absolute current .meomeosystem directory")
    result.add_argument("--lifecycle-proof", required=True, help="absolute passed/complete native900 JSON report")
    result.add_argument("--lifecycle-run-id", required=True, help="opaque ID assigned to this lifecycle report")
    result.add_argument("--display-proof", required=True, help="absolute GPU0042 native display proof JSON")
    result.add_argument("--display-run-id", required=True, help="opaque ID assigned to this display run")
    result.add_argument("--output", required=True, help="absolute new output JSON path; existing paths are rejected")
    return result


def main(argv: list[str]) -> int:
    args = parser().parse_args(argv)
    try:
        output = absolute_path(args.output, "--output")
        if os.path.lexists(output):
            fail(f"output already exists: {output}")
        if not output.parent.exists() or not output.parent.is_dir() or output.parent.is_symlink():
            fail(f"output parent must be an existing non-symlink directory: {output.parent}")
        bundle = build_bundle(args)
        data = (json.dumps(bundle, indent=2, sort_keys=True) + "\n").encode("utf-8")
        descriptor_fd = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(descriptor_fd, "wb") as stream:
                descriptor_fd = -1
                stream.write(data)
        finally:
            if descriptor_fd >= 0:
                os.close(descriptor_fd)
        print(json.dumps({"output": str(output), "schema": SCHEMA}, sort_keys=True))
        return 0
    except BundleError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"error: could not create proof bundle: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
