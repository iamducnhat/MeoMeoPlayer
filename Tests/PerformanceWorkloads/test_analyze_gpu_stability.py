#!/usr/bin/env python3
"""Offline tests for the guest/host GPU stability analyzer."""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "analyze-gpu-stability.py"
SPEC = importlib.util.spec_from_file_location("gpu_stability_analysis", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


EPOCH = "epoch-test"
BOOT = "boot-test"
BASE = dt.datetime(2026, 1, 1, tzinfo=dt.timezone.utc)


def utc(value: dt.datetime) -> str:
    return value.isoformat(timespec="milliseconds").replace("+00:00", "Z")


def run_record(
    repeat: int,
    start: dt.datetime,
    *,
    duration_seconds: float = 2.0,
    warmup_seconds: float = 1.0,
    gl_error_count: int = 0,
    renderer: str | None = None,
    complete: bool = True,
) -> dict[str, object]:
    finish = start + dt.timedelta(seconds=10.0)
    measured_end = int((warmup_seconds + duration_seconds) * 1_000_000_000)
    result_status = "complete" if complete else "running"
    result: dict[str, object] = {
        "status": result_status,
        "finish_each_frame": False,
        "gl_error_count": gl_error_count,
        "gl_error_details": [] if gl_error_count == 0 else ["GL_INVALID_OPERATION"],
        "gl": {
            "renderer": renderer or "Android Emulator OpenGL ES Translator (ANGLE (Apple, ANGLE Metal Renderer: Apple M3 Pro, Version 27.0))",
        },
        "counts": {
            "draw_completion_measured": 0,
            "draw_submission_measured": 10,
            "draw_entry_measured": 10,
        },
        "scope": {"warmup_arrays_separate": True},
        "timing": {
            "start_system_nano": 0,
            "warmup_end_system_nano": int(warmup_seconds * 1_000_000_000),
            "measured_end_system_nano": measured_end,
            "finish_system_nano": measured_end + 1_000_000,
        },
    }
    return {
        "repeat": repeat,
        "run_id": f"run-{repeat}",
        "mode": "gpu-async",
        "status": "complete" if complete else "running",
        "started_at_utc": utc(start),
        "finished_at_utc": utc(finish),
        "requested_duration_ms": int(duration_seconds * 1000),
        "requested_warmup_ms": int(warmup_seconds * 1000),
        "session_epoch": EPOCH,
        "session_boot_id": BOOT,
        "finish_each_frame": False,
        "result": result,
    }


def workload(
    runs: list[dict[str, object]],
    *,
    status: str = "complete",
    outcome: dict[str, object] | None = None,
    duration_seconds: float = 2.0,
    warmup_seconds: float = 1.0,
) -> dict[str, object]:
    return {
        "status": status,
        "outcome": outcome or {"measurements_completed": True, "session_constant": True},
        "requested": {
            "async_only": True,
            "duration_seconds": duration_seconds,
            "repeats": len(runs),
            "warmup_seconds": warmup_seconds,
        },
        "session": {"epoch": EPOCH, "boot_id": BOOT},
        "runs": runs,
    }


def host_row(timestamp: dt.datetime, counter: int, *, visible: bool = True) -> dict[str, object]:
    metal: dict[str, object] = {
        "presentationVisibility": "visible" if visible else "occluded",
        "applicationVisible": True,
        "windowVisible": True,
        "windowOcclusionVisible": visible,
        "windowMiniaturized": False,
        "windowInLiveResize": False,
        "viewHidden": False,
        "visibleRectEmpty": False,
        "cpuPixelBytesCopied": 0,
        "errors": 0,
        "drawableUnavailable": 0,
        "renderPassDescriptorUnavailable": 0,
        "drawRetryExhausted": 0,
        "generatedAt": float(1000 + counter),
        "generation": 0,
        "recentPresentedTimes": [float(counter)],
        "recentUniqueContentPresentedTimes": [],
        "presented": counter,
        "uniqueContentPresented": counter,
    }
    return {
        "utc": utc(timestamp),
        "session_constant": True,
        "metal": metal,
        "surface": {
            "generatedAt": float(2000 + counter),
            "errors": 0,
            "acknowledgementFailures": 0,
        },
    }


def write_fixture(
    temporary: Path,
    report: dict[str, object],
    rows: list[dict[str, object]],
) -> tuple[Path, Path]:
    workloads_path = temporary / "workloads.json"
    host_path = temporary / "host-observations.jsonl"
    workloads_path.write_text(json.dumps(report), encoding="utf-8")
    host_path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
    return workloads_path, host_path


class GPUStabilityAnalysisTests(unittest.TestCase):
    def base_fixture(self) -> tuple[dict[str, object], list[dict[str, object]]]:
        runs = [
            run_record(1, BASE),
            run_record(2, BASE + dt.timedelta(seconds=10.5)),
        ]
        rows: list[dict[str, object]] = []
        counter = 1
        for offset in range(1, 10):
            rows.append(host_row(BASE + dt.timedelta(seconds=offset), counter))
            counter += 1
        for offset in range(11, 20):
            rows.append(host_row(BASE + dt.timedelta(seconds=offset), counter))
            counter += 1
        return workload(runs), rows

    def analyze_fixture(
        self,
        report: dict[str, object],
        rows: list[dict[str, object]],
        *,
        visible_seconds: float = 15.0,
    ) -> dict[str, object]:
        with tempfile.TemporaryDirectory() as temporary_name:
            workloads_path, host_path = write_fixture(Path(temporary_name), report, rows)
            # Keep the result alive while it is being read; the analyzer is
            # pure and does not retain paths after returning.
            return MODULE.analyze(workloads_path, host_path, visible_seconds=visible_seconds)

    def test_guest_measured_duration_excludes_warmup(self) -> None:
        report, rows = self.base_fixture()
        result = self.analyze_fixture(report, rows)
        self.assertEqual(result["guest_gate"]["status"], "pass")
        self.assertAlmostEqual(result["guest_gate"]["measured_duration_seconds"], 4.0)
        self.assertTrue(result["guest_gate"]["warmup_excluded_from_measured_duration"])

    def test_visible_gate_accepts_positive_timestamp_progress_across_short_run_gap(self) -> None:
        report, rows = self.base_fixture()
        result = self.analyze_fixture(report, rows)
        self.assertEqual(result["visible_gate"]["status"], "pass")
        self.assertGreaterEqual(result["visible_gate"]["longest_visible_active_sequence_seconds"], 15.0)
        self.assertEqual(result["status"], "pass")

    def test_occluded_rows_do_not_count_even_when_timestamps_advance(self) -> None:
        report, rows = self.base_fixture()
        rows[4] = host_row(BASE + dt.timedelta(seconds=5), 5, visible=False)
        result = self.analyze_fixture(report, rows)
        self.assertNotEqual(result["visible_gate"]["status"], "pass")
        self.assertTrue(any("presentation visibility" in reason for reason in result["visible_gate"]["failure_reasons"]))

    def test_stall_without_positive_presentation_progress_breaks_continuity(self) -> None:
        report, rows = self.base_fixture()
        for index in range(1, 8):
            row = rows[index]
            row["metal"]["recentPresentedTimes"] = [1.0]
            row["metal"]["presented"] = 1
            row["metal"]["uniqueContentPresented"] = 1
        result = self.analyze_fixture(report, rows)
        self.assertNotEqual(result["visible_gate"]["status"], "pass")
        self.assertTrue(any("visible active sequence" in reason for reason in result["visible_gate"]["failure_reasons"]))

    def test_gap_longer_than_transition_allowance_resets_coverage(self) -> None:
        report, rows = self.base_fixture()
        # The host samples jump over a six-second hole inside the first run;
        # a short run-to-run transition is the only gap the gate allows.
        rows = [row for index, row in enumerate(rows) if index not in {5, 6, 7, 8, 9, 10}]
        result = self.analyze_fixture(report, rows)
        self.assertNotEqual(result["visible_gate"]["status"], "pass")
        self.assertGreaterEqual(result["visible_gate"]["max_allowed_observation_or_stall_gap_seconds"], 5.0)

    def test_unchanged_generated_at_after_long_gap_is_stale(self) -> None:
        report, rows = self.base_fixture()
        for index in range(5, 10):
            rows[index]["metal"]["generatedAt"] = rows[4]["metal"]["generatedAt"]
            rows[index]["surface"]["generatedAt"] = rows[4]["surface"]["generatedAt"]
        # Samples continue at the normal cadence, but a producer timestamp
        # frozen across more than five seconds is stale evidence.
        result = self.analyze_fixture(report, rows)
        self.assertNotEqual(result["visible_gate"]["status"], "pass")
        self.assertTrue(any("stale metrics" in reason for reason in result["visible_gate"]["failure_reasons"]))

    def test_counter_reset_is_diagnostic_failure_and_never_progress_evidence(self) -> None:
        report, rows = self.base_fixture()
        rows[5]["metal"]["presented"] = 1
        result = self.analyze_fixture(report, rows)
        self.assertNotEqual(result["visible_gate"]["status"], "pass")
        self.assertTrue(any("counter reset" in reason for reason in result["visible_gate"]["failure_reasons"]))

    def test_missing_metrics_are_incomplete(self) -> None:
        report, rows = self.base_fixture()
        del rows[3]["metal"]["cpuPixelBytesCopied"]
        result = self.analyze_fixture(report, rows)
        self.assertNotEqual(result["visible_gate"]["status"], "pass")
        self.assertTrue(any("cpuPixelBytesCopied" in reason for reason in result["visible_gate"]["failure_reasons"]))

    def test_partial_workload_is_incomplete_and_cannot_pass_visible_gate(self) -> None:
        report, rows = self.base_fixture()
        report["status"] = "running"
        report["outcome"] = {"measurements_completed": False, "session_constant": False}
        report["runs"] = report["runs"][:1]
        report["requested"]["repeats"] = 2
        result = self.analyze_fixture(report, rows)
        self.assertEqual(result["guest_gate"]["status"], "incomplete")
        self.assertEqual(result["visible_gate"]["status"], "incomplete")
        self.assertEqual(result["status"], "incomplete")

    def test_gl_error_and_software_renderer_are_rejected(self) -> None:
        report, rows = self.base_fixture()
        report["runs"][0] = run_record(1, BASE, gl_error_count=1, renderer="ANGLE (SwiftShader software renderer)")
        result = self.analyze_fixture(report, rows)
        self.assertEqual(result["guest_gate"]["status"], "fail")
        self.assertNotEqual(result["visible_gate"]["status"], "pass")

    def test_optional_engine_identity_mismatch_is_rejected(self) -> None:
        report, rows = self.base_fixture()
        report["session"]["session_id"] = "engine-session-a"
        report["session"]["process_id"] = 42
        report["runs"][1]["session_id"] = "engine-session-b"
        report["runs"][1]["engine_pid"] = 43
        result = self.analyze_fixture(report, rows)
        self.assertEqual(result["guest_gate"]["status"], "fail")
        self.assertTrue(any("engine session id" in reason for reason in result["guest_gate"]["failure_reasons"]))

    def test_non_monotonic_host_timestamps_are_rejected(self) -> None:
        report, rows = self.base_fixture()
        rows[5]["utc"] = rows[4]["utc"]
        result = self.analyze_fixture(report, rows)
        self.assertEqual(result["visible_gate"]["status"], "fail")


if __name__ == "__main__":
    unittest.main()
