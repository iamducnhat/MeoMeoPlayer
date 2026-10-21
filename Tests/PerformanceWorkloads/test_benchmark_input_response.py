#!/usr/bin/env python3
"""Offline contract tests for the software input/capture benchmark."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "benchmark-input-response.py"
SPEC = importlib.util.spec_from_file_location("benchmark_input_response", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class BenchmarkInputResponseTests(unittest.TestCase):
    def test_dumpsys_run_id_is_unavailable_without_false_verification(self) -> None:
        result = MODULE.run_id_observation(
            "ResumedActivity: dev.meomeoplayer.performanceprobe/.MainActivity",
            "gpu-20261019-01",
        )
        self.assertEqual(result["state"], "unavailable")
        self.assertEqual(result["expected"], "gpu-20261019-01")

    def test_dumpsys_run_id_mismatch_is_detected_when_exposed(self) -> None:
        result = MODULE.run_id_observation(
            "ResumedActivity: dev.meomeoplayer.performanceprobe/.MainActivity run_id=scroll-01",
            "gpu-01",
        )
        self.assertEqual(result["state"], "mismatch")

    def test_release_command_is_a_separate_python_child(self) -> None:
        command = MODULE.release_command(
            session_path=Path("/tmp/session.json"), process_id=123,
            epoch="epoch", grpc_port=8554, adb_server_port=5041,
            serial="emulator-5556", boot_id="boot",
        )
        self.assertEqual(command[1], "-c")
        self.assertIn("_load_grpc_modules", command[2])
        self.assertIn("_load_metadata_with_retry", command[2])
        self.assertEqual(command[-1], MODULE.PACKAGE)

    def test_marker_decoding_requires_magentaframe_and_returns_feedback(self) -> None:
        width, height = 1600, 900
        raw = bytearray(width * height * 4)

        def put(x: int, y: int, rgb: tuple[int, int, int]) -> None:
            index = (y * width + x) * 4
            raw[index:index + 4] = bytes((*rgb, 255))

        put(8, 40, (255, 0, 255))
        for bit in range(24):
            put(bit * 16 + 8, 8, (255, 255, 255) if (bit & 1) else (0, 0, 0))
        put(width - 32, 32, (255, 255, 255))
        self.assertEqual(MODULE.decode_marker(bytes(raw), width, height), (0x555555, True))
        put(8, 40, (0, 0, 0))
        self.assertIsNone(MODULE.decode_marker(bytes(raw), width, height))

    def test_capture_rates_use_first_last_elapsed_and_unique_minus_one(self) -> None:
        rates = MODULE.throughput_rates(
            [0, 500_000_000, 1_000_000_000],
            [0, 500_000_000, 1_000_000_000],
            unique_marker_count=3,
        )
        self.assertEqual(rates["raw_capture_frame_count"], 3)
        self.assertEqual(rates["raw_capture_fps"], 2.0)
        self.assertEqual(rates["unique_marker_observation_fps"], 2.0)


if __name__ == "__main__":
    unittest.main()
