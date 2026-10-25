#!/usr/bin/env python3
"""Focused offline contract tests for the GPU0043 proof producers."""

from __future__ import annotations

import importlib.util
import json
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


ASSEMBLER = load_script("assemble-gpu0043-native-proof.py", "gpu0043_assembler_contract_test")
BUNDLE = load_script("create-gpu0043-proof-bundle.py", "gpu0043_bundle_contract_test")


class GPU0043TransportContractTests(unittest.TestCase):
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
        return ASSEMBLER.validate_gpu0043_transport(
            path,
            path.parent,
            {"cpuPixelBytesCopied": 0, "stagingBytes": 0},
            {"frames": 19, "acknowledgementFailures": 0},
            "first",
            "a" * 64,
        )[0]

    def test_explicit_unavailable_global_fence_counters_are_preserved(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gpu0043-contract-") as directory:
            root = Path(directory)
            transport = self.transport()
            values = self.validate_assembler(self.write_transport(root, transport))
            self.assertEqual(values["global_fence_counters"], transport["global_fence_counters"])
            BUNDLE.validate_transport_values(self.native(transport), "display proof.gpu0043_native")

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

    def test_nested_identity_observation_is_bound_to_gpu0043_run(self) -> None:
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
        with tempfile.TemporaryDirectory(prefix="gpu0043-contract-") as directory:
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
            BUNDLE.validate_transport_values(self.native(transport), "display proof.gpu0043_native")

    def test_per_run_zero_fence_fields_are_rejected_as_unobserved(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gpu0043-contract-") as directory:
            root = Path(directory)
            transport = self.transport()
            transport["fence_failures"] = 0
            with self.assertRaises(ASSEMBLER.g42.ProofError):
                self.validate_assembler(self.write_transport(root, transport))
            native = self.native(transport)
            native["iosurface"]["fence_failures"] = 0
            with self.assertRaises(BUNDLE.g42.BundleError):
                BUNDLE.validate_transport_values(native, "display proof.gpu0043_native")

    def test_unavailable_global_counter_scope_is_bound(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gpu0043-contract-") as directory:
            root = Path(directory)
            transport = self.transport()
            transport["global_fence_counters"]["scope"] = "invented-scope"
            with self.assertRaises(ASSEMBLER.g42.ProofError):
                self.validate_assembler(self.write_transport(root, transport))
            with self.assertRaises(BUNDLE.g42.BundleError):
                BUNDLE.validate_transport_values(self.native(transport), "display proof.gpu0043_native")


if __name__ == "__main__":
    unittest.main()
