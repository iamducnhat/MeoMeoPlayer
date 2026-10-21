#!/usr/bin/env python3
"""Focused offline tests for the native-surface validation analyzer."""
from __future__ import annotations

import importlib.util
import datetime as dt
import json
from pathlib import Path
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "analyze-metal-surface-validation.py"
SPEC = importlib.util.spec_from_file_location("metal_surface_analysis", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


def raw_gpu(run_id: str, values_ns: list[int]) -> dict[str, object]:
    return {
        "run_id": run_id,
        "mode": "gpu",
        "frame_metrics": {"measured": []},
        "draw_completion": {
            "measured": [{"draw_completion_wall_ns": value} for value in values_ns],
            "scope": "glDrawArrays through glFinish",
        },
        "frame_intervals": {"measured": [], "scope": "callback cadence only"},
    }


class MetalSurfaceValidationTests(unittest.TestCase):
    def test_observer_uses_counter_windows_and_recent_timestamps_without_percentiles(self) -> None:
        payload = {
            "status": "complete",
            "failures": [],
            "session": {"epoch": "epoch-1"},
            "observations": [
                {
                    "observed_at_utc": "2026-01-01T00:00:00Z",
                    "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {
                        "presented": 100, "unique_content_presented": 100,
                        "new_presented_timestamps": [1.0, 1.0166666667, 1.0333333334],
                        "new_unique_content_timestamps": [1.0, 1.0166666667, 1.0333333334],
                        "presented_window_fps": 61.0,
                        "unique_content_presented_window_fps": 60.0,
                        "textureSlots": 3, "textureBytes": 5760000,
                        "stagingBytes": 5760000, "allocationBytes": 34560000,
                        "width": 1600, "height": 900,
                    },
                },
                {
                    "observed_at_utc": "2026-01-01T00:00:02Z",
                    "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {
                        "presented": 160, "unique_content_presented": 160,
                        "new_presented_timestamps": [1.05, 1.0666666667, 1.0833333334],
                        "new_unique_content_timestamps": [1.05, 1.0666666667, 1.0833333334],
                        "presented_window_fps": 61.0,
                        "unique_content_presented_window_fps": 60.0,
                    },
                },
            ],
            "final_gate": {
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
            },
        }
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / "observer.json"
            path.write_text(json.dumps(payload), encoding="utf-8")
            coverage = MODULE.observer_coverage(payload, path, root)
            self.assertTrue(coverage["successful"])
            summary = MODULE.observer_metric_summary(coverage)
            counter = summary["counter_delta_time_windows"]
            self.assertEqual(counter["last_600_window_count"], 1)
            self.assertAlmostEqual(counter["weighted_fps_last_600"], 30.0)
            self.assertNotIn("p95", counter)
            timestamp = summary["recent_timestamp_window"]
            self.assertAlmostEqual(timestamp["fps"], 60.0, places=4)
            self.assertEqual(timestamp["source"], "new_unique_content_timestamps")
            self.assertEqual(timestamp["raw_timestamp_count_available"], 6)
            self.assertEqual(timestamp["last_fragment_timestamp_count"], 3)
            self.assertEqual(timestamp["fragment_count"], 2)
            self.assertEqual(timestamp["sampling_limit_per_observation"], 64)
            reported = summary["reported_window_fps"]
            self.assertAlmostEqual(reported["presented"], 61.0)
            self.assertAlmostEqual(reported["unique_content_presented"], 60.0)
            storage = summary["requested_pixel_storage"]
            self.assertEqual(storage["texture_slots"], 3)
            self.assertEqual(storage["allocation_bytes"], 34560000)
            self.assertIn("not Metal allocatedSize", storage["semantics"])

    def test_append_like_timestamp_fragments_are_accumulated_without_duplicate_points(self) -> None:
        payload = {
            "status": "complete", "failures": [], "session": {"epoch": "epoch-1"},
            "observations": [
                {
                    "observed_at_utc": "2026-01-01T00:00:00Z", "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {"presented": 2, "unique_content_presented": 2,
                                "new_unique_content_timestamps": [10.0, 10.1]},
                },
                {
                    "observed_at_utc": "2026-01-01T00:00:01Z", "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    # A defensive duplicate is harmless if a future producer
                    # retries a checkpoint; the analyzer must not count it twice.
                    "metrics": {"presented": 3, "unique_content_presented": 3,
                                "new_unique_content_timestamps": [10.1, 10.2]},
                },
            ],
            "final_gate": {
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
            },
        }
        coverage = MODULE.observer_coverage(payload, Path("observer.json"), Path("."))
        summary = MODULE.observer_metric_summary(coverage)
        timestamp = summary["recent_timestamp_window"]
        self.assertEqual(timestamp["raw_timestamp_count_available"], 3)
        self.assertAlmostEqual(timestamp["fps"], 10.0, places=4)

    def test_owner_stopped_observer_after_minimum_soak_is_accepted(self) -> None:
        payload = {
            "status": "stopped",
            "stopped_by_owner": True,
            "stop_signal": 2,
            "minimum_soak_seconds_met": True,
            "actual_duration_seconds": 900.0,
            "failures": [],
            "session": {"epoch": "epoch-1"},
            "observations": [
                {
                    "observed_at_utc": "2026-01-01T00:00:00Z",
                    "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {"presented": 1},
                },
                {
                    "observed_at_utc": "2026-01-01T00:00:02Z",
                    "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {"presented": 2},
                },
            ],
            "final_gate": {
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
            },
        }
        coverage = MODULE.observer_coverage(payload, Path("observer.json"), Path("."))
        self.assertTrue(coverage["successful"])
        self.assertTrue(coverage["status_accepted"])
        self.assertEqual(coverage["status_scope"], "stopped_by_owner_after_minimum_soak")
        self.assertEqual(coverage["stop_signal"], 2)

    def test_player_metrics_artifact_completes_storage_snapshot_without_raw_arrays(self) -> None:
        payload = {
            "status": "complete",
            "failures": [],
            "session": {"epoch": "epoch-1"},
            "observations": [
                {
                    "observed_at_utc": "2026-01-01T00:00:00Z",
                    "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {"presented": 1},
                },
                {
                    "observed_at_utc": "2026-01-01T00:00:02Z",
                    "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {"presented": 2},
                },
            ],
            "final_gate": {
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
            },
        }
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "metal-player-observer.json").write_text(json.dumps(payload), encoding="utf-8")
            (root / "metal-metrics.json").write_text(json.dumps({
                "schema": "metrics",
                "status": "valid",
                "generatedAt": 123.0,
                "width": 1600,
                "height": 900,
                "textureSlots": 3,
                "textureBytes": 5760000,
                "stagingBytes": 5760000,
                "allocationBytes": 34560000,
                "recentPresentedTimes": [1.0, 1.1],
            }), encoding="utf-8")
            result = MODULE.load_observer(root)
            storage = result["requested_pixel_storage"]
            self.assertEqual(storage["texture_slots"], 3)
            self.assertEqual(storage["texture_bytes"], 5760000)
            self.assertEqual(storage["allocation_bytes"], 34560000)
            self.assertEqual(storage["width"], 1600)
            self.assertNotIn("recentPresentedTimes", result["metal_metrics"])

    def test_memory_profile_parser_keeps_physical_footprint_separate_from_rss(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sample = root / "profile-after-player.txt"
            sample.write_text(
                "Physical footprint:         2.4G\n"
                "Physical footprint (peak):  4.6G\n",
                encoding="utf-8",
            )
            vmmap = root / "vmmap-after-player.txt"
            vmmap.write_text(
                "Physical footprint:         2.4G\n"
                "Physical footprint (peak):  4.6G\n"
                "DefaultMallocZone_0x1  7.2G  25.4M  25.4M  2.1G  917483  2.0G  166.1M  8%  1978\n",
                encoding="utf-8",
            )
            profiles = MODULE.load_memory_profiles(root)
            self.assertIsNotNone(profiles)
            assert profiles is not None
            by_role = {entry["role"]: entry for entry in profiles["entries"]}
            self.assertEqual(by_role["after_player_vmmap"]["physical_footprint_peak"], "4.6G")
            self.assertEqual(by_role["after_player_vmmap"]["default_malloc_zone"]["allocation_count"], 917483)
            self.assertIn("outside the formal observer", profiles["scope"])

    def test_startup_diagnostics_keeps_rejected_anr_separate_from_clean_boots(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "anr-preflight-receipt.json").write_text(json.dumps({
                "accepted_for_measurements": False,
                "reason": "SystemUI ANR during startup preflight",
            }), encoding="utf-8")
            (root / "restart-startup.json").write_text(json.dumps({
                "boot_completed": "1", "events": "", "boot_id": "boot-1",
            }), encoding="utf-8")
            (root / "single-invalidation-startup.json").write_text(json.dumps({
                "boot_completed_observed": True, "event_lines": [],
                "accepted_no_startup_anr": True, "boot_id": "boot-2",
            }), encoding="utf-8")
            result = MODULE.load_startup_diagnostics(root)
            self.assertIsNotNone(result)
            assert result is not None
            self.assertFalse(result["preflight"]["accepted_for_measurements"])
            self.assertEqual(sum(item["clean_boot_evidence"] for item in result["clean_boot_receipts"]), 2)

    def test_post_diagnostic_stall_is_outside_qualification_window(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "post-diagnostic-display-stall.json").write_text(json.dumps({
                "at": "2026-01-01T00:00:00Z",
                "phase": "post_benchmark_memory_diagnostics",
                "measured_observer_already_stopped": True,
                "observed": "Home picture stopped updating; RX very sparse; processes alive; source cause unresolved",
                "metal": {"errors": 0, "received": 100, "presented": 99, "droppedOrCoalesced": 1, "presentedWindowFPS": 43.8},
                "invalidation_scope": "does not invalidate earlier continuous observer window; disallows full stability claim beyond that window",
            }), encoding="utf-8")
            result = MODULE.load_post_diagnostic_display_stall(root)
            self.assertIsNotNone(result)
            assert result is not None
            self.assertTrue(result["measured_observer_already_stopped"])
            self.assertTrue(result["processes_alive"])
            self.assertTrue(result["receive_path_sparse"])
            self.assertTrue(result["source_cause_unresolved"])
            self.assertEqual(result["metal_snapshot"]["errors"], 0)
            self.assertIn("process/identity coverage", result["scope"])
            self.assertIn("Continuous presented play was a separate status", result["scope"])

    def test_observed_physical_footprint_uses_samples_not_lifetime_peak(self) -> None:
        rows = [
            {
                "observed_at": dt.datetime(2026, 1, 1, 0, 0, tzinfo=dt.timezone.utc),
                "player_physical_footprint_bytes": 960058192,
                "player_physical_footprint_source": "libproc.proc_pid_rusage:RUSAGE_INFO_V0.ri_phys_footprint",
                "player_physical_footprint_unavailable_reason": None,
            },
            {
                "observed_at": dt.datetime(2026, 1, 1, 0, 1, tzinfo=dt.timezone.utc),
                "player_physical_footprint_bytes": 1021973352,
                "player_physical_footprint_source": "libproc.proc_pid_rusage:RUSAGE_INFO_V0.ri_phys_footprint",
                "player_physical_footprint_unavailable_reason": None,
            },
        ]
        summary = MODULE.observed_physical_footprint_summary(rows, "player")
        self.assertTrue(summary["available"])
        self.assertEqual(summary["sample_count"], 2)
        self.assertEqual(summary["first_observed_bytes"], 960058192)
        self.assertEqual(summary["last_observed_bytes"], 1021973352)
        self.assertEqual(summary["growth_bytes"], 61915160)
        self.assertEqual(summary["elapsed_seconds"], 60.0)
        self.assertEqual(summary["source"], "libproc.proc_pid_rusage:RUSAGE_INFO_V0.ri_phys_footprint")
        self.assertNotIn("peak", summary["observed_statistics"])

    def test_zero_delta_windows_are_retained_and_stale_scalar_is_flagged_separately(self) -> None:
        observations = []
        for seconds, counter, scalar in ((0, 100, 52.66), (2, 100, 52.66), (4, 100, 52.66), (6, 120, 52.66)):
            observations.append({
                "observed_at_utc": f"2026-01-01T00:00:{seconds:02d}Z",
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                "metrics": {
                    "status": "valid",
                    "errors": 0,
                    "freshness_seconds": 0.5,
                    "generated_age_seconds": 0.5,
                    "unique_content_presented": counter,
                    "presented": counter,
                    "reported_unique_content_presented_window_fps": scalar,
                    "reported_presented_window_fps": scalar,
                },
            })
        payload = {
            "status": "complete", "failures": [], "session": {"epoch": "epoch-1"},
            "observations": observations,
            "final_gate": {
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
            },
        }
        coverage = MODULE.observer_coverage(payload, Path("observer.json"), Path("."))
        summary = MODULE.observer_metric_summary(coverage)
        progress = summary["presentation_progress"]
        self.assertEqual(summary["counter_delta_time_windows"]["last_600_window_count"], 3)
        self.assertEqual(summary["counter_delta_time_windows"]["invalid_window_count"], 0)
        self.assertEqual(progress["zero_progress_window_count"], 2)
        self.assertEqual(progress["positive_progress_window_count"], 1)
        self.assertEqual(progress["status"], "flat_or_limited_progress")
        self.assertFalse(progress["continuous_presented_play_qualified"])
        self.assertEqual(progress["flat_intervals"]["interval_count"], 1)
        self.assertAlmostEqual(progress["flat_intervals"]["max_seconds"], 4.0)
        self.assertTrue(progress["reported_scalar_fps"]["stale_scalar_fps_suspected"])
        self.assertTrue(summary["metrics_freshness"]["snapshot_metadata_valid"])

    def test_external_flat_interval_diagnostic_never_becomes_a_gate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "presentation-flat-intervals.json").write_text(json.dumps({
                "scope": "flat intervals >= 4s; diagnostic only",
                "same_session": "epoch-1",
                "intervals": [{
                    "start": "2026-01-01T00:00:00Z",
                    "end": "2026-01-01T00:00:05Z",
                    "seconds": 5.0,
                    "presented": 100,
                    "received_delta": 20,
                    "uploaded_delta": 19,
                }],
            }), encoding="utf-8")
            result = MODULE.load_presentation_flat_interval_diagnostic(root)
            self.assertIsNotNone(result)
            assert result is not None
            self.assertTrue(result["valid"])
            self.assertEqual(result["interval_count"], 1)
            self.assertFalse(result["qualification_gate"])

    def test_timestamp_rate_never_pools_capped_fragments_across_omitted_points(self) -> None:
        payload = {
            "status": "complete", "failures": [], "session": {"epoch": "epoch-1"},
            "observations": [
                {
                    "observed_at_utc": "2026-01-01T00:00:00Z", "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    # The first fragment ends at 1.05s. The observer's bounded
                    # tail omits timestamps between this and the next fragment.
                    "metrics": {"new_unique_content_timestamps": [1.0, 1.0166666667, 1.0333333334, 1.05]},
                },
                {
                    "observed_at_utc": "2026-01-01T00:00:02Z", "session_epoch": "epoch-1",
                    "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                    "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                    "metrics": {"new_unique_content_timestamps": [2.0, 2.0166666667, 2.0333333334]},
                },
            ],
            "final_gate": {
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
            },
        }
        coverage = MODULE.observer_coverage(payload, Path("observer.json"), Path("."))
        summary = MODULE.observer_metric_summary(coverage)
        timestamp = summary["recent_timestamp_window"]
        # A pooled calculation would be roughly 5.8 FPS. The valid result is
        # the 60 FPS cadence inside the latest contiguous fragment.
        self.assertAlmostEqual(timestamp["latest_fragment_fps"], 60.0, places=4)
        self.assertAlmostEqual(timestamp["fps"], 60.0, places=4)
        self.assertEqual(timestamp["fragment_count"], 2)
        self.assertEqual(timestamp["last_fragment_timestamp_count"], 3)

    def test_context_and_rejected_preflight_are_kept_outside_measurement_populations(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "host-load-during-soak.json").write_text(json.dumps({
                "at": "2026-01-01T00:00:00Z",
                "load": "vm.loadavg: { 6.19 8.11 8.86 }",
                "swap": "vm.swapusage: total = 17408.00M  used = 15773.12M  free = 1634.88M  (encrypted)",
                "processes": "omitted",
            }), encoding="utf-8")
            (root / "android-soak-rejected-missing-install-receipt.json").write_text(json.dumps({
                "schema": "android", "status": "failed", "runs": [],
                "errors": ["probe package already exists; pass --installed-probe-receipt explicitly"],
                "outcome": {"measurements_completed": False},
            }), encoding="utf-8")
            host = MODULE.load_host_context(root)
            self.assertIsNotNone(host)
            assert host is not None
            self.assertEqual(host["during_soak"]["load_average_1_5_15"], [6.19, 8.11, 8.86])
            self.assertEqual(host["during_soak"]["swap"]["used_mib"], 15773.12)
            rejected = MODULE.load_rejected_attempts(root)
            self.assertEqual(len(rejected), 1)
            self.assertEqual(rejected[0]["classification"], "preflight_rejected_before_measurements")
            self.assertEqual(rejected[0]["run_count"], 0)

    def test_counter_segments_are_warmup_excluded_and_run_bounded(self) -> None:
        observations = []
        for index, seconds in enumerate((0, 4, 6, 8, 10, 12)):
            observations.append({
                "observed_at_utc": f"2026-01-01T00:00:{seconds:02d}Z",
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player", "rss_kib": 60_000 + index * 1_000},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
                "metrics": {
                    "presented": index * 20,
                    "unique_content_presented": index * 20,
                    "new_unique_content_timestamps": [100.0 + index, 100.0166666667 + index],
                },
            })
        payload = {
            "status": "complete", "failures": [], "session": {"epoch": "epoch-1"},
            "observations": observations,
            "final_gate": {
                "session_epoch": "epoch-1",
                "player": {"pid": 11, "start_time": "player-start", "executable_path": "/player"},
                "qemu": {"pid": 12, "start_time": "qemu-start", "executable_path": "/qemu"},
            },
        }
        coverage = MODULE.observer_coverage(payload, Path("observer.json"), Path("."))
        runs = [
            {
                "run_id": "formal-1", "phase": "formal", "mode": "gpu", "iterations": 32,
                "finish_each_frame": True, "session_epoch": "epoch-1",
                "started_at_utc": "2026-01-01T00:00:00Z",
                "requested_warmup_ms": 2_000, "requested_duration_ms": 6_000,
                "measured_elapsed_ms": 8_000, "qualification": {"qualified": True},
            },
            {
                "run_id": "soak-1", "phase": "soak", "mode": "gpu-async", "iterations": 512,
                "finish_each_frame": True, "session_epoch": "epoch-1",
                "started_at_utc": "2026-01-01T00:00:08.5Z",
                "requested_warmup_ms": 500, "requested_duration_ms": 3_500,
                "measured_elapsed_ms": 4_000, "qualification": {"qualified": True},
            },
        ]
        segments = MODULE.observer_counter_segments(coverage, runs)
        self.assertEqual(len(segments), 2)
        self.assertEqual(segments[0]["observer_sample_count"], 3)
        self.assertEqual(segments[0]["presentation_counter"]["delta"], 40)
        self.assertAlmostEqual(segments[0]["presentation_counter"]["rate_per_observed_second"], 10.0)
        self.assertEqual(segments[1]["observer_sample_count"], 2)
        self.assertEqual(segments[1]["presentation_counter"]["delta"], 20)
        self.assertAlmostEqual(segments[1]["presentation_counter"]["rate_per_observed_second"], 10.0)
        self.assertEqual(segments[0]["presentation_progress"]["status"], "positive_progress")
        self.assertTrue(segments[0]["continuous_presented_play_qualified"])
        self.assertEqual(segments[0]["player_rss_kib"]["p50"], 62000.0)

    def test_formal_comparison_excludes_failed_identity_and_keeps_soak_separate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            raw_path = root / "samples-formal.json"
            raw_path.write_text(json.dumps(raw_gpu("formal-1", [1_000_000, 2_000_000, 3_000_000])), encoding="utf-8")
            soak_raw = root / "samples-soak.json"
            soak_raw.write_text(json.dumps(raw_gpu("soak-1", [4_000_000, 5_000_000])), encoding="utf-8")
            observer = {
                "status": "complete", "failures": [], "session": {"epoch": "epoch-1"},
                "observations": [
                    {"observed_at_utc": "2026-01-01T00:00:00Z", "session_epoch": "epoch-1",
                     "player": {"pid": 11, "start_time": "start", "executable_path": "/player"},
                     "qemu": {"pid": 12, "start_time": "qstart", "executable_path": "/qemu"}, "metrics": {"presented": 0}},
                    {"observed_at_utc": "2026-01-01T00:01:00Z", "session_epoch": "epoch-1",
                     "player": {"pid": 11, "start_time": "start", "executable_path": "/player"},
                     "qemu": {"pid": 12, "start_time": "qstart", "executable_path": "/qemu"}, "metrics": {"presented": 60}},
                ],
                "final_gate": {"session_epoch": "epoch-1",
                                "player": {"pid": 11, "start_time": "start", "executable_path": "/player"},
                                "qemu": {"pid": 12, "start_time": "qstart", "executable_path": "/qemu"}},
            }
            (root / "observer-metal-player-observer.json").write_text(json.dumps(observer), encoding="utf-8")
            formal_report = {
                "schema": "android",
                "status": "complete",
                "session": {"epoch": "epoch-1"},
                "outcome": {
                    "measurements_completed": True,
                    "session_constant": True,
                    "player_identity_constant": True,
                },
                "runs": [{
                    "run_id": "formal-1", "mode": "gpu", "worker_mode": "gpu",
                    "iterations": 32, "finish_each_frame": True,
                    "started_at_utc": "2026-01-01T00:00:10Z",
                    "finished_at_utc": "2026-01-01T00:00:20Z",
                    "session_epoch": "epoch-1", "status": "complete",
                    "raw_samples_json_path": str(raw_path),
                    "result": {"status": "complete", "mode": "gpu", "iterations": 32},
                }],
            }
            (root / "android-matrix.json").write_text(json.dumps(formal_report), encoding="utf-8")
            soak_report = dict(formal_report)
            soak_report["runs"] = [dict(formal_report["runs"][0], run_id="soak-1", raw_samples_json_path=str(soak_raw), started_at_utc="2026-01-01T00:00:30Z", finished_at_utc="2026-01-01T00:00:40Z")]
            (root / "android-soak.json").write_text(json.dumps(soak_report), encoding="utf-8")
            baseline = {
                "schema": "baseline", "coverage": {"execution_validity": True},
                "android": {"onscreen_baseline_aggregates": [{
                    "mode": "gpu", "iterations": 32, "finish_each_frame": True,
                    "run_count": 2,
                    "combined": {"draw_interval_ms": {"p50": 1.5, "p95": 2.5, "p99": 3.0}},
                    "per_run_selected_metric_p95_range_ms": {"min": 2.0, "max": 3.0},
                }]},
            }
            baseline_path = root / "analysis.json"
            baseline_path.write_text(json.dumps(baseline), encoding="utf-8")
            result = MODULE.analyze(root, baseline_path)
            self.assertEqual(result["formal"]["qualified_run_count"], 1)
            self.assertEqual(result["soak"]["run_count"], 1)
            self.assertEqual(result["soak"]["qualified_run_count"], 1)
            self.assertEqual(len(result["comparisons"]), 1)
            self.assertEqual(result["comparisons"][0]["baseline_run_count"], 2)
            self.assertEqual(result["comparisons"][0]["after_run_count"], 1)
            self.assertEqual(result["soak"]["aggregates"][0]["run_count"], 1)

    def test_identity_gate_failure_is_retained_with_reason(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            observer = {"status": "failed", "failures": ["player replaced"], "session": {"epoch": "epoch"}, "observations": []}
            path = root / "observer.json"
            path.write_text(json.dumps(observer), encoding="utf-8")
            coverage = MODULE.observer_coverage(observer, path, root)
            qualification = MODULE.qualify_run(
                {"status": "complete", "session": {"epoch": "epoch"}, "outcome": {
                    "measurements_completed": True, "session_constant": True,
                    "player_identity_constant": False,
                }},
                {"status": "complete", "session_epoch": "epoch", "started_at_utc": "2026-01-01T00:00:01Z", "finished_at_utc": "2026-01-01T00:00:02Z", "result": {"status": "complete"}},
                None, coverage, "formal",
            )
            self.assertFalse(qualification["qualified"])
            self.assertTrue(any("player_identity_constant" in reason for reason in qualification["failure_reasons"]))
            self.assertTrue(any("observer" in reason.lower() for reason in qualification["failure_reasons"]))


if __name__ == "__main__":
    unittest.main()
