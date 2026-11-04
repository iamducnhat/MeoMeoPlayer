#!/usr/bin/env python3
"""Assemble a bounded GPU0046 native display proof from two real runs.

GPU0046 has a separate proof family because its host backend and process-scoped
identity selector are different from GPU0042.  This producer reuses the
bounded path, hash, identity, diagnostic, and restart validators from the
GPU0042 assembler, but supplies a distinct schema family.  It never
launches a VM, uses ADB, captures a window, or turns a requested profile into
an observed renderer claim.

The native-v3 observer may either expose direct per-run fence counters or omit
those process-global counters.  When they are omitted, the transport report
must preserve that limitation explicitly as
``global_fence_counters: {status: unavailable, scope, reason}``; it must not
add per-run zeroes for counters that were never observed.  The actual
copy/staging/acknowledgement metrics, native receipt/verification lease gate,
and restart evidence remain required in either form.

All outputs are create-only JSON files (mode 0600).  Use fresh paths for every
attempt.  A separate GPU0046 proof-bundle command joins this native proof to
the independently produced managed Android lifecycle proof.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import sys
from pathlib import Path
from typing import Any, Mapping


GPU0042_ASSEMBLER = Path(__file__).with_name("assemble-gpu0042-native-proof.py")


def _load_gpu0042_helpers() -> Any:
    spec = importlib.util.spec_from_file_location("meomeo_gpu0042_assembler_helpers", GPU0042_ASSEMBLER)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load shared assembler helpers: {GPU0042_ASSEMBLER}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


g42 = _load_gpu0042_helpers()

NATIVE_SCHEMA = "meomeoplayer.gpu0046-native-iosurface-proof.v1"
ENVELOPE_SCHEMA = "meomeoplayer.gpu0046-native-execution-envelope.v1"
OBSERVER_SCHEMA = "meomeoplayer.gpu0046-native-observer-identity.v1"
DISPLAY_IDENTITY_SCHEMA = "meomeoplayer.gpu0046-display-run-identity.v1"
IDENTITY_EVIDENCE_SCHEMA = "meomeoplayer.gpu0046-native-identity-observation.v1"
GRAPHICS_EVIDENCE_SCHEMA = "meomeoplayer.gpu0046-native-graphics-observation.v1"
TRANSPORT_EVIDENCE_SCHEMA = "meomeoplayer.gpu0046-native-transport-observation.v1"
RESTART_EVIDENCE_SCHEMA = "meomeoplayer.gpu0046-native-restart-observation.v1"
ASSEMBLER_SCHEMA = "meomeoplayer.gpu0046-native-proof-assembler.v1"
NATIVE_KEY = "gpu0046_native"
DISPLAY_COMPONENT = "native-iosurface-diagnostic-gpu0046"


def _configure_shared_validators() -> None:
    """Parameterize the shared validators for the GPU0046 family.

    The imported module only exposes pure file/evidence validators.  Its
    GPU0042 output builder is never called here, so no GPU0042 proof can be
    relabeled by this command.
    """

    g42.DISPLAY_IDENTITY_SCHEMA = DISPLAY_IDENTITY_SCHEMA
    g42.IDENTITY_EVIDENCE_SCHEMA = IDENTITY_EVIDENCE_SCHEMA
    g42.GRAPHICS_EVIDENCE_SCHEMA = GRAPHICS_EVIDENCE_SCHEMA
    g42.TRANSPORT_EVIDENCE_SCHEMA = TRANSPORT_EVIDENCE_SCHEMA
    g42.RESTART_EVIDENCE_SCHEMA = RESTART_EVIDENCE_SCHEMA


_configure_shared_validators()


def fail(message: str) -> None:
    raise g42.ProofError(message)


def validate_gpu0046_transport(
    path: Path,
    root: Path,
    metal: Mapping[str, Any],
    surface: Mapping[str, Any],
    label: str,
    candidate_manifest_sha256: str,
) -> tuple[dict[str, Any], dict[str, str]]:
    """Validate transport counters without manufacturing fence observations.

    The GPU0046 family preserves either observed direct fence counters or the
    native observer's explicit limitation for process-global fence counters.
    Copy, staging, frame, and acknowledgement counters still come from the
    observed host metrics and must agree exactly.
    """

    g42.real_inside(path, root, f"{label} transport evidence")
    evidence = g42.read_json(path, f"{label} transport evidence")
    if evidence.get("schema") != TRANSPORT_EVIDENCE_SCHEMA:
        fail(f"{label} transport evidence has an unsupported GPU0046 schema")
    if g42.digest_value(evidence.get("manifest_sha256"), f"{label} transport evidence.manifest_sha256") != candidate_manifest_sha256:
        fail(f"{label} transport evidence is bound to another candidate manifest")
    if evidence.get("scope") != g42.TRANSPORT_SCOPE:
        fail(f"{label} transport evidence.scope must be {g42.TRANSPORT_SCOPE}")
    direct_fence_keys = ("fence_failures", "fence_timeouts", "unsignaled_slot_recycles")
    has_direct_fence_counter = any(key in evidence for key in direct_fence_keys)
    global_counters: dict[str, str] | None = None
    direct_fence_values: dict[str, int] = {}
    if has_direct_fence_counter:
        if "global_fence_counters" in evidence or not all(key in evidence for key in direct_fence_keys):
            fail(
                f"{label} transport evidence must use either complete direct fence counters "
                "or explicit unavailable global counters"
            )
        direct_fence_values = {
            key: g42.nonnegative_int(evidence.get(key), f"{label} transport evidence.{key}")
            for key in direct_fence_keys
        }
        for key, value in direct_fence_values.items():
            if value != 0:
                fail(f"{label} transport evidence requires {key}=0, got {value}")
    else:
        raw_global_counters = evidence.get("global_fence_counters")
        if not isinstance(raw_global_counters, dict):
            fail(f"{label} transport evidence.global_fence_counters must be an object")
        if raw_global_counters.get("status") != "unavailable":
            fail(f"{label} transport evidence.global_fence_counters.status must be unavailable")
        if raw_global_counters.get("scope") != g42.TRANSPORT_SCOPE:
            fail(f"{label} transport evidence.global_fence_counters.scope must be {g42.TRANSPORT_SCOPE}")
        reason = raw_global_counters.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            fail(f"{label} transport evidence.global_fence_counters.reason must explain the limitation")
        global_counters = {
            "status": "unavailable",
            "scope": g42.TRANSPORT_SCOPE,
            # Preserve the observer's exact explanation.  Whitespace is
            # allowed around a non-empty reason, and the Swift reviewer and
            # proof bundle compare this field exactly after JSON decoding.
            "reason": reason,
        }

    keys = (
        "cpu_pixel_bytes_copied",
        "staging_bytes",
        "surface_frames",
        "acknowledgement_failures",
    )
    values = {
        key: g42.nonnegative_int(evidence.get(key), f"{label} transport evidence.{key}")
        for key in keys
    }
    for key in ("cpu_pixel_bytes_copied", "staging_bytes", "acknowledgement_failures"):
        value = values[key]
        if value != 0:
            fail(f"{label} transport evidence requires {key}=0, got {value}")

    if values["cpu_pixel_bytes_copied"] != g42.nonnegative_int(
        metal.get("cpuPixelBytesCopied"), f"{label} host Metal metrics.cpuPixelBytesCopied"
    ):
        fail(f"{label} transport cpu copy count disagrees with host Metal metrics")
    if values["staging_bytes"] != g42.nonnegative_int(
        metal.get("stagingBytes"), f"{label} host Metal metrics.stagingBytes"
    ):
        fail(f"{label} transport staging count disagrees with host Metal metrics")
    if values["surface_frames"] != g42.nonnegative_int(
        surface.get("frames"), f"{label} host surface metrics.frames"
    ):
        fail(f"{label} transport frame count disagrees with host surface metrics")
    if values["acknowledgement_failures"] != g42.nonnegative_int(
        surface.get("acknowledgementFailures"), f"{label} host surface metrics.acknowledgementFailures"
    ):
        fail(f"{label} transport acknowledgement count disagrees with host surface metrics")
    if global_counters is not None:
        values["global_fence_counters"] = global_counters
    else:
        values.update(direct_fence_values)
    return values, g42.descriptor(path, f"{label} transport evidence")


def validate_identity_evidence(
    evidence: Mapping[str, Any],
    normalized: Mapping[str, Any],
    label: str,
) -> None:
    """Require the source-bound identity observation used for normalization.

    ``normalize_identity`` can recover process IDs from the raw native-v3
    process list for compatibility with older observer files.  GPU0046's
    nested evidence record is the source-bound record that the final host
    review hashes, so a record with missing or conflicting normalized fields
    must not be emitted into the new proof family.
    """

    nested = evidence.get("identity")
    if isinstance(nested, dict):
        nested_schema = nested.get("schema")
        if nested_schema is not None and nested_schema != DISPLAY_IDENTITY_SCHEMA:
            fail(f"{label} identity evidence has an unsupported nested schema")
    source = g42.identity_source_object({}, evidence)
    # Keep all three observer assertions in the normalized identity that is
    # copied into the execution envelope.  They are evidence fields, not
    # values inferred from matching PIDs; the bundle and Swift reviewer must
    # see the same explicit booleans.
    for key in (
        "identity_fence_verified",
        "same_engine_process",
        "same_player_process",
    ):
        if source.get(key) is not True:
            fail(f"{label} identity evidence.{key} must be the observed boolean true")
        normalized[key] = source[key]
    for key in (
        "run_id",
        "engine_pid",
        "engine_pidversion",
        "player_pid",
        "player_pidversion",
        "session_epoch",
        "boot_id",
        "surface_service_name",
        "identity_fence_verified",
        "same_engine_process",
        "same_player_process",
    ):
        if source.get(key) != normalized.get(key):
            fail(f"{label} identity evidence.{key} does not match normalized identity")


def _artifact_paths(args: argparse.Namespace, prefix: str) -> dict[str, Path]:
    return g42.artifact_paths(args, prefix)


def build(args: argparse.Namespace) -> tuple[bytes, bytes]:
    candidate = g42.absolute(args.candidate_package, "--candidate-package")
    g42.require_directory(candidate, "candidate package")
    expected = g42.package_hashes(candidate)
    package = g42.package_path_for(args.package_path, candidate, expected)
    run_id = g42.string_value(args.run_id, "--run-id")
    first_root = g42.absolute(args.first_root, "--first-root")
    second_root = g42.absolute(args.second_root, "--second-root")
    g42.require_directory(first_root, "first run root")
    g42.require_directory(second_root, "second run root")
    if first_root == second_root or os.path.realpath(first_root) == os.path.realpath(second_root):
        fail("first and second native diagnostic directories must be distinct")

    first_identity, first_identity_descriptor, first_identity_raw, first_identity_evidence = g42.normalize_identity(
        g42.absolute(args.first_identity, "--first-identity"),
        g42.absolute(args.first_identity_evidence, "--first-identity-evidence"),
        run_id,
        args.first_engine_process_index,
        args.first_player_process_index,
        expected["manifest_sha256"],
        first_root,
        "first",
    )
    second_identity, second_identity_descriptor, second_identity_raw, second_identity_evidence = g42.normalize_identity(
        g42.absolute(args.second_identity, "--second-identity"),
        g42.absolute(args.second_identity_evidence, "--second-identity-evidence"),
        run_id,
        args.second_engine_process_index,
        args.second_player_process_index,
        expected["manifest_sha256"],
        second_root,
        "second",
    )
    validate_identity_evidence(first_identity_evidence, first_identity, "first")
    validate_identity_evidence(second_identity_evidence, second_identity, "second")
    first_graphics, first_graphics_descriptor = g42.validate_graphics(
        g42.absolute(args.first_graphics_evidence, "--first-graphics-evidence"),
        first_root,
        "first",
        expected["manifest_sha256"],
    )
    second_graphics, second_graphics_descriptor = g42.validate_graphics(
        g42.absolute(args.second_graphics_evidence, "--second-graphics-evidence"),
        second_root,
        "second",
        expected["manifest_sha256"],
    )
    first_descriptors, first_stats = g42.validate_native_artifacts(
        _artifact_paths(args, "first"),
        first_root,
        first_identity,
        (first_identity_raw, first_identity_evidence),
        candidate,
        "first",
    )
    second_descriptors, second_stats = g42.validate_native_artifacts(
        _artifact_paths(args, "second"),
        second_root,
        second_identity,
        (second_identity_raw, second_identity_evidence),
        candidate,
        "second",
    )
    # The full lease gate is part of the native diagnostic receipt and
    # verification contract.  Preserve that observed object in the proof;
    # do not synthesize a second lease result in the transport metrics.
    first_receipt = g42.read_json(
        _artifact_paths(args, "first")["native_diagnostic_receipt"],
        "first native diagnostic receipt",
    )
    first_validation = g42.object_value(first_receipt, "native_validation", "first native diagnostic receipt")
    first_lease = dict(
        g42.object_value(first_validation, "lease_lifecycle", "first native diagnostic receipt.native_validation")
    )
    if first_lease.get("status") != "passed" or first_lease.get("full_lease_gate_passed") is not True:
        fail("first native diagnostic receipt does not contain a passed full lease gate")
    first_transport, first_transport_descriptor = validate_gpu0046_transport(
        g42.absolute(args.first_transport_evidence, "--first-transport-evidence"),
        first_root,
        first_stats["metal"],
        first_stats["surface"],
        "first",
        expected["manifest_sha256"],
    )
    second_transport, second_transport_descriptor = validate_gpu0046_transport(
        g42.absolute(args.second_transport_evidence, "--second-transport-evidence"),
        second_root,
        second_stats["metal"],
        second_stats["surface"],
        "second",
        expected["manifest_sha256"],
    )
    restart, restart_descriptor = g42.validate_restart(
        g42.absolute(args.restart_evidence, "--restart-evidence"),
        first_identity,
        second_identity,
        first_stats["pixel_sample_count"],
        second_stats["pixel_sample_count"],
        expected["manifest_sha256"],
    )

    envelope_path = g42.absolute(args.execution_envelope, "--execution-envelope")
    proof_path = g42.absolute(args.display_proof, "--display-proof")
    roots = (first_root, second_root)
    g42.require_output(envelope_path, "execution envelope", candidate, roots)
    g42.require_output(proof_path, "display proof", candidate, roots)
    if envelope_path == proof_path:
        fail("execution envelope and display proof must be separate files")

    def diagnostics(
        descriptors: Mapping[str, dict[str, str]],
        transport: Mapping[str, Any],
        transport_descriptor: Mapping[str, str],
        identity_descriptor: Mapping[str, str],
        graphics_descriptor: Mapping[str, str],
    ) -> dict[str, Any]:
        return {
            **dict(descriptors),
            "transport_observation": dict(transport_descriptor),
            "identity_observation": dict(identity_descriptor),
            "graphics_observation": dict(graphics_descriptor),
            "transport_values": dict(transport),
        }

    first_diagnostics = diagnostics(
        first_descriptors,
        first_transport,
        first_transport_descriptor,
        first_identity_descriptor,
        first_graphics_descriptor,
    )
    second_diagnostics = diagnostics(
        second_descriptors,
        second_transport,
        second_transport_descriptor,
        second_identity_descriptor,
        second_graphics_descriptor,
    )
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
            "schema": ASSEMBLER_SCHEMA,
            "identity_scope": "two-native-display-runs",
            "display_component": DISPLAY_COMPONENT,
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
        **{
            key: first_descriptors[key]
            for key in (
                "native_diagnostic_receipt",
                "native_diagnostic_verification",
                "raw_correctness",
                "host_metal_metrics",
                "host_surface_metrics",
            )
        },
        "execution_envelope": {"path": str(envelope_path), "sha256": envelope_sha},
        "iosurface": {
            "transport": "iosurface",
            "native": True,
            "pixel_sample_count": first_stats["pixel_sample_count"],
            "nonzero_pixel_sample_count": first_stats["nonzero_pixel_sample_count"],
            "lease_lifecycle": first_lease,
            **first_transport,
        },
        "identity": {
            "schema": DISPLAY_IDENTITY_SCHEMA,
            "run_id": run_id,
            "identity_fence_verified": first_identity["identity_fence_verified"],
            "same_engine_process": first_identity["same_engine_process"],
            "same_player_process": first_identity["same_player_process"],
            **{
                key: first_identity[key]
                for key in (
                    "engine_pid",
                    "engine_pidversion",
                    "player_pid",
                    "player_pidversion",
                    "session_epoch",
                    "boot_id",
                    "surface_service_name",
                )
            },
        },
        "restart": restart,
        "assembler": {
            "schema": ASSEMBLER_SCHEMA,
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
            "display_component": DISPLAY_COMPONENT,
            "managed_lifecycle_joined": False,
        },
    }
    proof = {"package_path": str(package), NATIVE_KEY: native}
    proof_data = (json.dumps(proof, indent=2, sort_keys=True) + "\n").encode("utf-8")
    if len(proof_data) > g42.MAX_JSON_BYTES or len(envelope_data) > g42.MAX_JSON_BYTES:
        fail("generated GPU0046 proof or execution envelope exceeds the 16 MiB bound")
    return envelope_data, proof_data


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description=(
            "Assemble a strict GPU0046 native IOSurface proof from two completed "
            "observer runs; no VM, ADB, GUI, or capture."
        )
    )
    p.add_argument("--candidate-package", required=True, help="absolute current .meomeosystem directory")
    p.add_argument("--package-path", help="absolute package path recorded in the proof; defaults to candidate package")
    p.add_argument("--run-id", required=True, help="one opaque native display run ID shared by both identity records")
    for prefix, title in (("first", "first"), ("second", "second")):
        p.add_argument(f"--{prefix}-root", required=True, help=f"absolute {title} native diagnostic directory")
        p.add_argument(f"--{prefix}-identity", required=True, help=f"absolute {title} raw/normalized identity JSON")
        p.add_argument(f"--{prefix}-identity-evidence", required=True, help=f"absolute {title} GPU0046 identity observer JSON")
        p.add_argument(f"--{prefix}-graphics-evidence", required=True, help=f"absolute {title} observed host GPU/ANGLE Metal JSON")
        p.add_argument(f"--{prefix}-transport-evidence", required=True, help=f"absolute {title} GPU0046 transport/fence/lease metrics JSON")
        p.add_argument(f"--{prefix}-native-receipt", required=True, help=f"absolute {title} native-diagnostic-receipt.json")
        p.add_argument(f"--{prefix}-verification", required=True, help=f"absolute {title} iosurface-correctness-verification.json")
        p.add_argument(f"--{prefix}-raw-correctness", required=True, help=f"absolute {title} iosurface-correctness.json")
        p.add_argument(f"--{prefix}-metal-metrics", required=True, help=f"absolute {title} host Metal metrics JSON")
        p.add_argument(f"--{prefix}-surface-metrics", required=True, help=f"absolute {title} host IOSurface metrics JSON")
        p.add_argument(f"--{prefix}-engine-process-index", type=int, help=f"index of engine in raw {title} identity.processes")
        p.add_argument(f"--{prefix}-player-process-index", type=int, help=f"index of player in raw {title} identity.processes")
    p.add_argument("--restart-evidence", required=True, help="absolute observed clean-stop/restart identity evidence JSON")
    p.add_argument("--execution-envelope", required=True, help="absolute new create-only GPU0046 envelope JSON")
    p.add_argument("--display-proof", required=True, help="absolute new create-only GPU0046 display proof JSON")
    return p


def main(argv: list[str]) -> int:
    args = parser().parse_args(argv)
    try:
        envelope_data, proof_data = build(args)
        envelope_path = g42.absolute(args.execution_envelope, "--execution-envelope")
        proof_path = g42.absolute(args.display_proof, "--display-proof")
        g42.write_create_only(envelope_path, envelope_data, "GPU0046 execution envelope")
        g42.write_create_only(proof_path, proof_data, "GPU0046 display proof")
        print(
            json.dumps(
                {
                    "execution_envelope": str(envelope_path),
                    "display_proof": str(proof_path),
                    "schema": NATIVE_SCHEMA,
                },
                sort_keys=True,
            )
        )
        return 0
    except g42.ProofError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
