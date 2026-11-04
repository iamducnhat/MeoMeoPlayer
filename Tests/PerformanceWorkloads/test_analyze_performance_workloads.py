#!/usr/bin/env python3
"""Focused offline tests for the performance evidence analyzer."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "analyze-performance-workloads.py"
SPEC = importlib.util.spec_from_file_location("performance_analysis", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class PerformanceAnalysisTests(unittest.TestCase):
    def test_percentiles_are_recomputed_from_combined_samples(self) -> None:
        self.assertAlmostEqual(MODULE.stats([1, 2, 3, 4], "ms")["p95"], 3.85)
        combined = MODULE.aggregate_stat_vectors([[1, 2], [100, 101]])
        self.assertEqual(combined["count"], 4)
        self.assertAlmostEqual(combined["p50"], 51.0)
        self.assertEqual(combined["max"], 101.0)

    def test_android_deadline_uses_raw_total_minus_deadline(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            raw_path = root / "samples-scroll-test.json"
            raw_path.write_text(json.dumps({
                "schema_version": 1,
                "run_id": "scroll-test",
                "mode": "scroll",
                "frame_metrics": {
                    "measured": [{
                        "total_duration_ns": 40_000_000,
                        "draw_duration_ns": 1_000_000,
                        "swap_buffers_duration_ns": 2_000_000,
                        "gpu_duration_ns": 3_000_000,
                        "deadline_ns": 16_666_666,
                    }],
                    "scope": "Window FrameMetrics callback metrics",
                },
                "frame_intervals": {"measured": [], "scope": "callback cadence only"},
            }), encoding="utf-8")
            run = MODULE.android_run(raw_path, {
                "run_id": "scroll-test",
                "mode": "scroll",
                "iterations": 0,
                "finish_each_frame": True,
                "result": {"status": "complete", "surface": {"width": 1600, "height": 900}},
            }, root)
            self.assertEqual(run["validation"]["deadline_miss_count"], 1)
            self.assertAlmostEqual(run["telemetry"]["frame_metrics_deadline_overrun_ms"]["p50"], 23.333334)

    def test_native_visible_recomputes_unique_presented_times(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / "visible-r1.json"
            payload = {
                "status": "completed",
                "configuration": {"iterations": 32, "measuredFrameCount": 4},
                "timing": {"cpuWallMilliseconds": [1.0], "gpuCommandBufferMilliseconds": [0.5]},
                "presentation": {
                    "presentationSupport": "supported",
                    "presentedDrawableEvents": [
                        {"presentedTimeSeconds": 0},
                        {"presentedTimeSeconds": 10.0},
                        {"presentedTimeSeconds": 10.0},
                        {"presentedTimeSeconds": 10.0166666667},
                    ],
                },
            }
            path.write_text(json.dumps(payload), encoding="utf-8")
            result = MODULE.native_visible_run(path, payload, root)
            self.assertEqual(result["presentation"]["raw_positive_unique_presented_time_count"], 2)
            self.assertAlmostEqual(result["presentation"]["recomputed_actual_presented_fps"], 60.0, places=4)

    def test_input_response_accepts_renamed_measurement_fields(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "input-response.json").write_text(json.dumps({
                "schema": "meomeoplayer.software-input-capture-response.v1",
                "status": "completed",
                "samples": [{"command_to_captured_feedback_ms": 12.5}],
                "marker_observations": [{"marker_observed_ns": 1_000_000_000, "copy_ms": 1.0, "header_to_ack_ms": 0.5},
                                         {"marker_observed_ns": 1_016_666_666, "copy_ms": 1.2, "header_to_ack_ms": 0.6}],
            }), encoding="utf-8")
            result = MODULE.load_input_response(root)
            assert result is not None
            self.assertEqual(result["received_samples"], 1)
            self.assertAlmostEqual(result["software_input_to_capture_ms"]["p50"], 12.5)
            self.assertEqual(result["unique_workload_frames"], 0)

    def test_execution_context_manifest_keeps_guest_only_out_of_onscreen_group(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "benchmark-validity-before-metal.json").write_text(json.dumps({
                "schema": "meomeoplayer.baseline-execution-context.v1",
                "player_pid": 123,
                "player_first_sample": "2026-01-01T00:00:00Z",
                "player_last_sample": "2026-01-01T00:01:00Z",
                "player_termination_observed_at_utc": "2026-01-01T00:01:01Z",
                "termination_reason": "OS_REASON_JETSAM (scoped diagnosis)",
                "runtime_pid": 456,
                "runtime_last_sample": "2026-01-01T00:02:00Z",
                "runs": [
                    {"run_id": "observed", "mode": "gpu", "iterations": 32, "repeat": 1,
                     "execution_context": "player_process_observed_across_interval"},
                    {"run_id": "headless", "mode": "gpu", "iterations": 32, "repeat": 2,
                     "execution_context": "headless_after_player_termination"},
                    {"run_id": "straddled", "mode": "gpu", "iterations": 32, "repeat": 3,
                     "execution_context": "player_terminated_during_run"},
                ],
                "limits": ["host sampling is not presentation proof"],
            }), encoding="utf-8")
            (root / "host-resources.json").write_text(json.dumps({
                "schema": "meomeoplayer.process-resource-observations.v1",
                "status": "failed", "failure": "the recorded emulator process is not alive",
                "duration_seconds": 12.5, "process_id": 456, "observations": [
                    {"role": "player", "pid": 123, "utc": "2026-01-01T00:00:00Z"},
                    {"role": "qemu", "pid": 456, "utc": "2026-01-01T00:00:00Z"},
                    {"role": "qemu", "pid": 456, "utc": "2026-01-01T00:02:00Z"},
                ],
            }), encoding="utf-8")
            jetsam_lines = ["noise"] * 155
            jetsam_lines.append("launchd application [123] exited with exit reason (namespace: 1 code: 0xd) - OS_REASON_JETSAM")
            (root / "player-jetsam-evidence.log").write_text("\n".join(jetsam_lines) + "\n", encoding="utf-8")
            validity = MODULE.load_execution_validity(root)
            assert validity is not None
            self.assertEqual(validity["context_counts"]["player_process_observed_across_interval"], 1)
            self.assertEqual(validity["context_counts"]["headless_after_player_termination"], 1)
            self.assertEqual(validity["context_counts"]["player_terminated_during_run"], 1)
            self.assertEqual(validity["host_resources"]["status"], "failed")
            self.assertEqual(validity["host_resources"]["roles"][1]["role"], "qemu")
            self.assertTrue(validity["player"]["termination_evidence"]["matched"])
            self.assertEqual(validity["player"]["termination_evidence"]["line_number"], 156)

            def run(run_id: str) -> dict[str, object]:
                return {
                    "run_id": run_id, "mode": "gpu", "iterations": 32,
                    "finish_each_frame": True,
                    "validation": {"deadline_miss_count": 0},
                    "_vectors": {
                        "draw_interval_ms": [1.0, 2.0],
                        "frame_metrics_total_duration_ms": [],
                        "frame_metrics_draw_duration_ms": [],
                        "frame_metrics_swap_buffers_duration_ms": [],
                        "frame_metrics_gpu_duration_ms": [],
                        "frame_metrics_deadline_overrun_ms": [],
                        "frame_metrics_positive_deadline_overrun_ms": [],
                        "choreographer_callback_interval_ms": [],
                    },
                }
            runs = [run("observed"), run("headless"), run("straddled")]
            MODULE.annotate_android_execution_context(runs, validity)
            groups = MODULE.aggregate_android(runs)
            self.assertEqual(len(groups), 3)
            observed = [g for g in groups if g["execution_context"] == "player_process_observed_across_interval"]
            headless = [g for g in groups if g["execution_context"] == "headless_after_player_termination"]
            self.assertEqual(len(observed), 1)
            self.assertEqual(len(headless), 1)
            self.assertTrue(observed[0]["run_ids"] == ["observed"])
            self.assertEqual(headless[0]["run_ids"], ["headless"])
            report = MODULE.report_markdown({
                "generated_at_utc": "now", "evidence_root": str(root),
                "native": {"offscreen_runs": [], "offscreen_aggregates": [], "visible_runs": []},
                "android": {
                    "runs": runs, "aggregates": groups,
                    "onscreen_baseline_aggregates": observed,
                    "guest_only_aggregates": headless,
                    "pre_observer_aggregates": [], "straddled_aggregates": [],
                    "execution_validity": validity,
                },
                "comparisons": [], "comparison_contract": {}, "host_context": None,
            })
            self.assertIn("NOT a whole onscreen Android batch", report)
            self.assertIn("Guest-only and otherwise non-onscreen groups", report)
            self.assertIn("host-resources.json", report)
            self.assertIn("line 156", report)
            self.assertNotIn("raw unified-log reason vẫn là giới hạn bằng chứng", report)
            self.assertNotIn("pending", report)

    def test_comparison_uses_pooled_native_raw_stats_and_keeps_run_range(self) -> None:
        native_runs = [{
            "kind": "offscreen", "iterations": 32,
            "timing": {
                "cpu_draw_to_completion_wall_ms": {"p50": 1.0, "p95": 2.0, "p99": 3.0},
                "metal_gpu_timer_ms": {"p50": 0.5, "p95": 0.8, "p99": 0.9},
            },
        }, {
            "kind": "offscreen", "iterations": 32,
            "timing": {
                "cpu_draw_to_completion_wall_ms": {"p50": 100.0, "p95": 200.0, "p99": 300.0},
                "metal_gpu_timer_ms": {"p50": 50.0, "p95": 80.0, "p99": 90.0},
            },
        }]
        android_aggregate = [{
            "mode": "gpu", "iterations": 32, "finish_each_frame": True,
            "combined": {"draw_interval_ms": {"p50": 20.0, "p95": 40.0, "p99": 60.0}},
        }]
        native_aggregate = [{
            "iterations": 32, "combined": {
                "cpu_wall_ms": {"p50": 10.0, "p95": 30.0, "p99": 50.0},
            },
        }]
        comparisons = MODULE.build_comparisons(native_runs, [], android_aggregate, native_aggregate)
        self.assertEqual(len(comparisons), 1)
        comparison = comparisons[0]
        self.assertEqual(comparison["native_pooled_cpu_wall_ms"]["p50"], 10.0)
        self.assertEqual(comparison["native_pooled_cpu_wall_ms"]["p95"], 30.0)
        self.assertAlmostEqual(comparison["ratio_android_p50_to_native_p50"], 2.0)
        self.assertEqual(comparison["native_per_run_p95_range_ms"], {"min": 2.0, "max": 200.0})

    def test_native_visible_selfcheck_is_separate_from_formal_runs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            payload = {
                "status": "completed",
                "configuration": {"iterations": 32, "measuredFrameCount": 2},
                "timing": {"cpuWallMilliseconds": [1.0], "gpuCommandBufferMilliseconds": [0.5]},
                "presentation": {
                    "presentationSupport": "supported",
                    "presentedDrawableEvents": [{"presentedTimeSeconds": 1.0}, {"presentedTimeSeconds": 1.0166666667}],
                },
            }
            (root / "NativeReference" / "formal").mkdir(parents=True)
            (root / "NativeReference" / "formal" / "visible-i32-r1.json").write_text(json.dumps(payload), encoding="utf-8")
            (root / "NativeReference" / "formal" / "visible-selfcheck-2s.json").write_text(json.dumps(payload), encoding="utf-8")
            result = MODULE.analyze(root)
            self.assertEqual(len(result["native"]["visible_runs"]), 1)
            self.assertEqual(len(result["native"]["visible_selfcheck_runs"]), 1)
            self.assertTrue(result["coverage"]["native_visible_formal"])

    def test_report_keeps_native_visible_async_and_contention_sections(self) -> None:
        report = MODULE.report_markdown({
            "generated_at_utc": "now",
            "evidence_root": "/tmp/evidence",
            "native": {
                "offscreen_runs": [{}],
                "offscreen_aggregates": [{
                    "iterations": 32, "run_count": 1,
                    "combined": {
                        "cpu_wall_ms": {"p50": 1.0, "p95": 2.0, "p99": 3.0, "range": {"min": 0.5, "max": 4.0}},
                        "gpu_timer_ms": {"p50": 0.5, "p95": 0.7, "p99": 0.8},
                    },
                }],
                "visible_runs": [{
                    "iterations": 32,
                    "source": {"relative_path": "visible-i32-r1.json"},
                    "presentation": {
                        "raw_positive_unique_presented_time_count": 3,
                        "recomputed_actual_presented_fps": 60.0,
                        "reported_actual_presented_fps": 60.0,
                        "support": "supported",
                    },
                }],
            },
            "android": {
                "runs": [{}],
                "aggregates": [{
                    "mode": "gpu-async", "iterations": 32, "finish_each_frame": False, "run_count": 1,
                    "combined": {"draw_interval_ms": {"p50": 0.1, "p95": 0.2, "p99": 0.3}},
                    "per_run_selected_metric_p95_range_ms": {"min": 0.2, "max": 0.2},
                    "deadline_miss_count": 0, "deadline_sample_count": 0,
                    "positive_deadline_overrun_p95_ms": None, "positive_deadline_overrun_max_ms": None,
                }],
            },
            "comparisons": [],
            "comparison_contract": {},
            "host_context": {
                "memory": {
                    "page_size_bytes": 16384,
                    "swap_delta_after_10s": {
                        "Swapins": {"pages": 1, "mebibytes": 0.015},
                        "Swapouts": {"pages": 2, "mebibytes": 0.031},
                    },
                },
                "resource": {"selected_observations": ["Load Avg: 1, 2, 3"]},
            },
        })
        self.assertIn("## Native Metal reference", report)
        self.assertIn("Native visible presentation", report)
        self.assertIn("gpu-async", report)
        self.assertIn("Desktop contention context", report)
        self.assertIn("0.015 MiB", report)

    def test_capture_only_and_frametimeline_are_separate_diagnostics(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "capture-only.json").write_text(json.dumps({
                "status": "completed", "capture_only": True,
                "capture_throughput": {
                    "raw_capture_fps": 49.567, "unique_marker_observation_fps": 48.494,
                    "raw_capture_frame_count": 100, "unique_marker_count": 98,
                },
                "frame_observations": [
                    {"frame_id": 1, "copy_ms": 0.1, "header_copy_decode_to_ack_flush_ms": 0.2},
                    {"frame_id": 1, "copy_ms": 0.2, "header_copy_decode_to_ack_flush_ms": 0.3},
                ],
            }), encoding="utf-8")
            (root / "frametimeline-analysis.json").write_text(json.dumps({
                "schema": "meomeoplayer.frametimeline-diagnostic.v1",
                "session_epoch": "session2", "app_layer_rows": 784,
                "unique_actual_slice_ids": 784, "retained_app_span_seconds": 13.05,
                "ring_buffer_bytes_overwritten": 21614592,
                "ring_buffer_chunks_overwritten": 748,
                "row_groups": [{"jank_type": "Prediction Error, Buffer Stuffing", "present_type": "Late Present", "count": 781}],
            }), encoding="utf-8")
            capture = MODULE.load_capture_only(root)
            frame = MODULE.load_frametimeline_analysis(root)
            assert capture is not None and frame is not None
            self.assertTrue(capture["capture_only"])
            self.assertAlmostEqual(capture["raw_capture_fps"], 49.567)
            self.assertAlmostEqual(frame["ring_buffer_mebibytes_overwritten"], 20.61328125)
            report = MODULE.report_markdown({
                "generated_at_utc": "now", "evidence_root": str(root),
                "native": {"offscreen_runs": [], "offscreen_aggregates": [], "visible_runs": []},
                "android": {"runs": [], "aggregates": []}, "comparisons": [],
                "capture_only": capture, "frametimeline": frame,
                "comparison_contract": {}, "host_context": None,
            })
            self.assertIn("Capture-only observer", report)
            self.assertIn("FrameTimeline diagnostic", report)
            self.assertIn("781 không có nghĩa là 781 GPU misses", report)


if __name__ == "__main__":
    unittest.main()
