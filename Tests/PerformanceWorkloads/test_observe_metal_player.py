#!/usr/bin/env python3
"""Offline tests for the host-only Metal player observer."""
from __future__ import annotations

import dataclasses
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "observe-metal-player.py"
spec = importlib.util.spec_from_file_location("observe_metal_player", SCRIPT)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)


class ObserveMetalPlayerTests(unittest.TestCase):
    def test_rusage_info_v0_layout_matches_macos_sdk(self) -> None:
        self.assertEqual(module.ctypes.sizeof(module._RusageInfoV0), 96)
        self.assertEqual(module._RusageInfoV0.ri_phys_footprint.offset, 72)
        self.assertEqual(module.RUSAGE_INFO_V0, 0)

    def test_physical_footprint_decodes_current_bytes_without_freezing_target(self) -> None:
        class FakeLibproc:
            def proc_pid_rusage(self, pid: int, flavor: int, buffer: object) -> int:
                self.arguments = (pid, flavor)
                info = module.ctypes.cast(
                    buffer, module.ctypes.POINTER(module._RusageInfoV0)
                ).contents
                info.ri_phys_footprint = 987_654_321
                return 0

        fake = FakeLibproc()
        with mock.patch.object(module, "_load_libproc", return_value=fake):
            footprint = module.read_physical_footprint(93368)
        self.assertEqual(footprint.bytes, 987_654_321)
        self.assertEqual(footprint.source, module.PHYSICAL_FOOTPRINT_SOURCE)
        self.assertIsNone(footprint.unavailable_reason)
        self.assertEqual(fake.arguments, (93368, module.RUSAGE_INFO_V0))

    def test_physical_footprint_unavailable_is_optional(self) -> None:
        with mock.patch.object(module, "_load_libproc", return_value=None), mock.patch.object(
            module, "_libproc_load_error", "unsupported platform: linux"
        ):
            footprint = module.read_physical_footprint(93368)
        self.assertIsNone(footprint.bytes)
        self.assertIsNone(footprint.source)
        self.assertEqual(footprint.unavailable_reason, "unsupported platform: linux")

    def test_physical_footprint_api_failure_is_recorded_without_gate_failure(self) -> None:
        class FailingLibproc:
            def proc_pid_rusage(self, _pid: int, _flavor: int, _buffer: object) -> int:
                module.ctypes.set_errno(13)
                return -1

        with mock.patch.object(module, "_load_libproc", return_value=FailingLibproc()):
            footprint = module.read_physical_footprint(93368)
        self.assertIsNone(footprint.bytes)
        self.assertIsNone(footprint.source)
        self.assertIn("proc_pid_rusage failed", footprint.unavailable_reason or "")

    def test_process_row_handles_spaces_and_requires_exact_executable_prefix(self) -> None:
        executable = Path(
            "/Users/test/Library/Application Support/MeoMeoPlayer/Instances/"
            "d53b5e9d-2953-4c9f-aab0-2b74824b9e73/MeoMeo Android Device.app/"
            "Contents/MacOS/MeoMeoPlayer"
        )
        row = " 93368 1 Mon Oct 19 16:01:31 2026 0.5 1234 5678 " + str(executable) + " --display"
        parsed = module.parse_ps_process_row(row, expected_path=executable)
        self.assertEqual(parsed.pid, 93368)
        self.assertEqual(parsed.start_time, "Mon Oct 19 16:01:31 2026")
        self.assertEqual(parsed.rss_kib, 1234)
        self.assertEqual(parsed.vsz_kib, 5678)
        with self.assertRaises(module.ObserverError):
            module.parse_ps_process_row(
                row.replace("MeoMeoPlayer --display", "MeoMeoPlayer-replaced --display"),
                expected_path=executable,
            )

    def test_explicit_player_bundle_is_absolute_app_and_keeps_exact_executable_role(self) -> None:
        session = SimpleNamespace(device_id="ignored")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / "Disposable Player.app"
            executable = bundle / "Contents" / "MacOS" / "MeoMeoPlayer"
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"fixture executable")
            executable.chmod(0o755)

            selected_bundle, selected_executable = module.canonical_player_paths(session, bundle)
            self.assertEqual(selected_bundle, bundle.resolve())
            self.assertEqual(selected_executable, executable.resolve())

            with self.assertRaisesRegex(module.ObserverError, "absolute path"):
                module.canonical_player_paths(session, Path("relative.app"))
            with self.assertRaisesRegex(module.ObserverError, "does not exist"):
                module.canonical_player_paths(session, root / "missing.app")
            with self.assertRaisesRegex(module.ObserverError, r"\.app bundle"):
                module.canonical_player_paths(session, root / "not-an-app")

    def test_explicit_player_bundle_rejects_missing_or_escaped_executable(self) -> None:
        session = SimpleNamespace(device_id="ignored")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            missing = root / "Missing.app"
            (missing / "Contents" / "MacOS").mkdir(parents=True)
            with self.assertRaisesRegex(module.ObserverError, "path mismatch"):
                module.canonical_player_paths(session, missing)

            escaped = root / "Escaped.app"
            target = root / "outside-player"
            target.write_bytes(b"outside executable")
            target.chmod(0o755)
            executable = escaped / "Contents" / "MacOS" / "MeoMeoPlayer"
            executable.parent.mkdir(parents=True)
            executable.symlink_to(target)
            with self.assertRaisesRegex(module.ObserverError, "resolves outside"):
                module.canonical_player_paths(session, escaped)

    def test_player_bundle_cli_is_optional_and_validated_without_changing_default(self) -> None:
        parser = module.build_parser()
        default = parser.parse_args(["--self-test"])
        self.assertIsNone(default.player_bundle)
        explicit = "/tmp/disposable-final/MeoMeo Android Device.app"
        args = parser.parse_args(["--player-bundle", explicit, "--self-test"])
        module.validate_arguments(args, parser)
        self.assertEqual(str(args.player_bundle), explicit)
        with self.assertRaises(SystemExit):
            invalid = parser.parse_args(["--player-bundle", "relative.app", "--self-test"])
            module.validate_arguments(invalid, parser)

    def test_process_identity_rejects_pid_start_or_hash_change(self) -> None:
        executable = Path("/Users/test/MeoMeo Android Device.app/Contents/MacOS/MeoMeoPlayer")
        row = " 1 2 Mon Oct 19 16:01:31 2026 1.0 100 200 " + str(executable)
        identity = module.dataclasses.replace(
            module.parse_ps_process_row(row, expected_path=executable),
            executable_sha256="a" * 64,
        )
        self.assertTrue(identity.matches(module.dataclasses.replace(identity, observed_at_utc="later")))
        self.assertFalse(identity.matches(module.dataclasses.replace(identity, pid=3)))
        self.assertFalse(identity.matches(module.dataclasses.replace(identity, start_time="Mon Oct 19 16:01:32 2026")))
        self.assertFalse(identity.matches(module.dataclasses.replace(identity, executable_sha256="b" * 64)))
        self.assertTrue(identity.matches(module.dataclasses.replace(identity, physical_footprint_bytes=1234)))

    def test_metrics_aliases_and_freshness_are_recorded(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "metal-metrics.json"
            path.write_text(json.dumps({
                "schema": 1,
                # Swift JSONEncoder's default Date encoding is seconds since
                # 2001-01-01; the observer also accepts ISO timestamps.
                "generatedAt": (module.dt.datetime(2026, 10, 19, tzinfo=module.dt.timezone.utc) - module.dt.datetime(2001, 1, 1, tzinfo=module.dt.timezone.utc)).total_seconds(),
                "received": 100,
                "presented": 90,
                "uniqueContentPresented": 80,
                "stagingBytes": 2048,
                "allocationBytes": 4096,
                "presentedWindowFPS": 59.5,
                "uniqueContentPresentedWindowFPS": 58.5,
                "lastPresentedTime": 12.5,
                "recentIntervals": [16.666, 16.667],
            }), encoding="utf-8")
            snapshot = module.read_metrics(path, module.dt.datetime(2026, 10, 19, 9, 0, 1, tzinfo=module.dt.timezone.utc))
        self.assertEqual(snapshot.status, "valid")
        self.assertEqual(snapshot.presented, 90)
        self.assertEqual(snapshot.unique_content_presented, 80)
        self.assertEqual(snapshot.staging_bytes, 2048)
        self.assertEqual(snapshot.allocation_bytes, 4096)
        self.assertEqual(snapshot.total_allocation, 4096)
        self.assertEqual(snapshot.presented_window_fps, 59.5)
        self.assertEqual(snapshot.last_presented_time, 12.5)
        self.assertEqual(snapshot.recent_intervals_ms, (16.666, 16.667))
        self.assertEqual(snapshot.total_allocation, 4096)
        self.assertIsNotNone(snapshot.freshness_seconds)
        compact = snapshot.public_dict()
        self.assertNotIn("recent_presented_times", compact)
        self.assertEqual(compact["recent_presented_timestamp_count"], 0)
        # Presentation diagnostics are additive.  A legacy metrics writer
        # must still produce the fields in every observer row, but with None
        # so absence cannot be read as a zero or false observation.
        self.assertIsNone(snapshot.draw_calls)
        self.assertIsNone(snapshot.window_visible)
        self.assertIn("draw_calls", compact)
        self.assertIsNone(compact["draw_calls"])
        self.assertIsNone(compact["window_visible"])

    def test_presentation_diagnostics_preserve_real_zero_and_false_values(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "metal-metrics.json"
            path.write_text(json.dumps({
                "schema": 1,
                "generatedAt": "2026-10-19T09:00:00Z",
                "presented": 0,
                "drawCalls": 0,
                "drawRetryExhausted": 0,
                "drawableAcquired": 0,
                "drawableUnavailable": 0,
                "presentCallCount": 0,
                "presentedCallbackCount": 0,
                "presentedTimeZeroCount": 0,
                "windowVisible": False,
                "windowOcclusionVisible": False,
                "windowMiniaturized": False,
                "windowInLiveResize": False,
                "viewHidden": False,
                "visibleRectIsEmpty": True,
                "suspended": False,
                "presentationVisibility": "hidden",
                "suspensionReason": "window-hidden",
            }), encoding="utf-8")
            snapshot = module.read_metrics(
                path, module.dt.datetime(2026, 10, 19, 9, 0, 1, tzinfo=module.dt.timezone.utc)
            )
        self.assertEqual(snapshot.status, "valid")
        self.assertEqual(snapshot.draw_calls, 0)
        self.assertEqual(snapshot.draw_retry_exhausted, 0)
        self.assertEqual(snapshot.drawable_acquired, 0)
        self.assertEqual(snapshot.drawable_unavailable, 0)
        self.assertEqual(snapshot.present_call_count, 0)
        self.assertEqual(snapshot.presented_callback_count, 0)
        self.assertEqual(snapshot.presented_time_zero_count, 0)
        self.assertFalse(snapshot.window_visible)
        self.assertFalse(snapshot.window_occlusion_visible)
        self.assertFalse(snapshot.window_miniaturized)
        self.assertFalse(snapshot.window_in_live_resize)
        self.assertFalse(snapshot.view_hidden)
        self.assertTrue(snapshot.visible_rect_is_empty)
        self.assertFalse(snapshot.suspended)
        self.assertEqual(snapshot.presentation_visibility, "hidden")
        self.assertEqual(snapshot.suspension_reason, "window-hidden")
        compact = snapshot.public_dict()
        self.assertEqual(compact["draw_calls"], 0)
        self.assertIs(compact["window_visible"], False)
        self.assertIs(compact["suspended"], False)

    def test_presentation_diagnostics_reject_malformed_types_without_coercion(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "metal-metrics.json"
            path.write_text(json.dumps({
                "schema": 1,
                "generatedAt": "2026-10-19T09:00:00Z",
                "drawCalls": "0",
                "drawRetryExhausted": "0",
                "drawableAcquired": 0.0,
                "drawableUnavailable": False,
                "presentCallCount": -1,
                "presentedCallbackCount": [],
                "presentedTimeZeroCount": "zero",
                "windowVisible": "false",
                "windowOcclusionVisible": 0,
                "windowMiniaturized": 1,
                "windowInLiveResize": "false",
                "viewHidden": None,
                "visibleRectIsEmpty": "true",
                "suspended": 0,
                "presentationVisibility": 4,
                "suspensionReason": ["hidden"],
            }), encoding="utf-8")
            snapshot = module.read_metrics(
                path, module.dt.datetime(2026, 10, 19, 9, 0, 1, tzinfo=module.dt.timezone.utc)
            )
        self.assertEqual(snapshot.status, "valid")
        self.assertIsNone(snapshot.draw_calls)
        self.assertIsNone(snapshot.draw_retry_exhausted)
        self.assertIsNone(snapshot.drawable_acquired)
        self.assertIsNone(snapshot.drawable_unavailable)
        self.assertIsNone(snapshot.present_call_count)
        self.assertIsNone(snapshot.presented_callback_count)
        self.assertIsNone(snapshot.presented_time_zero_count)
        self.assertIsNone(snapshot.window_visible)
        self.assertIsNone(snapshot.window_occlusion_visible)
        self.assertIsNone(snapshot.window_miniaturized)
        self.assertIsNone(snapshot.window_in_live_resize)
        self.assertIsNone(snapshot.view_hidden)
        self.assertIsNone(snapshot.visible_rect_is_empty)
        self.assertIsNone(snapshot.suspended)
        self.assertIsNone(snapshot.presentation_visibility)
        self.assertIsNone(snapshot.suspension_reason)

    def test_new_timestamp_persistence_is_deduplicated_after_previous_last(self) -> None:
        self.assertEqual(
            module.new_unique_timestamps((1.0, 1.0, 1.016, 1.033, 1.016), 1.0),
            (1.016, 1.033),
        )
        self.assertEqual(module.MAX_OBSERVATIONS, 1_801)
        self.assertEqual(module.CHECKPOINT_INTERVAL_SECONDS, 30.0)

    def test_presented_fps_uses_counter_and_timestamp_delta_and_deduplicates(self) -> None:
        previous = module.MetricsSnapshot(
            "valid", None, 0.1, None, None, 10, 10, 10, 10, 8, 0, 0,
            9.95, (16.666,), 1024,
            None, None, None, None, None, None, None, (), (),
        )
        current = dataclasses.replace(previous, presented=10, last_presented_time=10.0)
        derived = module.derive_presentation_metrics(current, previous)
        self.assertEqual(derived["presented_counter_delta"], 2)
        self.assertAlmostEqual(derived["presented_timestamp_delta_fps"], 40.0)

        unique_previous = dataclasses.replace(previous, unique_content_presented=7)
        unique_current = dataclasses.replace(current, unique_content_presented=8)
        unique_derived = module.derive_presentation_metrics(unique_current, unique_previous)
        self.assertEqual(unique_derived["deduplicated_presented_counter_delta"], 1)
        self.assertAlmostEqual(unique_derived["presented_timestamp_delta_fps"], 20.0)

        duplicate = dataclasses.replace(current, presented=10, last_presented_time=10.0)
        duplicate_derived = module.derive_presentation_metrics(duplicate, current)
        self.assertTrue(duplicate_derived["presented_timestamp_duplicate"])
        self.assertIsNone(duplicate_derived["presented_timestamp_delta_fps"])
        self.assertIn("received is not FPS", duplicate_derived["fps_scope"])

    def test_activity_report_fences_session_and_requires_all_nine_runs(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            session_file = root / "session.json"
            session_file.write_text("{}", encoding="utf-8")
            session = module.SessionIdentity(
                session_file=session_file.resolve(),
                device_id="device-id",
                epoch="epoch-id",
                qemu_pid=1234,
                avd_name="avd",
                qemu_executable_path=None,
            )
            report_path = root / "workloads.json"
            base = {
                "schema": "meomeoplayer.android-performance-workloads.v1",
                "status": "running",
                "session": {
                    "session_file": str(session_file),
                    "device_id": "device-id",
                    "epoch": "epoch-id",
                    "process_id": 1234,
                },
                "runs": [],
            }
            report_path.write_text(json.dumps(base), encoding="utf-8")
            running = module.read_activity_report(report_path, session, allow_pending=False)
            self.assertEqual(running.state, "running")
            self.assertFalse(running.allows_stale_metrics)

            incomplete = dict(base)
            incomplete["status"] = "complete"
            incomplete["progress"] = {"completed": 3, "total": 3}
            incomplete["runs"] = [
                {"status": "complete", "session_epoch": "epoch-id"}
                for _ in range(3)
            ]
            report_path.write_text(json.dumps(incomplete), encoding="utf-8")
            with self.assertRaisesRegex(module.ObserverError, "all nine"):
                module.read_activity_report(report_path, session, allow_pending=False)

            complete = dict(base)
            complete["status"] = "complete"
            complete["progress"] = {"completed": 9, "total": 9}
            complete["runs"] = [
                {"status": "complete", "session_epoch": "epoch-id"}
                for _ in range(9)
            ]
            report_path.write_text(json.dumps(complete), encoding="utf-8")
            snapshot = module.read_activity_report(report_path, session, allow_pending=False)
            self.assertEqual(snapshot.state, "complete")
            self.assertTrue(snapshot.allows_stale_metrics)

            mismatch = dict(complete)
            mismatch["session"] = dict(complete["session"], epoch="other-epoch")
            report_path.write_text(json.dumps(mismatch), encoding="utf-8")
            with self.assertRaisesRegex(module.ObserverError, "epoch"):
                module.read_activity_report(report_path, session, allow_pending=False)

    def test_activity_freshness_keeps_default_and_running_reports_strict(self) -> None:
        stale = module.MetricsSnapshot(
            status="valid",
            file_mtime_utc=None,
            freshness_seconds=6.0,
            generated_at=None,
            generated_age_seconds=None,
            received=None,
            uploaded=None,
            submitted=None,
            completed=None,
            presented=None,
            dropped_or_coalesced=None,
            errors=None,
            last_presented_time=None,
            recent_intervals_ms=(),
            total_allocation=None,
        )
        running = module.ActivitySnapshot(
            state="running", report_status="running", session_file="/tmp/session.json",
            device_id="device-id", epoch="epoch-id", qemu_pid=1234,
            completed_runs=None, total_runs=None,
        )
        with self.assertRaisesRegex(module.ObserverError, "stale"):
            module.metrics_freshness_policy(stale, 20.0, None)
        with self.assertRaisesRegex(module.ObserverError, "running"):
            module.metrics_freshness_policy(stale, 20.0, running)

    def test_completed_activity_records_stale_idle_snapshot_without_fabricating_frames(self) -> None:
        stale_occluded = module.MetricsSnapshot(
            status="valid",
            file_mtime_utc=None,
            freshness_seconds=6.0,
            generated_at=None,
            generated_age_seconds=None,
            received=40,
            uploaded=40,
            submitted=40,
            completed=40,
            presented=40,
            dropped_or_coalesced=0,
            errors=0,
            last_presented_time=4.0,
            recent_intervals_ms=(),
            total_allocation=4096,
            window_occlusion_visible=False,
        )
        complete = module.ActivitySnapshot(
            state="complete", report_status="complete", session_file="/tmp/session.json",
            device_id="device-id", epoch="epoch-id", qemu_pid=1234,
            completed_runs=9, total_runs=9,
        )
        policy = module.metrics_freshness_policy(stale_occluded, 20.0, complete)
        self.assertEqual(policy["metrics_freshness_mode"], "recorded_idle_snapshot")
        self.assertTrue(policy["metrics_stale_allowed"])
        self.assertEqual(policy["recorded_idle_snapshot_reason"], "all_expected_workload_runs_complete")
        self.assertEqual(policy["recorded_idle_snapshot_visibility"], "expected_nopresentation")
        self.assertEqual(policy["foreground_visibility_gate"], "incomplete")
        self.assertEqual(stale_occluded.presented, 40)

    def test_parser_accepts_two_second_interval_and_bounds_duration(self) -> None:
        parser = module.build_parser()
        args = parser.parse_args([
            "--player-pid", "93368", "--metrics-path", "/tmp/metal.json",
            "--session", "/tmp/session.json", "--activity-report", "/tmp/workloads.json",
            "--output", "/tmp/observer.json",
            "--duration", "900", "--interval", "2",
        ])
        module.validate_arguments(args, parser)
        self.assertEqual(args.duration, 900)
        self.assertEqual(args.interval, 2.0)
        self.assertEqual(args.activity_report, Path("/tmp/workloads.json"))
        observer = module.MetalPlayerObserver(args)
        observer.request_stop(module.signal.SIGTERM, None)
        self.assertTrue(observer.stop_requested)
        self.assertEqual(observer.stop_signal, module.signal.SIGTERM)
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                parser.parse_args([
                    "--player-pid", "93368", "--metrics-path", "/tmp/metal.json",
                    "--output", "/tmp/observer.json", "--duration", "3601",
                ])


if __name__ == "__main__":
    unittest.main()
