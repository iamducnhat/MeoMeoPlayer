#!/usr/bin/env python3
"""Assemble a bounded GPU0042 native display proof from two real runs.

This command is the producer for ``gpu0042_native``.  It consumes evidence
that has already been collected by the native diagnostic/runtime observers; it
does not start a VM, use ADB, inspect a window, read pixels, or turn a
requested renderer into a runtime claim.

The two runs are deliberately supplied as independent directories.  Every
JSON artifact is hashed before it is referenced, every raw frame named by the
IOSurface correctness report is checked against the report, and the identity
file for each run must provide the observed session, boot, engine PID/version,
player PID/version, and surface service.  The graphics and transport
observation files are required because this assembler must not invent
``host_gpu``, ``angle_metal``, or zero-copy booleans.  The current native-v3
producer does not expose global fence-lifetime counters; v2 records that
limitation explicitly instead of serializing fabricated zeroes.  Idle request
timeouts remain separate host telemetry and are not relabeled as fence failures.

The generated files are create-only (O_EXCL, mode 0600):

* an execution envelope containing the first and second five-artifact sets;
* a ``meomeoplayer.gpu0042-native-iosurface-proof.v2`` display proof whose
  first identity and artifact descriptors point at the envelope's first run.

The ordinary managed-host proof-bundle producer can consume the display proof
after this command.  It remains responsible for the separate managed
Android 900-second lifecycle proof; this command never joins that proof to a
native display process as if they were one process.

Example (all paths are absolute; use fresh output paths):

  Scripts/assemble-gpu0042-native-proof.py \
    --candidate-package /qa/current.meomeosystem \
    --package-path /qa/current.meomeosystem \
    --run-id gpu0042-display-final-01 \
    --first-root /qa/display-first \
    --first-identity /qa/display-first/identity.json \
    --first-graphics-evidence /qa/display-first/graphics.json \
    --first-transport-evidence /qa/display-first/transport.json \
    --first-native-receipt /qa/display-first/native-diagnostic-receipt.json \
    --first-verification /qa/display-first/iosurface-correctness-verification.json \
    --first-raw-correctness /qa/display-first/iosurface-correctness.json \
    --first-metal-metrics /qa/display-first/host-metal.json \
    --first-surface-metrics /qa/display-first/host-surface.json \
    --second-root /qa/display-second \
    --second-identity /qa/display-second/identity.json \
    --second-graphics-evidence /qa/display-second/graphics.json \
    --second-transport-evidence /qa/display-second/transport.json \
    --second-native-receipt /qa/display-second/native-diagnostic-receipt.json \
    --second-verification /qa/display-second/iosurface-correctness-verification.json \
    --second-raw-correctness /qa/display-second/iosurface-correctness.json \
    --second-metal-metrics /qa/display-second/host-metal.json \
    --second-surface-metrics /qa/display-second/host-surface.json \
    --restart-evidence /qa/display-restart.json \
    --execution-envelope /qa/gpu0042-execution-envelope.json \
    --display-proof /qa/gpu0042-display-proof.json

An identity file can be the native observer's normalized
``meomeoplayer.gpu0042-display-run-identity.v1`` object.  The raw
``meomeoplayer.owned-native-diagnostic-join.v1`` identity emitted by the
existing native-v3 runner is also accepted when
``--*-engine-process-index`` and ``--*-player-process-index`` select the
recorded process entries.  Missing identity/graphics/transport/restart
observations fail closed.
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


NATIVE_SCHEMA = "meomeoplayer.gpu0042-native-iosurface-proof.v2"
ENVELOPE_SCHEMA = "meomeoplayer.gpu0042-native-execution-envelope.v1"
OBSERVER_SCHEMA = "meomeoplayer.gpu0042-native-observer-identity.v1"
DISPLAY_IDENTITY_SCHEMA = "meomeoplayer.gpu0042-display-run-identity.v1"
IDENTITY_EVIDENCE_SCHEMA = "meomeoplayer.gpu0042-native-identity-observation.v1"
GRAPHICS_EVIDENCE_SCHEMA = "meomeoplayer.gpu0042-native-graphics-observation.v1"
TRANSPORT_EVIDENCE_SCHEMA = "meomeoplayer.gpu0042-native-transport-observation.v1"
TRANSPORT_SCOPE = "native-diagnostic-and-current-metrics"
RESTART_EVIDENCE_SCHEMA = "meomeoplayer.gpu0042-native-restart-observation.v1"
RECEIPT_SCHEMA = "meomeoplayer.iosurface-native-diagnostic-receipt.v3"
VERIFICATION_SCHEMA = "meomeoplayer.iosurface-correctness-verification.v3"
RAW_SCHEMA = "meomeoplayer.iosurface-correctness.v3"
MAX_JSON_BYTES = 16 * 1024 * 1024
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")


class ProofError(Exception):
    """A supplied observation did not satisfy the producer contract."""


def fail(message: str) -> None:
    raise ProofError(message)


def absolute(raw: str, label: str) -> Path:
    path = Path(raw)
    if not path.is_absolute():
        fail(f"{label} must be an absolute path: {raw}")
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


def real_inside(path: Path, root: Path, label: str) -> None:
    """Require a non-symlink path to remain below an evidence root."""
    require_regular(path, label)
    try:
        if os.path.commonpath((os.path.realpath(path), os.path.realpath(root))) != os.path.realpath(root):
            fail(f"{label} must be inside its run root: {path}")
    except ValueError:
        fail(f"{label} is on an incompatible filesystem root: {path}")


def outside(path: Path, root: Path, label: str) -> None:
    try:
        if os.path.commonpath((os.path.realpath(path), os.path.realpath(root))) == os.path.realpath(root):
            fail(f"{label} must be outside {root}: {path}")
    except ValueError:
        fail(f"{label} is on an incompatible filesystem root: {path}")


def sha256_file(path: Path) -> str:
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


def read_json(path: Path, label: str) -> dict[str, Any]:
    require_regular(path, label)
    try:
        if path.stat().st_size > MAX_JSON_BYTES:
            fail(f"{label} exceeds the {MAX_JSON_BYTES} byte bound: {path}")
        with path.open("rb") as stream:
            value = json.load(stream)
    except ProofError:
        raise
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        fail(f"could not read {label} as JSON: {error}")
    if not isinstance(value, dict):
        fail(f"{label} must contain a top-level JSON object")
    return value


def descriptor(path: Path, label: str, candidate: Path | None = None) -> dict[str, str]:
    if candidate is not None:
        outside(path, candidate, label)
    require_regular(path, label)
    return {"path": str(path), "sha256": sha256_file(path)}


def string_value(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value:
        fail(f"{label} must be a non-empty string")
    return value


def positive_int(value: Any, label: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        fail(f"{label} must be a positive integer")
    return value


def nonnegative_int(value: Any, label: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        fail(f"{label} must be a non-negative integer")
    return value


def bool_true(value: Any, label: str) -> None:
    if value is not True:
        fail(f"{label} must be the observed boolean true")


def bool_value(parent: Mapping[str, Any], key: str, label: str) -> bool:
    value = parent.get(key)
    if not isinstance(value, bool):
        fail(f"{label}.{key} must be an observed boolean")
    return value


def object_value(parent: Mapping[str, Any], key: str, label: str) -> dict[str, Any]:
    value = parent.get(key)
    if not isinstance(value, dict):
        fail(f"{label}.{key} must be a JSON object")
    return value


def digest_value(value: Any, label: str) -> str:
    if not isinstance(value, str) or not SHA256_RE.fullmatch(value):
        fail(f"{label} must be a 64-character SHA-256 digest")
    return value.lower()


def package_hashes(package: Path) -> dict[str, str]:
    paths = {
        "manifest_sha256": package / "system.json",
        "host_provenance_sha256": package / "provenance/host/managed-host-provenance.json",
        "backend_sha256": package / "emulator/lib64/libgfxstream_backend.dylib",
    }
    return {
        key: sha256_file(require_file(path, f"candidate {key}"))
        for key, path in paths.items()
    }


def require_file(path: Path, label: str) -> Path:
    require_regular(path, label)
    return path


def require_output(path: Path, label: str, candidate: Path, roots: tuple[Path, ...]) -> None:
    if os.path.lexists(path):
        fail(f"{label} already exists; outputs are create-only: {path}")
    if not path.parent.exists() or path.parent.is_symlink() or not path.parent.is_dir():
        fail(f"{label} parent must be an existing non-symlink directory: {path.parent}")
    outside(path, candidate, label)
    for root in roots:
        outside(path, root, label)


def write_create_only(path: Path, data: bytes, label: str) -> None:
    fd = -1
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as stream:
            fd = -1
            stream.write(data)
    except OSError as error:
        if fd >= 0:
            os.close(fd)
        fail(f"could not create {label}: {error}")


def artifact_paths(args: argparse.Namespace, prefix: str) -> dict[str, Path]:
    return {
        "native_diagnostic_receipt": absolute(getattr(args, f"{prefix}_native_receipt"), f"--{prefix}-native-receipt"),
        "native_diagnostic_verification": absolute(getattr(args, f"{prefix}_verification"), f"--{prefix}-verification"),
        "raw_correctness": absolute(getattr(args, f"{prefix}_raw_correctness"), f"--{prefix}-raw-correctness"),
        "host_metal_metrics": absolute(getattr(args, f"{prefix}_metal_metrics"), f"--{prefix}-metal-metrics"),
        "host_surface_metrics": absolute(getattr(args, f"{prefix}_surface_metrics"), f"--{prefix}-surface-metrics"),
    }


def artifact_descriptors(paths: Mapping[str, Path], candidate: Path) -> dict[str, dict[str, str]]:
    return {key: descriptor(path, f"{key} artifact", candidate) for key, path in paths.items()}


def package_path_for(raw: str | None, candidate: Path, expected: Mapping[str, str]) -> Path:
    package = candidate if raw is None else absolute(raw, "--package-path")
    require_directory(package, "proof package")
    observed = package_hashes(package)
    for key, expected_value in expected.items():
        if observed[key] != expected_value:
            fail(f"proof package does not contain the candidate {key}")
    return package


def identity_source_object(raw: Mapping[str, Any], evidence: Mapping[str, Any]) -> Mapping[str, Any]:
    nested = evidence.get("identity")
    if isinstance(nested, dict):
        merged = dict(evidence)
        merged.update(nested)
        return merged
    return evidence if evidence else raw


def process_identity(raw: Mapping[str, Any], index: int | None, label: str) -> tuple[int, int]:
    processes = raw.get("processes")
    if not isinstance(processes, list):
        fail(f"{label} has no process list; normalized identity must contain engine_pid/player_pid")
    if index is None or index < 0 or index >= len(processes):
        fail(f"{label} requires a valid process index for the raw native-v3 identity")
    process = processes[index]
    if not isinstance(process, dict):
        fail(f"{label}.processes[{index}] must be an object")
    return positive_int(process.get("pid"), f"{label}.processes[{index}].pid"), positive_int(
        process.get("pidversion"), f"{label}.processes[{index}].pidversion"
    )


def normalize_identity(
    path: Path,
    evidence_path: Path,
    run_id: str,
    engine_index: int | None,
    player_index: int | None,
    candidate_manifest_sha256: str,
    root: Path,
    label: str,
) -> tuple[dict[str, Any], dict[str, str], dict[str, Any], dict[str, Any]]:
    real_inside(path, root, f"{label} identity")
    real_inside(evidence_path, root, f"{label} identity evidence")
    raw = read_json(path, f"{label} identity")
    evidence = read_json(evidence_path, f"{label} identity evidence")
    if evidence.get("schema") != IDENTITY_EVIDENCE_SCHEMA:
        fail(f"{label} identity evidence has an unsupported schema")
    if digest_value(evidence.get("manifest_sha256"), f"{label} identity evidence.manifest_sha256") != candidate_manifest_sha256:
        fail(f"{label} identity evidence is bound to another candidate manifest")
    source = identity_source_object(raw, evidence)

    raw_manifest = raw.get("manifest_sha256")
    if raw_manifest is not None and digest_value(raw_manifest, f"{label} identity.manifest_sha256") != candidate_manifest_sha256:
        fail(f"{label} identity is bound to another candidate manifest")
    evidence_manifest = evidence.get("manifest_sha256")
    if evidence_manifest is not None and digest_value(evidence_manifest, f"{label} identity evidence.manifest_sha256") != candidate_manifest_sha256:
        fail(f"{label} identity evidence is bound to another candidate manifest")

    def direct_int(key: str, raw_key: str | None = None) -> int:
        key_name = raw_key or key
        value = source.get(key_name)
        if value is not None:
            return positive_int(value, f"{label}.{key_name}")
        return -1

    engine_pid = direct_int("engine_pid")
    engine_pidversion = direct_int("engine_pidversion")
    player_pid = direct_int("player_pid")
    player_pidversion = direct_int("player_pidversion")
    if engine_pid < 0 or engine_pidversion < 0:
        engine_pid, engine_pidversion = process_identity(raw, engine_index, f"{label} engine")
    if player_pid < 0 or player_pidversion < 0:
        player_pid, player_pidversion = process_identity(raw, player_index, f"{label} player")

    session_epoch = string_value(source.get("session_epoch", raw.get("session_epoch")), f"{label}.session_epoch")
    boot_id = string_value(source.get("boot_id", raw.get("boot_id")), f"{label}.boot_id")
    service = string_value(
        source.get("surface_service_name", raw.get("surface_service_name")),
        f"{label}.surface_service_name",
    )
    if source.get("run_id") is not None and string_value(source.get("run_id"), f"{label}.run_id") != run_id:
        fail(f"{label}.run_id does not match --run-id")

    # These booleans must come from an observer result.  The assembler does
    # not infer player identity from a path, or identity-fence success from a
    # pair of matching integers.
    identity_fence_verified = bool_value(source, "identity_fence_verified", f"{label} identity evidence")
    same_engine_process = bool_value(source, "same_engine_process", f"{label} identity evidence")
    same_player_process = bool_value(source, "same_player_process", f"{label} identity evidence")
    bool_true(identity_fence_verified, f"{label}.identity_fence_verified")
    bool_true(same_engine_process, f"{label}.same_engine_process")
    bool_true(same_player_process, f"{label}.same_player_process")

    result = {
        "schema": DISPLAY_IDENTITY_SCHEMA,
        "identity_fence_verified": True,
        "run_id": run_id,
        "engine_pid": engine_pid,
        "engine_pidversion": engine_pidversion,
        "player_pid": player_pid,
        "player_pidversion": player_pidversion,
        "session_epoch": session_epoch,
        "boot_id": boot_id,
        "surface_service_name": service,
    }
    return result, descriptor(evidence_path, f"{label} identity evidence", candidate=None), raw, evidence


def validate_identity_file_manifest(
    source: Mapping[str, Any],
    path: Path,
    root: Path,
    label: str,
) -> None:
    """Check an observer's optional immutable file map when one is present.

    The native-v3 join records paths relative to its report root.  A final
    runner may choose either that root or the diagnostic subdirectory for
    ``--*-root``, so matching is by an unambiguous path suffix.  A map that
    names an artifact but disagrees on bytes is a hard failure; an identity
    report that has no file map is still checked by the five artifact hashes
    emitted into the envelope and revalidated later by Swift.
    """
    entries = source.get("files")
    if entries is None:
        return
    if not isinstance(entries, dict):
        fail(f"{label}.files must be an object when present")
    try:
        relative = path.relative_to(root).as_posix()
    except ValueError:
        fail(f"{label} artifact escaped its run root")
    matches: list[tuple[str, Mapping[str, Any]]] = []
    for raw_key, raw_entry in entries.items():
        if not isinstance(raw_key, str) or not isinstance(raw_entry, dict):
            fail(f"{label}.files contains a malformed entry")
        normalized_key = raw_key.replace("\\", "/").lstrip("./")
        if normalized_key == relative or normalized_key.endswith("/" + relative):
            matches.append((normalized_key, raw_entry))
    if len(matches) > 1:
        fail(f"{label}.files has ambiguous entries for {relative}")
    if not matches:
        return
    _, entry = matches[0]
    expected_digest = digest_value(entry.get("sha256"), f"{label}.files[{relative}].sha256")
    expected_bytes = positive_int(entry.get("bytes"), f"{label}.files[{relative}].bytes")
    actual_bytes = path.stat().st_size
    if actual_bytes != expected_bytes or sha256_file(path) != expected_digest:
        fail(f"{label} does not match the immutable observer file manifest: {path}")


def validate_graphics(
    path: Path,
    root: Path,
    label: str,
    candidate_manifest_sha256: str,
) -> tuple[dict[str, Any], dict[str, str]]:
    real_inside(path, root, f"{label} graphics evidence")
    evidence = read_json(path, f"{label} graphics evidence")
    if evidence.get("schema") != GRAPHICS_EVIDENCE_SCHEMA:
        fail(f"{label} graphics evidence has an unsupported schema")
    if digest_value(evidence.get("manifest_sha256"), f"{label} graphics evidence.manifest_sha256") != candidate_manifest_sha256:
        fail(f"{label} graphics evidence is bound to another candidate manifest")
    bool_true(evidence.get("host_gpu"), f"{label} graphics evidence.host_gpu")
    bool_true(evidence.get("angle_metal"), f"{label} graphics evidence.angle_metal")
    string_value(evidence.get("source"), f"{label} graphics evidence.source")
    string_value(evidence.get("renderer"), f"{label} graphics evidence.renderer")
    string_value(evidence.get("gpu_mode"), f"{label} graphics evidence.gpu_mode")
    return evidence, descriptor(path, f"{label} graphics evidence")


def validate_transport(
    path: Path,
    root: Path,
    metal: Mapping[str, Any],
    surface: Mapping[str, Any],
    label: str,
    candidate_manifest_sha256: str,
) -> tuple[dict[str, Any], dict[str, str]]:
    real_inside(path, root, f"{label} transport evidence")
    evidence = read_json(path, f"{label} transport evidence")
    if evidence.get("schema") != TRANSPORT_EVIDENCE_SCHEMA:
        fail(f"{label} transport evidence has an unsupported schema")
    if digest_value(evidence.get("manifest_sha256"), f"{label} transport evidence.manifest_sha256") != candidate_manifest_sha256:
        fail(f"{label} transport evidence is bound to another candidate manifest")
    if evidence.get("scope") != TRANSPORT_SCOPE:
        fail(f"{label} transport evidence.scope must be {TRANSPORT_SCOPE}")
    global_counters = evidence.get("global_fence_counters")
    if not isinstance(global_counters, dict):
        fail(f"{label} transport evidence.global_fence_counters must be an object")
    if global_counters.get("status") != "unavailable":
        fail(f"{label} transport evidence must explicitly mark global fence counters unavailable")
    reason = global_counters.get("reason")
    if not isinstance(reason, str) or not reason.strip():
        fail(f"{label} transport evidence.global_fence_counters.reason must explain the limitation")
    if any(key in evidence for key in ("fence_failures", "fence_timeouts", "unsignaled_slot_recycles")):
        fail(f"{label} transport evidence must not fabricate global fence counters")
    keys = (
        "cpu_pixel_bytes_copied",
        "staging_bytes",
        "surface_frames",
        "acknowledgement_failures",
    )
    values = {key: nonnegative_int(evidence.get(key), f"{label} transport evidence.{key}") for key in keys}
    values["scope"] = TRANSPORT_SCOPE
    values["global_fence_counters"] = {
        "status": "unavailable",
        "scope": TRANSPORT_SCOPE,
        "reason": reason.strip(),
    }
    if values["cpu_pixel_bytes_copied"] != nonnegative_int(metal.get("cpuPixelBytesCopied"), f"{label} host Metal metrics.cpuPixelBytesCopied"):
        fail(f"{label} transport cpu copy count disagrees with host Metal metrics")
    if values["staging_bytes"] != nonnegative_int(metal.get("stagingBytes"), f"{label} host Metal metrics.stagingBytes"):
        fail(f"{label} transport staging count disagrees with host Metal metrics")
    if values["surface_frames"] != nonnegative_int(surface.get("frames"), f"{label} host surface metrics.frames"):
        fail(f"{label} transport frame count disagrees with host surface metrics")
    if values["acknowledgement_failures"] != nonnegative_int(surface.get("acknowledgementFailures"), f"{label} host surface metrics.acknowledgementFailures"):
        fail(f"{label} transport acknowledgement count disagrees with host surface metrics")
    return values, descriptor(path, f"{label} transport evidence")


def validate_native_artifacts(
    paths: Mapping[str, Path],
    root: Path,
    identity: Mapping[str, Any],
    identity_sources: tuple[Mapping[str, Any], ...],
    candidate: Path,
    label: str,
) -> tuple[dict[str, dict[str, str]], dict[str, Any]]:
    for key, path in paths.items():
        real_inside(path, root, f"{label}.{key}")
        for source_index, source in enumerate(identity_sources):
            validate_identity_file_manifest(source, path, root, f"{label} identity source {source_index}")
    receipt = read_json(paths["native_diagnostic_receipt"], f"{label} native diagnostic receipt")
    verification = read_json(paths["native_diagnostic_verification"], f"{label} native diagnostic verification")
    raw = read_json(paths["raw_correctness"], f"{label} raw correctness")
    metal = read_json(paths["host_metal_metrics"], f"{label} host Metal metrics")
    surface = read_json(paths["host_surface_metrics"], f"{label} host surface metrics")
    expected_pid = identity["engine_pid"]
    expected_pidversion = identity["engine_pidversion"]
    expected_service = identity["surface_service_name"]

    if receipt.get("schema") != RECEIPT_SCHEMA or receipt.get("status") != "valid":
        fail(f"{label} native diagnostic receipt must be a valid v3 receipt")
    checker = object_value(receipt, "checker", f"{label} receipt")
    if checker.get("status") != "valid" or checker.get("returncode") != 0:
        fail(f"{label} receipt checker did not report a successful observed result")
    helper = object_value(receipt, "helper", f"{label} receipt")
    if helper.get("returncode") != 0:
        fail(f"{label} receipt helper did not report a successful observed result")
    validation = object_value(receipt, "native_validation", f"{label} receipt")
    for key, expected in (("frame_count", 19), ("distinct_barcode_ids", 19), ("raw_artifact_count", 19), ("marker_failure_count", 0)):
        if validation.get(key) != expected:
            fail(f"{label} receipt.native_validation.{key} must be {expected}")
    if validation.get("pixel_evidence") != "marker_validated":
        fail(f"{label} receipt has no marker-validated pixel evidence")
    held = object_value(validation, "held_frame", f"{label} receipt.native_validation")
    if held.get("attempted") is not True or held.get("status") != "valid" or held.get("unchanged_before_ack") is not True or held.get("producer_advanced") is not True:
        fail(f"{label} receipt held-frame lease evidence is incomplete")
    lease = object_value(validation, "lease_lifecycle", f"{label} receipt.native_validation")
    if lease.get("status") != "passed" or lease.get("full_lease_gate_passed") is not True:
        fail(f"{label} receipt lease evidence is incomplete")
    plan = object_value(receipt, "plan", f"{label} receipt")
    inputs = object_value(plan, "inputs", f"{label} receipt.plan")
    if inputs.get("expected_server_pid") != expected_pid or inputs.get("expected_server_pidversion") != expected_pidversion or inputs.get("surface_service_name") != expected_service:
        fail(f"{label} receipt plan identity does not match the observed engine/session")
    bounded = object_value(plan, "bounded_diagnostic", f"{label} receipt.plan")
    expected_plan = {"frames": 19, "bursts": 3, "competitor_frames": 3, "timeout_ms": 1500, "no_frame_retries": 600, "allow_marker_failures": False, "held_frame_check": True}
    for key, expected in expected_plan.items():
        if bounded.get(key) != expected:
            fail(f"{label} receipt.plan.bounded_diagnostic.{key} does not match the native diagnostic contract")

    if verification.get("schema") != VERIFICATION_SCHEMA or verification.get("status") != "valid":
        fail(f"{label} correctness verification must be valid v3")
    if verification.get("transport") != "native-iosurface-mach-send-right" or verification.get("frame_count") != 19 or verification.get("valid_frame_count") != 19 or verification.get("marker_failure_count") != 0 or verification.get("errors") != []:
        fail(f"{label} correctness verification has incomplete frame evidence")
    if verification.get("readback_scope") != "diagnostic_only" or verification.get("timing_scope") != "excluded_from_performance_measurement":
        fail(f"{label} correctness verification timing/readback scope is unsupported")
    vlease = object_value(verification, "lease_lifecycle", f"{label} verification")
    if vlease.get("status") != "passed" or vlease.get("full_lease_gate_passed") is not True:
        fail(f"{label} correctness verification lease evidence is incomplete")
    if verification.get("server_pid") != expected_pid or verification.get("server_pidversion") != expected_pidversion:
        fail(f"{label} correctness verification identity does not match the observed engine")

    if raw.get("schema") != RAW_SCHEMA or raw.get("transport") != "native-iosurface-mach-send-right":
        fail(f"{label} raw correctness report has an unsupported schema or transport")
    if raw.get("readback_scope") != "diagnostic_only" or raw.get("timing_scope") != "excluded_from_performance_measurement":
        fail(f"{label} raw correctness timing/readback scope is unsupported")
    if raw.get("server_pid") != expected_pid or raw.get("server_pidversion") != expected_pidversion or raw.get("pixel_evidence") != "marker_validated" or raw.get("marker_failure_count") != 0 or raw.get("errors") != []:
        fail(f"{label} raw correctness identity/pixel evidence is incomplete")
    frames = raw.get("frames")
    if not isinstance(frames, list) or len(frames) != 19:
        fail(f"{label} raw correctness must contain exactly 19 frames")
    nonzero = 0
    for index, frame in enumerate(frames):
        if not isinstance(frame, dict):
            fail(f"{label} raw correctness frame {index} is not an object")
        barcode = object_value(frame, "barcode", f"{label} raw frame {index}")
        if barcode.get("valid") is not True:
            fail(f"{label} raw correctness frame {index} is not marker-valid")
        readback = object_value(frame, "readback", f"{label} raw frame {index}")
        if readback.get("status") != "valid":
            fail(f"{label} raw correctness frame {index} readback is not valid")
        byte_count = positive_int(readback.get("byte_count"), f"{label} raw frame {index}.readback.byte_count")
        raw_file_name = string_value(readback.get("raw_file"), f"{label} raw frame {index}.readback.raw_file")
        raw_file = Path(raw_file_name)
        if not raw_file.is_absolute():
            raw_file = paths["raw_correctness"].parent / raw_file
        real_inside(raw_file, root, f"{label} raw frame {index} artifact")
        for source_index, source in enumerate(identity_sources):
            validate_identity_file_manifest(source, raw_file, root, f"{label} identity source {source_index}")
        if raw_file.stat().st_size != byte_count:
            fail(f"{label} raw frame {index} byte count does not match its artifact")
        if digest_value(readback.get("sha256"), f"{label} raw frame {index}.readback.sha256") != sha256_file(raw_file):
            fail(f"{label} raw frame {index} artifact hash does not match the report")
        nonzero += 1
    held_raw = object_value(raw, "held_frame", f"{label} raw correctness")
    if held_raw.get("status") != "valid" or held_raw.get("unchanged_before_ack") is not True or held_raw.get("producer_advanced") is not True:
        fail(f"{label} raw held-frame evidence is incomplete")

    if metal.get("schema") != 1 or metal.get("actualUploadMode") != "iosurface":
        fail(f"{label} host Metal metrics do not prove IOSurface upload")
    if nonnegative_int(metal.get("cpuPixelBytesCopied"), f"{label} host Metal metrics.cpuPixelBytesCopied") != 0 or nonnegative_int(metal.get("stagingBytes"), f"{label} host Metal metrics.stagingBytes") != 0 or nonnegative_int(metal.get("errors"), f"{label} host Metal metrics.errors") != 0 or nonnegative_int(metal.get("drawRetryExhausted"), f"{label} host Metal metrics.drawRetryExhausted") != 0 or nonnegative_int(metal.get("drawableUnavailable"), f"{label} host Metal metrics.drawableUnavailable") != 0:
        fail(f"{label} host Metal metrics contain a copy, error, retry, or drawable failure")
    if positive_int(metal.get("generation"), f"{label} host Metal metrics.generation") <= 0 or positive_int(metal.get("received"), f"{label} host Metal metrics.received") <= 0 or positive_int(metal.get("presented"), f"{label} host Metal metrics.presented") <= 0 or positive_int(metal.get("uniqueContentPresented"), f"{label} host Metal metrics.uniqueContentPresented") <= 0:
        fail(f"{label} host Metal metrics do not contain a positive presented frame")

    if surface.get("schema") != 2 or surface.get("serviceName") != expected_service:
        fail(f"{label} host surface metrics do not bind the observed service")
    string_value(surface.get("metricsGeneration"), f"{label} host surface metrics.metricsGeneration")
    if surface.get("expectedServerPID") != expected_pid or nonnegative_int(surface.get("errors"), f"{label} host surface metrics.errors") != 0 or nonnegative_int(surface.get("acknowledgementFailures"), f"{label} host surface metrics.acknowledgementFailures") != 0:
        fail(f"{label} host surface metrics contain an identity or acknowledgement failure")
    surface_frames = positive_int(surface.get("frames"), f"{label} host surface metrics.frames")
    if positive_int(surface.get("acknowledgements"), f"{label} host surface metrics.acknowledgements") <= 0:
        fail(f"{label} host surface metrics contain no acknowledged frame")

    artifacts = artifact_descriptors(paths, candidate)
    return artifacts, {"raw": raw, "metal": metal, "surface": surface, "pixel_sample_count": len(frames), "nonzero_pixel_sample_count": nonzero, "surface_frames": surface_frames}


def validate_restart(
    path: Path,
    first: Mapping[str, Any],
    second: Mapping[str, Any],
    first_pixels: int,
    second_pixels: int,
    candidate_manifest_sha256: str,
) -> tuple[dict[str, Any], dict[str, str]]:
    require_regular(path, "restart evidence")
    evidence = read_json(path, "restart evidence")
    if evidence.get("schema") != RESTART_EVIDENCE_SCHEMA:
        fail("restart evidence has an unsupported schema")
    if digest_value(evidence.get("manifest_sha256"), "restart evidence.manifest_sha256") != candidate_manifest_sha256:
        fail("restart evidence is bound to another candidate manifest")
    for key in ("restart_verified", "attempted", "clean_stop", "second_boot_fence_verified", "second_iosurface_frame_progressed", "session_epochs_distinct"):
        bool_true(evidence.get(key), f"restart evidence.{key}")
    if evidence.get("first_exit_status") != 0 or evidence.get("second_exit_status") != 0:
        fail("restart evidence must report zero exit status for both runs")
    if first["session_epoch"] == second["session_epoch"] or first["boot_id"] == second["boot_id"]:
        fail("two native runs reuse a session or boot identity")
    if (first["engine_pid"], first["engine_pidversion"]) == (second["engine_pid"], second["engine_pidversion"]):
        fail("two native runs reuse the engine process identity")
    if (first["player_pid"], first["player_pidversion"]) == (second["player_pid"], second["player_pidversion"]):
        fail("two native runs reuse the player process identity")
    expected_fields = {
        "first_session_epoch": first["session_epoch"],
        "second_session_epoch": second["session_epoch"],
        "first_boot_id": first["boot_id"],
        "second_boot_id": second["boot_id"],
        "first_engine_pid": first["engine_pid"],
        "second_engine_pid": second["engine_pid"],
        "first_player_pid": first["player_pid"],
        "second_player_pid": second["player_pid"],
    }
    for key, expected in expected_fields.items():
        if key in evidence and evidence[key] != expected:
            fail(f"restart evidence.{key} does not match the run identity")
    return {
        "restart_verified": True,
        "attempted": True,
        "clean_stop": True,
        "second_boot_fence_verified": True,
        "second_iosurface_frame_progressed": True,
        "session_epochs_distinct": True,
        "first_exit_status": 0,
        "second_exit_status": 0,
        "second_pixel_sample_count": second_pixels,
        "second_nonzero_pixel_sample_count": second_pixels,
        "second_engine_pid": second["engine_pid"],
        "second_engine_pidversion": second["engine_pidversion"],
        "second_player_pid": second["player_pid"],
        "second_player_pidversion": second["player_pidversion"],
        "second_session_epoch": second["session_epoch"],
        "second_boot_id": second["boot_id"],
        "second_surface_service_name": second["surface_service_name"],
    }, descriptor(path, "restart evidence")


def build(args: argparse.Namespace) -> tuple[bytes, bytes]:
    candidate = absolute(args.candidate_package, "--candidate-package")
    require_directory(candidate, "candidate package")
    expected = package_hashes(candidate)
    package = package_path_for(args.package_path, candidate, expected)
    run_id = string_value(args.run_id, "--run-id")
    first_root = absolute(args.first_root, "--first-root")
    second_root = absolute(args.second_root, "--second-root")
    require_directory(first_root, "first run root")
    require_directory(second_root, "second run root")
    if first_root == second_root or os.path.realpath(first_root) == os.path.realpath(second_root):
        fail("first and second native diagnostic directories must be distinct")

    first_identity, first_identity_descriptor, first_identity_raw, first_identity_evidence = normalize_identity(
        absolute(args.first_identity, "--first-identity"),
        absolute(args.first_identity_evidence, "--first-identity-evidence"),
        run_id,
        args.first_engine_process_index,
        args.first_player_process_index,
        expected["manifest_sha256"],
        first_root,
        "first",
    )
    second_identity, second_identity_descriptor, second_identity_raw, second_identity_evidence = normalize_identity(
        absolute(args.second_identity, "--second-identity"),
        absolute(args.second_identity_evidence, "--second-identity-evidence"),
        run_id,
        args.second_engine_process_index,
        args.second_player_process_index,
        expected["manifest_sha256"],
        second_root,
        "second",
    )
    first_graphics, first_graphics_descriptor = validate_graphics(
        absolute(args.first_graphics_evidence, "--first-graphics-evidence"),
        first_root,
        "first",
        expected["manifest_sha256"],
    )
    second_graphics, second_graphics_descriptor = validate_graphics(
        absolute(args.second_graphics_evidence, "--second-graphics-evidence"),
        second_root,
        "second",
        expected["manifest_sha256"],
    )
    first_paths = artifact_paths(args, "first")
    second_paths = artifact_paths(args, "second")
    first_descriptors, first_stats = validate_native_artifacts(
        first_paths,
        first_root,
        first_identity,
        (first_identity_raw, first_identity_evidence),
        candidate,
        "first",
    )
    second_descriptors, second_stats = validate_native_artifacts(
        second_paths,
        second_root,
        second_identity,
        (second_identity_raw, second_identity_evidence),
        candidate,
        "second",
    )
    first_transport, first_transport_descriptor = validate_transport(
        absolute(args.first_transport_evidence, "--first-transport-evidence"),
        first_root,
        first_stats["metal"],
        first_stats["surface"],
        "first",
        expected["manifest_sha256"],
    )
    second_transport, second_transport_descriptor = validate_transport(
        absolute(args.second_transport_evidence, "--second-transport-evidence"),
        second_root,
        second_stats["metal"],
        second_stats["surface"],
        "second",
        expected["manifest_sha256"],
    )
    restart, restart_descriptor = validate_restart(
        absolute(args.restart_evidence, "--restart-evidence"),
        first_identity,
        second_identity,
        first_stats["pixel_sample_count"],
        second_stats["pixel_sample_count"],
        expected["manifest_sha256"],
    )

    # Do not create either output until every source has been read, hashed,
    # parsed, and cross-checked.  The output paths are fenced against every
    # evidence root so an output cannot become an input through a symlink.
    envelope_path = absolute(args.execution_envelope, "--execution-envelope")
    proof_path = absolute(args.display_proof, "--display-proof")
    roots = (first_root, second_root)
    require_output(envelope_path, "execution envelope", candidate, roots)
    require_output(proof_path, "display proof", candidate, roots)
    if envelope_path == proof_path:
        fail("execution envelope and display proof must be separate files")

    def diagnostics(descriptors: Mapping[str, dict[str, str]], transport: Mapping[str, Any], transport_descriptor: Mapping[str, str], identity_descriptor: Mapping[str, str], graphics_descriptor: Mapping[str, str]) -> dict[str, Any]:
        return {
            **dict(descriptors),
            "transport_observation": dict(transport_descriptor),
            "identity_observation": dict(identity_descriptor),
            "graphics_observation": dict(graphics_descriptor),
            "transport_values": dict(transport),
        }

    first_diagnostics = diagnostics(first_descriptors, first_transport, first_transport_descriptor, first_identity_descriptor, first_graphics_descriptor)
    second_diagnostics = diagnostics(second_descriptors, second_transport, second_transport_descriptor, second_identity_descriptor, second_graphics_descriptor)
    observer = {
        "schema": OBSERVER_SCHEMA,
        "source": "native-runtime-observer",
        "identity_fence_verified": True,
        "first": first_identity,
        "second": second_identity,
    }
    envelope = {
        "schema": ENVELOPE_SCHEMA,
        "candidate_manifest_sha256": expected["manifest_sha256"],
        "proof_path": str(proof_path),
        "package_path": str(package),
        "observer_identity": observer,
        "first": {"identity": first_identity, "diagnostics": first_diagnostics},
        "second": {"identity": second_identity, "diagnostics": second_diagnostics},
        "assembler": {
            "schema": "meomeoplayer.gpu0042-native-proof-assembler.v1",
            "identity_scope": "two-native-display-runs",
            "managed_lifecycle_joined": False,
        },
    }
    envelope_data = (json.dumps(envelope, indent=2, sort_keys=True) + "\n").encode("utf-8")
    envelope_sha = hashlib.sha256(envelope_data).hexdigest()
    native = {
        "schema": NATIVE_SCHEMA,
        "proof_manifest_sha256": expected["manifest_sha256"],
        "proof_host_provenance_sha256": expected["host_provenance_sha256"],
        "proof_backend_sha256": expected["backend_sha256"],
        "host_gpu": bool(first_graphics["host_gpu"]),
        "angle_metal": bool(first_graphics["angle_metal"]),
        **{key: first_descriptors[key] for key in ("native_diagnostic_receipt", "native_diagnostic_verification", "raw_correctness", "host_metal_metrics", "host_surface_metrics")},
        "execution_envelope": {"path": str(envelope_path), "sha256": envelope_sha},
        "iosurface": {
            "transport": "iosurface",
            "native": True,
            "pixel_sample_count": first_stats["pixel_sample_count"],
            "nonzero_pixel_sample_count": first_stats["nonzero_pixel_sample_count"],
            **first_transport,
        },
        "identity": {
            "schema": DISPLAY_IDENTITY_SCHEMA,
            "run_id": run_id,
            "identity_fence_verified": True,
            "same_engine_process": True,
            "same_player_process": True,
            **{key: first_identity[key] for key in ("engine_pid", "engine_pidversion", "player_pid", "player_pidversion", "session_epoch", "boot_id", "surface_service_name")},
        },
        "restart": restart,
        "assembler": {
            "schema": "meomeoplayer.gpu0042-native-proof-assembler.v1",
            "graphics_observation": first_graphics_descriptor,
            "transport_observation": first_transport_descriptor,
            "first_identity_observation": first_identity_descriptor,
            "second_identity_observation": second_identity_descriptor,
            "second_graphics_observation": second_graphics_descriptor,
            "second_transport_observation": second_transport_descriptor,
            "restart_observation": restart_descriptor,
            "second_artifacts": second_descriptors,
            "second_pixel_sample_count": second_stats["pixel_sample_count"],
            "second_nonzero_pixel_sample_count": second_stats["nonzero_pixel_sample_count"],
            "managed_lifecycle_joined": False,
        },
    }
    proof = {"package_path": str(package), "gpu0042_native": native}
    proof_data = (json.dumps(proof, indent=2, sort_keys=True) + "\n").encode("utf-8")
    if len(proof_data) > MAX_JSON_BYTES or len(envelope_data) > MAX_JSON_BYTES:
        fail("generated proof or execution envelope exceeds the 16 MiB bound")
    return envelope_data, proof_data


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Assemble a strict GPU0042 native IOSurface proof from two completed observer runs; no VM, ADB, GUI, or capture.")
    p.add_argument("--candidate-package", required=True, help="absolute current .meomeosystem directory")
    p.add_argument("--package-path", help="absolute package path recorded in the proof; defaults to candidate package")
    p.add_argument("--run-id", required=True, help="one opaque native display run ID shared by first and second identity records")
    for prefix, title in (("first", "first"), ("second", "second")):
        p.add_argument(f"--{prefix}-root", required=True, help=f"absolute {title} native diagnostic directory")
        p.add_argument(f"--{prefix}-identity", required=True, help=f"absolute {title} raw/normalized identity JSON")
        p.add_argument(f"--{prefix}-identity-evidence", required=True, help=f"absolute {title} identity observer JSON")
        p.add_argument(f"--{prefix}-graphics-evidence", required=True, help=f"absolute {title} observed host GPU/ANGLE Metal JSON")
        p.add_argument(f"--{prefix}-transport-evidence", required=True, help=f"absolute {title} observed copy/fence/lease metrics JSON")
        p.add_argument(f"--{prefix}-native-receipt", required=True, help=f"absolute {title} native-diagnostic-receipt.json")
        p.add_argument(f"--{prefix}-verification", required=True, help=f"absolute {title} iosurface-correctness-verification.json")
        p.add_argument(f"--{prefix}-raw-correctness", required=True, help=f"absolute {title} iosurface-correctness.json")
        p.add_argument(f"--{prefix}-metal-metrics", required=True, help=f"absolute {title} host Metal metrics JSON")
        p.add_argument(f"--{prefix}-surface-metrics", required=True, help=f"absolute {title} host IOSurface metrics JSON")
        p.add_argument(f"--{prefix}-engine-process-index", type=int, help=f"index of engine in raw {title} identity.processes")
        p.add_argument(f"--{prefix}-player-process-index", type=int, help=f"index of player in raw {title} identity.processes")
    p.add_argument("--restart-evidence", required=True, help="absolute observed clean-stop/restart identity evidence JSON")
    p.add_argument("--execution-envelope", required=True, help="absolute new create-only envelope JSON")
    p.add_argument("--display-proof", required=True, help="absolute new create-only GPU0042 display proof JSON")
    return p


def main(argv: list[str]) -> int:
    args = parser().parse_args(argv)
    try:
        envelope_data, proof_data = build(args)
        envelope_path = absolute(args.execution_envelope, "--execution-envelope")
        proof_path = absolute(args.display_proof, "--display-proof")
        write_create_only(envelope_path, envelope_data, "execution envelope")
        try:
            write_create_only(proof_path, proof_data, "display proof")
        except Exception:
            # The envelope is intentionally never replaced or rewritten.  A
            # failed second create leaves a visible artifact for the operator
            # to inspect/remove before retrying with fresh output paths.
            raise
        print(json.dumps({"execution_envelope": str(envelope_path), "display_proof": str(proof_path), "schema": NATIVE_SCHEMA}, sort_keys=True))
        return 0
    except ProofError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
