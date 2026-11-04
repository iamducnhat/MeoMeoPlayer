#!/usr/bin/env python3
"""Focused offline contract tests for the GPU0046 proof producers."""

from __future__ import annotations

import importlib.util
import json
import copy
import tempfile
import unittest
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[2]


def load_script(name: str, module_name: str) -> Any:
    path = ROOT / "Scripts" / name
    spec = importlib.util.spec_from_file_location(module_name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ASSEMBLER = load_script("assemble-gpu0046-native-proof.py", "gpu0046_assembler_contract_test")
BUNDLE = load_script("create-gpu0046-proof-bundle.py", "gpu0046_bundle_contract_test")


class GPU0046LifecycleContractTests(unittest.TestCase):
    def _proof(self, package: Path) -> dict[str, Any]:
        frame_arrival = {
            "published_frame_count": 5,
            "sequence_start": 10,
            "sequence_end": 15,
            "sequence_delta": 5,
            "sequence_gap_count": 0,
            "interval_sample_count": 4,
            "first_arrival_uptime": 10.0,
            "last_arrival_uptime": 20.0,
        }
        return {
            "schema": BUNDLE.LIFECYCLE_SCHEMA,
            "status": "passed",
            "stage": "complete",
            "package_path": str(package),
            "claims": {claim: True for claim in BUNDLE.g42.LIFECYCLE_CLAIMS},
            "root": {"is_root": True, "adb_uid": 0},
            "session": {
                "epoch": "epoch",
                "surface_service_name": "service",
                "surface_server_pid": 101,
                "process_id": 101,
            },
            "boot": {"boot_id": "boot"},
            "instance_id": "instance",
            "configuration": {"graphics": "host", "display_width": 160, "display_height": 90},
            "display": {
                "transport": "iosurface",
                "uses_iosurface": True,
                "width": 160,
                "height": 90,
                "frame_sequence": 15,
                "fps": 60,
                "last_frame_arrival_uptime": 20.0,
            },
            "graphics_declaration": {
                "backend": "angle-metal",
                "environment": {"ANGLE_DEFAULT_PLATFORM": "metal", "ANDROID_EGL_ON_EGL": "1"},
            },
            "renderer_proof": {
                "hardware_evidence": True,
                "angle_evidence": True,
                "metal_evidence": True,
                "software_markers": [],
            },
            "duration_requested_seconds": 900,
            "elapsed_seconds": 900,
            "workload": {
                "requested_duration_seconds": 900,
                "duration_seconds": 900,
                "transport": "native DisplayBridge IOSurface",
                "online_games": False,
                "contexts": [{"name": "home"}, {"name": "settings"}],
                "frame_arrival": frame_arrival,
                "pixel_probe": {"sample_count": 5, "nonzero_sample_count": 5},
            },
            "progress": {
                "elapsed_seconds": 900,
                "requested_duration_seconds": 900,
                "online_games": False,
                "frame_arrival": frame_arrival,
            },
            "cleanup": {
                "runtime_stopped": True,
                "runtime_reset": True,
                "runtime_removed": True,
                "runtime_log_preserved": True,
                "runtime_exit_status": 0,
                "netsim_cleanup": {
                    "observed": True,
                    "process_gone": True,
                    "ini_removed": True,
                    "forced": False,
                    "ini_path": "/tmp/netsim.ini",
                },
            },
            "diagnostics_after_stop": {"new_engine_reports": [], "new_runtime_artifacts": []},
        }

    def _fixture(self) -> tuple[tempfile.TemporaryDirectory[str], Path, Path]:
        temp = tempfile.TemporaryDirectory(prefix="gpu0046-lifecycle-")
        root = Path(temp.name)
        package = root / "candidate.meomeosystem"
        (package / "provenance/host").mkdir(parents=True)
        (package / "emulator/lib64").mkdir(parents=True)
        (package / "system.json").write_text("{}\n", encoding="utf-8")
        (package / "provenance/host/managed-host-provenance.json").write_text("{}\n", encoding="utf-8")
        (package / "emulator/lib64/libgfxstream_backend.dylib").write_bytes(b"backend")
        proof_path = root / "lifecycle.json"
        return temp, package, proof_path

    def test_gpu0046_lifecycle_rechecks_900_second_native_workload(self) -> None:
        temp, package, proof_path = self._fixture()
        try:
            proof = self._proof(package)
            proof_path.write_text(json.dumps(proof), encoding="utf-8")
            expected = BUNDLE.g42.package_key_hashes(package, "candidate package")
            BUNDLE.validate_gpu0046_lifecycle(proof_path, package, expected, "lifecycle")
        finally:
            temp.cleanup()

    def test_gpu0046_lifecycle_rejects_shallow_or_software_claims(self) -> None:
        temp, package, proof_path = self._fixture()
        try:
            expected = BUNDLE.g42.package_key_hashes(package, "candidate package")
            for mutation, expected_fragment in (
                (lambda value: value.__setitem__("duration_requested_seconds", 899), "900 seconds"),
                (lambda value: value["workload"].__setitem__("contexts", [{"name": "home"}]), "Home and Settings"),
                (lambda value: value["renderer_proof"].__setitem__("software_markers", ["swiftshader"]), "software renderer"),
                (lambda value: value["workload"]["frame_arrival"].__setitem__("sequence_delta", 4), "frame progress"),
            ):
                proof = copy.deepcopy(self._proof(package))
                mutation(proof)
                proof_path.write_text(json.dumps(proof), encoding="utf-8")
                with self.assertRaises(BUNDLE.g42.BundleError) as error:
                    BUNDLE.validate_gpu0046_lifecycle(proof_path, package, expected, "lifecycle")
                self.assertIn(expected_fragment, str(error.exception))
        finally:
            temp.cleanup()


class GPU0046TransportContractTests(unittest.TestCase):
    def identity(self) -> dict[str, Any]:
        return {
            "run_id": "display-run",
            "engine_pid": 101,
            "engine_pidversion": 202,
            "player_pid": 303,
            "player_pidversion": 404,
            "session_epoch": "epoch-a",
            "boot_id": "boot-a",
            "surface_service_name": "service-a",
            "identity_fence_verified": True,
            "same_engine_process": True,
            "same_player_process": True,
        }

    def transport(self) -> dict[str, Any]:
        return {
            "schema": ASSEMBLER.TRANSPORT_EVIDENCE_SCHEMA,
            "manifest_sha256": "a" * 64,
            "scope": ASSEMBLER.g42.TRANSPORT_SCOPE,
            "global_fence_counters": {
                "status": "unavailable",
                "scope": ASSEMBLER.g42.TRANSPORT_SCOPE,
                "reason": "  native-v3 observer exposes no process-global fence counters  \n",
            },
            "cpu_pixel_bytes_copied": 0,
            "staging_bytes": 0,
            "surface_frames": 19,
            "acknowledgement_failures": 0,
        }

    def native(self, transport: dict[str, Any]) -> dict[str, Any]:
        return {
            "iosurface": {
                "transport": "iosurface",
                "native": True,
                **{
                    key: value
                    for key, value in transport.items()
                    if key
                    in {
                        "global_fence_counters",
                        "fence_failures",
                        "fence_timeouts",
                        "unsignaled_slot_recycles",
                        "cpu_pixel_bytes_copied",
                        "staging_bytes",
                        "surface_frames",
                        "acknowledgement_failures",
                    }
                },
                "lease_lifecycle": {
                    "status": "passed",
                    "full_lease_gate_passed": True,
                },
            }
        }

    def write_transport(self, root: Path, value: dict[str, Any]) -> Path:
        path = root / "transport.json"
        path.write_text(json.dumps(value), encoding="utf-8")
        return path

    def validate_assembler(self, path: Path) -> dict[str, Any]:
        return ASSEMBLER.validate_gpu0046_transport(
            path,
            path.parent,
            {"cpuPixelBytesCopied": 0, "stagingBytes": 0},
            {"frames": 19, "acknowledgementFailures": 0},
            "first",
            "a" * 64,
        )[0]

    def test_explicit_unavailable_global_fence_counters_are_preserved(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gpu0046-contract-") as directory:
            root = Path(directory)
            transport = self.transport()
            values = self.validate_assembler(self.write_transport(root, transport))
            self.assertEqual(values["global_fence_counters"], transport["global_fence_counters"])
            BUNDLE.validate_transport_values(self.native(transport), "display proof.gpu0046_native")

    def test_transport_values_bind_actual_host_metrics_for_both_runs(self) -> None:
        transport = self.transport()
        metal = {
            "schema": 1,
            "actualUploadMode": "iosurface",
            "cpuPixelBytesCopied": 0,
            "stagingBytes": 0,
        }
        surface = {
            "schema": 2,
            "frames": 19,
            "acknowledgementFailures": 0,
        }
        for label in ("first", "second"):
            BUNDLE.validate_transport_host_metrics(transport, metal, surface, label)

        mismatched_surface = dict(surface)
        mismatched_surface["frames"] = 20
        with self.assertRaises(BUNDLE.g42.BundleError):
            BUNDLE.validate_transport_host_metrics(
                transport,
                metal,
                mismatched_surface,
                "second",
            )

    def test_display_restart_requires_distinct_boot_ids_and_matching_second_id(self) -> None:
        first = self.identity()
        second = dict(self.identity())
        second.update(
            {
                "session_epoch": "epoch-b",
                "boot_id": "boot-b",
                "engine_pid": 505,
                "engine_pidversion": 606,
                "player_pid": 707,
                "player_pidversion": 808,
            }
        )
        restart = {
            "restart_verified": True,
            "attempted": True,
            "clean_stop": True,
            "second_boot_fence_verified": True,
            "second_iosurface_frame_progressed": True,
            "session_epochs_distinct": True,
            "first_exit_status": 0,
            "second_exit_status": 0,
            "second_boot_id": "boot-b",
        }
        BUNDLE.validate_display_restart(first, second, restart, "display restart")

        same_boot = dict(second)
        same_boot["boot_id"] = first["boot_id"]
        with self.assertRaises(BUNDLE.g42.BundleError):
            BUNDLE.validate_display_restart(first, same_boot, restart, "display restart")

        wrong_restart = dict(restart)
        wrong_restart["second_boot_id"] = "boot-other"
        with self.assertRaises(BUNDLE.g42.BundleError):
            BUNDLE.validate_display_restart(first, second, wrong_restart, "display restart")

    def test_nested_identity_observation_is_bound_to_gpu0046_run(self) -> None:
        identity = self.identity()
        evidence = {
            "schema": ASSEMBLER.IDENTITY_EVIDENCE_SCHEMA,
            "identity": {
                "schema": ASSEMBLER.DISPLAY_IDENTITY_SCHEMA,
                **identity,
            },
        }
        ASSEMBLER.validate_identity_evidence(evidence, identity, "first")
        evidence["identity"]["run_id"] = "other-display-run"
        with self.assertRaises(ASSEMBLER.g42.ProofError):
            ASSEMBLER.validate_identity_evidence(evidence, identity, "first")

    def test_all_identity_fence_flags_must_be_observed_true(self) -> None:
        for key in (
            "identity_fence_verified",
            "same_engine_process",
            "same_player_process",
        ):
            identity = self.identity()
            evidence = {
                "schema": ASSEMBLER.IDENTITY_EVIDENCE_SCHEMA,
                "identity": {
                    "schema": ASSEMBLER.DISPLAY_IDENTITY_SCHEMA,
                    **identity,
                },
            }
            identity[key] = False
            evidence["identity"][key] = False
            with self.assertRaises(ASSEMBLER.g42.ProofError):
                ASSEMBLER.validate_identity_evidence(evidence, identity, "first")

    def test_observed_direct_zero_fence_counters_remain_supported(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gpu0046-contract-") as directory:
            root = Path(directory)
            transport = self.transport()
            transport.pop("global_fence_counters")
            transport.update(
                {
                    "fence_failures": 0,
                    "fence_timeouts": 0,
                    "unsignaled_slot_recycles": 0,
                }
            )
            values = self.validate_assembler(self.write_transport(root, transport))
            self.assertEqual(values["fence_failures"], 0)
            self.assertEqual(values["fence_timeouts"], 0)
            self.assertEqual(values["unsignaled_slot_recycles"], 0)
            BUNDLE.validate_transport_values(self.native(transport), "display proof.gpu0046_native")

    def test_per_run_zero_fence_fields_are_rejected_as_unobserved(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gpu0046-contract-") as directory:
            root = Path(directory)
            transport = self.transport()
            transport["fence_failures"] = 0
            with self.assertRaises(ASSEMBLER.g42.ProofError):
                self.validate_assembler(self.write_transport(root, transport))
            native = self.native(transport)
            native["iosurface"]["fence_failures"] = 0
            with self.assertRaises(BUNDLE.g42.BundleError):
                BUNDLE.validate_transport_values(native, "display proof.gpu0046_native")

    def test_unavailable_global_counter_scope_is_bound(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gpu0046-contract-") as directory:
            root = Path(directory)
            transport = self.transport()
            transport["global_fence_counters"]["scope"] = "invented-scope"
            with self.assertRaises(ASSEMBLER.g42.ProofError):
                self.validate_assembler(self.write_transport(root, transport))
            with self.assertRaises(BUNDLE.g42.BundleError):
                BUNDLE.validate_transport_values(self.native(transport), "display proof.gpu0046_native")


if __name__ == "__main__":
    unittest.main()
