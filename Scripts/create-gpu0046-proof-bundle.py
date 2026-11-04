#!/usr/bin/env python3
"""Join a GPU0046 lifecycle report and native IOSurface proof.

This is the GPU0046 counterpart to ``create-gpu0042-proof-bundle.py``.  It
reuses only the bounded path, hash, lifecycle, identity, and descriptor
validators from the GPU0042 producer; the display key and every outer schema
are checked explicitly here.  A GPU0042 proof therefore cannot be relabeled
by changing a command-line argument or copying a field-preserving JSON file.

The command is create-only and offline.  It never starts Android, uses ADB,
captures a window, reads pixels, or changes a managed package.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import math
import os
import re
import sys
from pathlib import Path
from typing import Any, Mapping


GPU0042_BUNDLE = Path(__file__).with_name("create-gpu0042-proof-bundle.py")


def _load_shared_helpers() -> Any:
    spec = importlib.util.spec_from_file_location(
        "meomeo_gpu0042_bundle_helpers", GPU0042_BUNDLE
    )
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load shared bundle helpers: {GPU0042_BUNDLE}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


g42 = _load_shared_helpers()

SCHEMA = "meomeoplayer.gpu0046-proof-bundle.v1"
LIFECYCLE_SCHEMA = "meomeoplayer.managed-android-long-lifecycle.v1"
LIFECYCLE_IDENTITY_SCHEMA = "meomeoplayer.gpu0046-lifecycle-run-identity.v1"
DISPLAY_IDENTITY_SCHEMA = "meomeoplayer.gpu0046-display-run-identity.v1"
ENVELOPE_SCHEMA = "meomeoplayer.gpu0046-native-execution-envelope.v1"
OBSERVER_SCHEMA = "meomeoplayer.gpu0046-native-observer-identity.v1"
IDENTITY_EVIDENCE_SCHEMA = "meomeoplayer.gpu0046-native-identity-observation.v1"
GRAPHICS_EVIDENCE_SCHEMA = "meomeoplayer.gpu0046-native-graphics-observation.v1"
TRANSPORT_EVIDENCE_SCHEMA = "meomeoplayer.gpu0046-native-transport-observation.v1"
NATIVE_SCHEMA = "meomeoplayer.gpu0046-native-iosurface-proof.v1"
NATIVE_KEY = "gpu0046_native"
DISPLAY_COMPONENT = "native-iosurface-diagnostic-gpu0046"
TRANSPORT_SCOPE = "native-diagnostic-and-current-metrics"
MAX_JSON_BYTES = 16 * 1024 * 1024
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")


def _configure_shared_helpers() -> None:
    # The shared lifecycle and descriptor validators use these module-level
    # family constants.  The GPU0042 display builder is never invoked.
    g42.LIFECYCLE_IDENTITY_SCHEMA = LIFECYCLE_IDENTITY_SCHEMA
    g42.DISPLAY_IDENTITY_SCHEMA = DISPLAY_IDENTITY_SCHEMA
    g42.ENVELOPE_SCHEMA = ENVELOPE_SCHEMA
    g42.OBSERVER_SCHEMA = OBSERVER_SCHEMA


_configure_shared_helpers()
object_value = g42.object_value


def fail(message: str) -> None:
    raise g42.BundleError(message)


def require_digest(value: Any, label: str) -> str:
    if not isinstance(value, str) or not SHA256_RE.fullmatch(value):
        fail(f"{label} must be a 64-character SHA-256 digest")
    return value.lower()


def nonnegative_int(value: Any, label: str) -> int:
    if (
        isinstance(value, bool)
        or not isinstance(value, (int, float))
        or not math.isfinite(float(value))
        or not float(value).is_integer()
        or value < 0
    ):
        fail(f"{label} must be a non-negative integer")
    return int(value)


def _number(value: Any, label: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(float(value)):
        fail(f"{label} must be a finite JSON number")
    return float(value)


def _integer(parent: Mapping[str, Any], key: str, label: str) -> int:
    value = parent.get(key)
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(float(value)):
        fail(f"{label}.{key} must be an integer")
    if not float(value).is_integer():
        fail(f"{label}.{key} must be an integer")
    return int(value)


def _array(parent: Mapping[str, Any], key: str, label: str) -> list[Any]:
    value = parent.get(key)
    if not isinstance(value, list):
        fail(f"{label}.{key} must be an array")
    return value


def _positive_number(parent: Mapping[str, Any], key: str, label: str) -> float:
    value = _number(parent.get(key), f"{label}.{key}")
    if value <= 0:
        fail(f"{label}.{key} must be positive")
    return value


def _require_frame_progress(frame: Mapping[str, Any], label: str) -> None:
    published = _integer(frame, "published_frame_count", label)
    sequence_start = _integer(frame, "sequence_start", label)
    sequence_end = _integer(frame, "sequence_end", label)
    sequence_delta = _integer(frame, "sequence_delta", label)
    sequence_gaps = _integer(frame, "sequence_gap_count", label)
    interval_samples = _integer(frame, "interval_sample_count", label)
    first = _number(frame.get("first_arrival_uptime"), f"{label}.first_arrival_uptime")
    last = _number(frame.get("last_arrival_uptime"), f"{label}.last_arrival_uptime")
    if not (
        published > 0
        and sequence_start >= 0
        and sequence_end > sequence_start
        and sequence_delta > 0
        and sequence_end - sequence_start == sequence_delta
        and sequence_gaps >= 0
        and sequence_gaps == sequence_delta - published
        and interval_samples > 0
        and first > 0
        and last >= first
    ):
        fail(f"{label} does not show frame progress")


def validate_gpu0046_lifecycle(
    proof_path: Path,
    candidate: Path,
    expected: Mapping[str, str],
    run_id: str,
) -> dict[str, Any]:
    """Apply the GPU0046 lifecycle gates that the Swift reviewer enforces.

    The older GPU0042 producer intentionally performs only the shared identity
    join.  GPU0046 is a new promotion boundary, so its producer must reject a
    report whose booleans are true but whose 900-second workload, context
    visits, frame progression, pixel probe, or renderer evidence is absent.
    """

    identity = g42.validate_lifecycle(proof_path, candidate, expected, run_id)
    proof = g42.read_json(proof_path, "GPU0046 lifecycle proof")

    configuration = object_value(proof, "configuration", "GPU0046 lifecycle proof")
    if configuration.get("graphics") != "host":
        fail("GPU0046 lifecycle proof.configuration.graphics must be host")
    display_width = _integer(configuration, "display_width", "GPU0046 lifecycle proof.configuration")
    display_height = _integer(configuration, "display_height", "GPU0046 lifecycle proof.configuration")
    if display_width <= 0 or display_height <= 0:
        fail("GPU0046 lifecycle proof configuration display dimensions must be positive")

    display = object_value(proof, "display", "GPU0046 lifecycle proof")
    if display.get("transport") != "iosurface" or display.get("uses_iosurface") is not True:
        fail("GPU0046 lifecycle proof must report the IOSurface display transport")
    if _integer(display, "width", "GPU0046 lifecycle proof.display") != display_width:
        fail("GPU0046 display.width does not match configuration.display_width")
    if _integer(display, "height", "GPU0046 lifecycle proof.display") != display_height:
        fail("GPU0046 display.height does not match configuration.display_height")
    _positive_number(display, "frame_sequence", "GPU0046 lifecycle proof.display")
    _positive_number(display, "fps", "GPU0046 lifecycle proof.display")
    _positive_number(display, "last_frame_arrival_uptime", "GPU0046 lifecycle proof.display")

    graphics = object_value(proof, "graphics_declaration", "GPU0046 lifecycle proof")
    if graphics.get("backend") != "angle-metal":
        fail("GPU0046 lifecycle proof.graphics_declaration.backend must be angle-metal")
    environment = object_value(graphics, "environment", "GPU0046 lifecycle proof.graphics_declaration")
    if environment.get("ANGLE_DEFAULT_PLATFORM") != "metal":
        fail("GPU0046 lifecycle proof must declare ANGLE_DEFAULT_PLATFORM=metal")
    if environment.get("ANDROID_EGL_ON_EGL") != "1":
        fail("GPU0046 lifecycle proof must declare ANDROID_EGL_ON_EGL=1")

    renderer = object_value(proof, "renderer_proof", "GPU0046 lifecycle proof")
    for key in ("hardware_evidence", "angle_evidence", "metal_evidence"):
        if renderer.get(key) is not True:
            fail(f"GPU0046 lifecycle proof.renderer_proof.{key} must be true")
    if "software_markers" in renderer:
        markers = renderer["software_markers"]
        if not isinstance(markers, list):
            fail("GPU0046 lifecycle proof.renderer_proof.software_markers must be an array")
        if markers:
            fail("GPU0046 lifecycle proof contains software renderer markers")

    requested = _positive_number(proof, "duration_requested_seconds", "GPU0046 lifecycle proof")
    if requested < 900:
        fail("GPU0046 lifecycle proof requested runtime is shorter than 900 seconds")
    if "elapsed_seconds" in proof and _number(proof["elapsed_seconds"], "GPU0046 lifecycle proof.elapsed_seconds") < requested:
        fail("GPU0046 lifecycle proof total elapsed runtime is shorter than requested")

    workload = object_value(proof, "workload", "GPU0046 lifecycle proof")
    workload_requested = _number(workload.get("requested_duration_seconds"), "GPU0046 workload.requested_duration_seconds")
    workload_elapsed = _number(workload.get("duration_seconds"), "GPU0046 workload.duration_seconds")
    if not (
        workload_requested >= 900
        and workload_elapsed >= 900
        and workload_elapsed >= workload_requested
        and workload_requested >= requested
    ):
        fail("GPU0046 workload is shorter than the requested 900-second run")
    if workload.get("transport") != "native DisplayBridge IOSurface":
        fail("GPU0046 workload must use native DisplayBridge IOSurface")
    if workload.get("online_games") is not False:
        fail("GPU0046 workload.online_games must be false")
    contexts = _array(workload, "contexts", "GPU0046 lifecycle proof.workload")
    context_names = {
        item.get("name")
        for item in contexts
        if isinstance(item, dict) and isinstance(item.get("name"), str)
    }
    if not {"home", "settings"}.issubset(context_names):
        fail("GPU0046 workload did not visit Home and Settings")
    _require_frame_progress(
        object_value(workload, "frame_arrival", "GPU0046 lifecycle proof.workload"),
        "GPU0046 workload.frame_arrival",
    )
    pixel_probe = object_value(workload, "pixel_probe", "GPU0046 lifecycle proof.workload")
    sample_count = _integer(pixel_probe, "sample_count", "GPU0046 workload.pixel_probe")
    nonzero_count = _integer(pixel_probe, "nonzero_sample_count", "GPU0046 workload.pixel_probe")
    if sample_count < 1 or nonzero_count < 1 or nonzero_count > sample_count:
        fail("GPU0046 workload.pixel_probe did not observe nonzero content")

    progress = object_value(proof, "progress", "GPU0046 lifecycle proof")
    progress_elapsed = _number(progress.get("elapsed_seconds"), "GPU0046 progress.elapsed_seconds")
    progress_requested = _number(progress.get("requested_duration_seconds"), "GPU0046 progress.requested_duration_seconds")
    if progress_elapsed < 900 or progress_requested < 900:
        fail("GPU0046 progress receipt is shorter than 900 seconds")
    if progress.get("online_games") is not False:
        fail("GPU0046 progress.online_games must be false")
    _require_frame_progress(
        object_value(progress, "frame_arrival", "GPU0046 lifecycle proof.progress"),
        "GPU0046 progress.frame_arrival",
    )

    cleanup = object_value(proof, "cleanup", "GPU0046 lifecycle proof")
    if "errors" in cleanup:
        errors = cleanup["errors"]
        if not isinstance(errors, list):
            fail("GPU0046 cleanup.errors must be an array")
        if errors:
            fail("GPU0046 cleanup contains errors")
    for key in ("runtime_stopped", "runtime_reset", "runtime_removed", "runtime_log_preserved"):
        if cleanup.get(key) is not True:
            fail(f"GPU0046 cleanup.{key} must be true")
    if cleanup.get("runtime_exit_status") != 0:
        fail("GPU0046 cleanup.runtime_exit_status must be zero")
    netsim = object_value(cleanup, "netsim_cleanup", "GPU0046 lifecycle proof.cleanup")
    for key in ("observed", "process_gone", "ini_removed"):
        if netsim.get(key) is not True:
            fail(f"GPU0046 cleanup.netsim_cleanup.{key} must be true")
    if netsim.get("forced") is not False:
        fail("GPU0046 cleanup.netsim_cleanup.forced must be false")
    g42.string_value(netsim, "ini_path", "GPU0046 lifecycle proof.cleanup.netsim_cleanup")

    diagnostics = object_value(proof, "diagnostics_after_stop", "GPU0046 lifecycle proof")
    for key in ("new_engine_reports", "new_runtime_artifacts"):
        values = _array(diagnostics, key, "GPU0046 lifecycle proof.diagnostics_after_stop")
        if values:
            fail(f"GPU0046 diagnostics_after_stop.{key} must be empty")
    return identity


def validate_transport_host_metrics(
    transport_values: Mapping[str, Any],
    metal_metrics: Mapping[str, Any],
    surface_metrics: Mapping[str, Any],
    label: str,
) -> None:
    """Bind copied transport counters to the observed host metric artifacts."""

    if metal_metrics.get("schema") != 1 or metal_metrics.get("actualUploadMode") != "iosurface":
        fail(f"{label} host Metal metrics do not prove IOSurface upload")
    if surface_metrics.get("schema") != 2:
        fail(f"{label} host surface metrics have an unsupported schema")
    expected = {
        "cpu_pixel_bytes_copied": nonnegative_int(
            metal_metrics.get("cpuPixelBytesCopied"),
            f"{label} host Metal metrics.cpuPixelBytesCopied",
        ),
        "staging_bytes": nonnegative_int(
            metal_metrics.get("stagingBytes"),
            f"{label} host Metal metrics.stagingBytes",
        ),
        "surface_frames": nonnegative_int(
            surface_metrics.get("frames"),
            f"{label} host surface metrics.frames",
        ),
        "acknowledgement_failures": nonnegative_int(
            surface_metrics.get("acknowledgementFailures"),
            f"{label} host surface metrics.acknowledgementFailures",
        ),
    }
    for key, observed in expected.items():
        if transport_values.get(key) != observed:
            fail(f"{label} transport_values.{key} disagrees with host metrics")


def validate_display_restart(
    first: Mapping[str, Any],
    second: Mapping[str, Any],
    restart: Mapping[str, Any],
    label: str,
) -> None:
    """Apply the same two-run restart identity fence as the Swift reviewer."""

    if first["session_epoch"] == second["session_epoch"]:
        fail(f"{label} reuses the same session epoch")
    if (first["engine_pid"], first["engine_pidversion"]) == (
        second["engine_pid"],
        second["engine_pidversion"],
    ):
        fail(f"{label} reuses the same engine process identity")
    if (first["player_pid"], first["player_pidversion"]) == (
        second["player_pid"],
        second["player_pidversion"],
    ):
        fail(f"{label} reuses the same player process identity")
    if first["boot_id"] == second["boot_id"]:
        fail(f"{label} reuses the same boot ID")
    for key in (
        "restart_verified",
        "attempted",
        "clean_stop",
        "second_boot_fence_verified",
        "second_iosurface_frame_progressed",
        "session_epochs_distinct",
    ):
        g42.bool_true(restart, key, label)
    if restart.get("first_exit_status") != 0 or restart.get("second_exit_status") != 0:
        fail(f"{label} must report zero exit status for both runs")
    second_boot_id = g42.string_value(restart, "second_boot_id", label)
    if second_boot_id != second["boot_id"]:
        fail(f"{label}.second_boot_id does not match the second execution identity")
    if "first_boot_id" in restart and restart["first_boot_id"] != first["boot_id"]:
        fail(f"{label}.first_boot_id does not match the first execution identity")


def validate_transport_values(native: Mapping[str, Any], label: str) -> None:
    iosurface = g42.object_value(native, "iosurface", label)
    if iosurface.get("transport") != "iosurface":
        fail(f"{label}.iosurface.transport must be iosurface")
    if iosurface.get("native") is not True:
        fail(f"{label}.iosurface.native must be the observed boolean true")
    direct_fence_keys = ("fence_failures", "fence_timeouts", "unsignaled_slot_recycles")
    has_direct_fence_counter = any(key in iosurface for key in direct_fence_keys)
    if has_direct_fence_counter:
        if "global_fence_counters" in iosurface or not all(
            key in iosurface for key in direct_fence_keys
        ):
            fail(
                f"{label}.iosurface must use either complete direct fence counters "
                "or explicit unavailable global counters"
            )
        direct_fence_values = {
            key: nonnegative_int(iosurface.get(key), f"{label}.iosurface.{key}")
            for key in direct_fence_keys
        }
        for key, value in direct_fence_values.items():
            if value != 0:
                fail(f"{label}.iosurface.{key} must be zero, got {value}")
    else:
        global_counters = g42.object_value(
            iosurface, "global_fence_counters", f"{label}.iosurface"
        )
        if global_counters.get("status") != "unavailable":
            fail(f"{label}.iosurface.global_fence_counters.status must be unavailable")
        if global_counters.get("scope") != TRANSPORT_SCOPE:
            fail(
                f"{label}.iosurface.global_fence_counters.scope must be "
                f"{TRANSPORT_SCOPE}"
            )
        reason = global_counters.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            fail(
                f"{label}.iosurface.global_fence_counters.reason must explain the limitation"
            )
    values = {
        key: nonnegative_int(iosurface.get(key), f"{label}.iosurface.{key}")
        for key in (
            "cpu_pixel_bytes_copied",
            "staging_bytes",
            "surface_frames",
            "acknowledgement_failures",
        )
    }
    for key in (
        "cpu_pixel_bytes_copied",
        "staging_bytes",
        "acknowledgement_failures",
    ):
        if values[key] != 0:
            fail(f"{label}.iosurface.{key} must be zero, got {values[key]}")
    lease = g42.object_value(iosurface, "lease_lifecycle", f"{label}.iosurface")
    if lease.get("status") != "passed" or lease.get("full_lease_gate_passed") is not True:
        fail(f"{label}.iosurface.lease_lifecycle must contain a passed full lease gate")
    if values["surface_frames"] <= 0:
        fail(f"{label}.iosurface.surface_frames must be positive")


def validate_observation_descriptors(
    diagnostics: Mapping[str, Any],
    label: str,
    candidate: Path,
    expected_manifest_sha256: str,
    run_id: str,
    expected_identity: Mapping[str, Any],
) -> dict[str, Any]:
    """Revalidate every GPU0046 per-run observation descriptor and values.

    The native proof assembler records transport, graphics, and identity
    evidence separately from the five v3 diagnostic artifacts.  The bundle
    producer hashes and schema-checks all three records for both runs, then
    binds the copied transport values to the transport record instead of
    trusting a summary-only field.
    """

    g42.validate_artifact_descriptors(diagnostics, f"{label}.diagnostics", candidate)

    def load_descriptor(key: str, schema: str) -> dict[str, Any]:
        descriptor = g42.object_value(diagnostics, key, f"{label}.diagnostics")
        path = g42.absolute_path(
            g42.string_value(descriptor, "path", f"{label}.diagnostics.{key}"),
            f"{label}.diagnostics.{key}.path",
        )
        expected = require_digest(
            descriptor.get("sha256"), f"{label}.diagnostics.{key}.sha256"
        )
        actual = g42.descriptor(path, f"{label}.diagnostics.{key}", candidate)["sha256"]
        if actual != expected:
            fail(f"{label}.diagnostics.{key}.sha256 does not match the artifact bytes")
        evidence = g42.read_json(path, f"{label} {key}")
        if evidence.get("schema") != schema:
            fail(f"{label} {key} has an unsupported GPU0046 schema")
        if require_digest(
            evidence.get("manifest_sha256"), f"{label} {key}.manifest_sha256"
        ) != expected_manifest_sha256:
            fail(f"{label} {key} is bound to another candidate manifest")
        return evidence

    identity = load_descriptor("identity_observation", IDENTITY_EVIDENCE_SCHEMA)
    graphics = load_descriptor("graphics_observation", GRAPHICS_EVIDENCE_SCHEMA)
    transport = load_descriptor("transport_observation", TRANSPORT_EVIDENCE_SCHEMA)
    identity_source = dict(identity)
    nested_identity = identity.get("identity")
    if isinstance(nested_identity, dict):
        nested_schema = nested_identity.get("schema")
        if nested_schema is not None and nested_schema != DISPLAY_IDENTITY_SCHEMA:
            fail(f"{label} identity observation has an unsupported nested identity schema")
        identity_source.update(nested_identity)
    if identity_source.get("run_id") != run_id:
        fail(f"{label} identity observation.run_id does not match the GPU0046 display run")
    for key in (
        "identity_fence_verified",
        "same_engine_process",
        "same_player_process",
    ):
        if identity_source.get(key) is not True:
            fail(f"{label} identity observation.{key} must be the observed boolean true")
        if expected_identity.get(key) is not True:
            fail(f"{label} execution identity.{key} must be the observed boolean true")
    for key in (
        "engine_pid",
        "engine_pidversion",
        "player_pid",
        "player_pidversion",
        "session_epoch",
        "boot_id",
        "surface_service_name",
    ):
        if identity_source.get(key) != expected_identity.get(key):
            fail(f"{label} identity observation.{key} does not match its execution identity")
    if graphics.get("host_gpu") is not True or graphics.get("angle_metal") is not True:
        fail(f"{label} graphics observation does not prove Host GPU and ANGLE Metal")
    if not isinstance(graphics.get("source"), str) or not graphics["source"].strip():
        fail(f"{label} graphics.source must be a non-empty string")
    for key in ("renderer", "gpu_mode"):
        value = graphics.get(key)
        if not isinstance(value, str) or not value.strip():
            fail(f"{label} graphics.{key} must be a non-empty string")
    for evidence_name, evidence in (("graphics", graphics), ("transport", transport)):
        observed_run_id = evidence.get("run_id")
        if observed_run_id is not None and observed_run_id != run_id:
            fail(f"{label} {evidence_name} observation.run_id does not match the GPU0046 display run")
    if transport.get("scope") != TRANSPORT_SCOPE:
        fail(f"{label} transport observation.scope must be {TRANSPORT_SCOPE}")

    copied_values = g42.object_value(
        diagnostics, "transport_values", f"{label}.diagnostics"
    )
    def load_artifact_object(key: str) -> dict[str, Any]:
        descriptor = g42.object_value(diagnostics, key, f"{label}.diagnostics")
        path = g42.absolute_path(
            g42.string_value(descriptor, "path", f"{label}.diagnostics.{key}"),
            f"{label}.diagnostics.{key}.path",
        )
        expected = require_digest(
            descriptor.get("sha256"), f"{label}.diagnostics.{key}.sha256"
        )
        actual = g42.descriptor(path, f"{label}.diagnostics.{key}", candidate)["sha256"]
        if actual != expected:
            fail(f"{label}.diagnostics.{key}.sha256 does not match the artifact bytes")
        return g42.read_json(path, f"{label} {key}")

    metal_metrics = load_artifact_object("host_metal_metrics")
    surface_metrics = load_artifact_object("host_surface_metrics")
    validate_transport_host_metrics(copied_values, metal_metrics, surface_metrics, label)
    transport_probe = {
        "iosurface": {
            "transport": "iosurface",
            "native": True,
            **copied_values,
            # Transport values are checked independently of the native proof's
            # lease object here; the native proof checks the actual lease gate.
            "lease_lifecycle": {
                "status": "passed",
                "full_lease_gate_passed": True,
            },
        }
    }
    validate_transport_values(transport_probe, label)
    for key in (
        "cpu_pixel_bytes_copied",
        "staging_bytes",
        "surface_frames",
        "acknowledgement_failures",
        "fence_failures",
        "fence_timeouts",
        "unsignaled_slot_recycles",
    ):
        if key in transport or key in copied_values:
            if transport.get(key) != copied_values.get(key):
                fail(f"{label} transport_values.{key} disagrees with transport evidence")
    if "global_fence_counters" in transport or "global_fence_counters" in copied_values:
        if transport.get("global_fence_counters") != copied_values.get("global_fence_counters"):
            fail(f"{label} transport_values.global_fence_counters disagrees with transport evidence")
    return {
        "identity": identity,
        "graphics": graphics,
        "transport": transport,
        "transport_values": copied_values,
    }


def validate_display(
    proof_path: Path,
    candidate: Path,
    expected: Mapping[str, str],
    run_id: str,
) -> dict[str, Any]:
    def validate_identity_with_flags(
        value: Mapping[str, Any],
        label: str,
    ) -> dict[str, Any]:
        validated = g42.validate_display_identity(value, run_id, label)
        for key in (
            "identity_fence_verified",
            "same_engine_process",
            "same_player_process",
        ):
            g42.bool_true(value, key, label)
            validated[key] = value[key]
        return validated

    proof = g42.read_json(proof_path, "display proof")
    native = g42.object_value(proof, NATIVE_KEY, "display proof")
    if native.get("schema") != NATIVE_SCHEMA:
        fail("display proof has an unsupported GPU0046 native schema")
    for key, label in (
        ("proof_manifest_sha256", "display proof manifest"),
        ("proof_host_provenance_sha256", "display proof host provenance"),
        ("proof_backend_sha256", "display proof backend"),
    ):
        if require_digest(native.get(key), label) != expected[key.removeprefix("proof_")]:
            fail(f"{label} does not bind the candidate")
    if native.get("host_gpu") is not True or native.get("angle_metal") is not True:
        fail("display proof must report Host GPU and ANGLE Metal")
    validate_transport_values(native, "display proof.gpu0046_native")
    g42.validate_artifact_descriptors(native, "display proof.gpu0046_native", candidate)

    display_package = g42.bind_observed_package(
        proof, candidate, expected, "display proof"
    )
    envelope_descriptor = g42.object_value(
        native, "execution_envelope", "display proof.gpu0046_native"
    )
    envelope_path = g42.absolute_path(
        g42.string_value(envelope_descriptor, "path", "display envelope"),
        "display envelope.path",
    )
    envelope_expected = require_digest(
        envelope_descriptor.get("sha256"), "display envelope.sha256"
    )
    envelope_actual = g42.descriptor(
        envelope_path, "display envelope", candidate
    )["sha256"]
    if envelope_actual != envelope_expected:
        fail("display envelope.sha256 does not match the artifact bytes")
    envelope = g42.read_json(envelope_path, "display execution envelope")
    if envelope.get("schema") != ENVELOPE_SCHEMA:
        fail("display execution envelope has an unsupported GPU0046 schema")
    if require_digest(
        envelope.get("candidate_manifest_sha256"),
        "display envelope manifest",
    ) != expected["manifest_sha256"]:
        fail("display execution envelope is bound to another candidate")
    if g42.absolute_path(
        g42.string_value(envelope, "proof_path", "display execution envelope"),
        "display envelope.proof_path",
    ) != proof_path:
        fail("display execution envelope.proof_path does not match --display-proof")
    if g42.absolute_path(
        g42.string_value(envelope, "package_path", "display execution envelope"),
        "display envelope.package_path",
    ) != display_package:
        fail("display execution envelope.package_path does not match display proof")

    observer = g42.object_value(
        envelope, "observer_identity", "display execution envelope"
    )
    if observer.get("schema") != OBSERVER_SCHEMA or observer.get("source") != "native-runtime-observer":
        fail("display execution envelope observer identity is unsupported")
    if observer.get("identity_fence_verified") is not True:
        fail("display execution envelope observer identity fence is not verified")
    first_run = g42.object_value(envelope, "first", "display execution envelope")
    second_run = g42.object_value(envelope, "second", "display execution envelope")
    first = validate_identity_with_flags(
        g42.object_value(first_run, "identity", "display envelope.first"),
        "display envelope.first.identity",
    )
    second = validate_identity_with_flags(
        g42.object_value(second_run, "identity", "display envelope.second"),
        "display envelope.second.identity",
    )
    restart = g42.object_value(native, "restart", "display proof.gpu0046_native")
    validate_display_restart(
        first,
        second,
        restart,
        "display proof.gpu0046_native.restart",
    )

    observer_first = validate_identity_with_flags(
        g42.object_value(observer, "first", "display observer"),
        "display observer.first",
    )
    observer_second = validate_identity_with_flags(
        g42.object_value(observer, "second", "display observer"),
        "display observer.second",
    )

    def identity_fields(identity: Mapping[str, Any]) -> tuple[Any, ...]:
        return tuple(
            identity[key]
            for key in (
                "engine_pid",
                "engine_pidversion",
                "player_pid",
                "player_pidversion",
                "session_epoch",
                "boot_id",
                "surface_service_name",
            )
        )

    if identity_fields(observer_first) != identity_fields(first) or identity_fields(observer_second) != identity_fields(second):
        fail("display observer identities do not match the execution identities")
    first_diagnostics = g42.object_value(
        first_run, "diagnostics", "display envelope.first"
    )
    second_diagnostics = g42.object_value(
        second_run, "diagnostics", "display envelope.second"
    )
    first_observations = validate_observation_descriptors(
        first_diagnostics,
        "display envelope.first",
        candidate,
        expected["manifest_sha256"],
        run_id,
        first,
    )
    validate_observation_descriptors(
        second_diagnostics,
        "display envelope.second",
        candidate,
        expected["manifest_sha256"],
        run_id,
        second,
    )
    native_iosurface = g42.object_value(
        native, "iosurface", "display proof.gpu0046_native"
    )
    first_values = first_observations["transport_values"]
    for key in (
        "cpu_pixel_bytes_copied",
        "staging_bytes",
        "surface_frames",
        "acknowledgement_failures",
        "fence_failures",
        "fence_timeouts",
        "unsignaled_slot_recycles",
        "global_fence_counters",
    ):
        if key in first_values or key in native_iosurface:
            if first_values.get(key) != native_iosurface.get(key):
                fail(
                    f"display proof first transport value {key} does not match "
                    "gpu0046_native.iosurface"
                )
    first_native = g42.validate_display_identity(
        g42.object_value(native, "identity", "display proof.gpu0046_native"),
        run_id,
        "display proof.gpu0046_native.identity",
    )
    if identity_fields(first_native) != identity_fields(first):
        fail("display proof first identity does not match the execution envelope")
    return {"first": first_native, "second": second}


def build_bundle(args: argparse.Namespace) -> dict[str, Any]:
    candidate = g42.absolute_path(args.candidate_package, "--candidate-package")
    g42.require_directory(candidate, "candidate package")
    expected = g42.package_key_hashes(candidate, "candidate package")
    lifecycle_path = g42.absolute_path(args.lifecycle_proof, "--lifecycle-proof")
    display_path = g42.absolute_path(args.display_proof, "--display-proof")
    output = g42.absolute_path(args.output, "--output")
    g42.outside(lifecycle_path, candidate, "lifecycle proof")
    g42.outside(display_path, candidate, "display proof")
    g42.outside(output, candidate, "output")
    if lifecycle_path == display_path:
        fail("lifecycle and display proofs must be separate artifacts")
    lifecycle_identity = validate_gpu0046_lifecycle(
        lifecycle_path, candidate, expected, args.lifecycle_run_id
    )
    display_identities = validate_display(
        display_path, candidate, expected, args.display_run_id
    )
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
            "proof": g42.descriptor(lifecycle_path, "lifecycle proof", candidate),
            "identity": lifecycle_identity,
        },
        "display_run": {
            "component": DISPLAY_COMPONENT,
            "run_id": args.display_run_id,
            "identity_fence_verified": True,
            "proof": g42.descriptor(display_path, "display proof", candidate),
            "first": display_identities["first"],
            "second": display_identities["second"],
        },
    }


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(
        description=(
            "Join completed GPU0046 lifecycle and native IOSurface artifacts "
            "into a create-only proof-bundle envelope. No VM, ADB, GUI, or capture."
        )
    )
    result.add_argument("--candidate-package", required=True, help="absolute current .meomeosystem directory")
    result.add_argument("--lifecycle-proof", required=True, help="absolute passed/complete native900 JSON report")
    result.add_argument("--lifecycle-run-id", required=True, help="opaque ID assigned to this lifecycle report")
    result.add_argument("--display-proof", required=True, help="absolute GPU0046 native display proof")
    result.add_argument("--display-run-id", required=True, help="opaque ID assigned to this display run")
    result.add_argument("--output", required=True, help="absolute new output JSON path; existing paths are rejected")
    return result


def main(argv: list[str]) -> int:
    args = parser().parse_args(argv)
    try:
        output = g42.absolute_path(args.output, "--output")
        if os.path.lexists(output):
            fail(f"output already exists: {output}")
        if not output.parent.exists() or output.parent.is_symlink() or not output.parent.is_dir():
            fail(f"output parent must be an existing non-symlink directory: {output.parent}")
        bundle = build_bundle(args)
        data = (json.dumps(bundle, indent=2, sort_keys=True) + "\n").encode("utf-8")
        if len(data) > MAX_JSON_BYTES:
            fail(f"generated GPU0046 proof bundle exceeds the {MAX_JSON_BYTES} byte bound")
        g42.write_create_only(output, data, "GPU0046 proof bundle")
        print(json.dumps({"output": str(output), "schema": SCHEMA}, sort_keys=True))
        return 0
    except g42.BundleError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"error: could not create proof bundle: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
