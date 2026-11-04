#!/usr/bin/env python3
"""Offline tests for the performance workload runner contract."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "run-performance-workloads.py"
spec = importlib.util.spec_from_file_location("performance_workloads", SCRIPT)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)


class PerformanceWorkloadRunnerTests(unittest.TestCase):
    @staticmethod
    def _result(argv: tuple[str, ...], stdout: str = "", returncode: int = 0,
                stderr: str = "") -> object:
        return module.CommandResult(
            argv, returncode, stdout, stderr, "2026-01-01T00:00:00Z",
            "2026-01-01T00:00:01Z",
        )

    @staticmethod
    def _session_fixture(
        root: Path,
        device_id: str,
        epoch: str,
    ) -> module.SessionIdentity:
        session_file = (
            root / "Runtime" / "instances" / device_id.upper()
            / "runtime" / "session.json"
        )
        session_file.parent.mkdir(parents=True)
        session_file.write_text("{}\n", encoding="utf-8")
        return module.SessionIdentity(
            session_file=session_file,
            adb_path=root / "sdk" / "platform-tools" / "adb",
            sdk_root=None,
            adb_server_port=5047,
            adb_serial="emulator-5554",
            device_id=device_id,
            session_id="fixture-session",
            epoch=epoch,
            process_id=1234,
            avd_name="fixture_avd",
            process_executable_path=None,
        )

    @staticmethod
    def _write_status(
        root: Path,
        device_id: str,
        *,
        runtime_epoch: str,
        frame_fps: float = 60.0,
        status_id: str | None = None,
    ) -> Path:
        path = root / "Instances" / device_id.lower() / "status.json"
        path.parent.mkdir(parents=True)
        path.write_text(
            json.dumps({
                "id": status_id or device_id,
                "phase": "running",
                "runtimeEpoch": runtime_epoch,
                "frameFPS": frame_fps,
                "updatedAt": "2026-10-31T00:00:00Z",
            }) + "\n",
            encoding="utf-8",
        )
        return path.resolve()

    def test_host_player_status_uses_selected_session_store_for_same_uuid(self) -> None:
        device_id = "d53b5e9d-2953-4c9f-aab0-2b74824b9e73"
        epoch = "43f9fcb3-4544-408f-b46b-0fe9a064d9c2"
        with tempfile.TemporaryDirectory() as temporary:
            selected_root = Path(temporary) / "selected-store"
            other_root = Path(temporary) / "other-store"
            session = self._session_fixture(selected_root, device_id, epoch)
            self._write_status(
                other_root, device_id, runtime_epoch=epoch, frame_fps=240.0,
            )
            selected_status = self._write_status(
                selected_root, device_id, runtime_epoch=epoch, frame_fps=59.5,
            )

            observed = module.host_player_status(session)

        self.assertTrue(observed["available"])
        self.assertEqual(observed["fps"], 59.5)
        self.assertEqual(observed["path"], str(selected_status))
        self.assertNotEqual(observed["fps"], 240.0)

    def test_host_player_status_rejects_stale_cross_epoch_before_fps(self) -> None:
        device_id = "d53b5e9d-2953-4c9f-aab0-2b74824b9e73"
        epoch = "43f9fcb3-4544-408f-b46b-0fe9a064d9c2"
        stale_epoch = "53f9fcb3-4544-408f-b46b-0fe9a064d9c2"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "selected-store"
            session = self._session_fixture(root, device_id, epoch)
            self._write_status(
                root, device_id, runtime_epoch=stale_epoch, frame_fps=240.0,
            )

            observed = module.host_player_status(session)

        self.assertFalse(observed["available"])
        self.assertIsNone(observed["fps"])
        self.assertEqual(observed["reason"], "status runtime epoch mismatch")
        self.assertEqual(observed["runtime_epoch"], stale_epoch)

    def test_host_player_status_uses_canonical_runtime_topology(self) -> None:
        device_id = "d53b5e9d-2953-4c9f-aab0-2b74824b9e73"
        epoch = "43f9fcb3-4544-408f-b46b-0fe9a064d9c2"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "normal-store"
            session = self._session_fixture(root, device_id, epoch)
            status = self._write_status(root, device_id, runtime_epoch=epoch)

            observed = module.host_player_status(session)

        self.assertEqual(observed["path"], str(status))
        self.assertTrue(observed["available"])
        self.assertEqual(observed["runtime_epoch"], epoch)

    def test_host_player_status_rejects_noncanonical_session_without_fallback(self) -> None:
        device_id = "d53b5e9d-2953-4c9f-aab0-2b74824b9e73"
        epoch = "43f9fcb3-4544-408f-b46b-0fe9a064d9c2"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            session_file = root / "session.json"
            session_file.write_text("{}\n", encoding="utf-8")
            session = module.SessionIdentity(
                session_file=session_file,
                adb_path=root / "adb",
                sdk_root=None,
                adb_server_port=5047,
                adb_serial="emulator-5554",
                device_id=device_id,
                session_id="fixture-session",
                epoch=epoch,
                process_id=1234,
                avd_name="fixture_avd",
                process_executable_path=None,
            )
            fallback = (
                Path.home() / "Library/Application Support/MeoMeoPlayer/Instances"
                / device_id / "status.json"
            )
            observed = module.host_player_status(session)

        self.assertFalse(observed["available"])
        self.assertIsNone(observed["path"])
        self.assertIn("canonical MeoMeoPlayer runtime topology", observed["reason"])
        self.assertNotEqual(observed.get("path"), str(fallback))

    def test_nonroot_provider_preflight_selects_provider(self) -> None:
        class FakeClient:
            def __init__(self) -> None:
                self.calls: list[tuple[str, ...]] = []

            def run(self, argv: tuple[str, ...], **kwargs: object) -> object:
                self.calls.append(argv)
                return PerformanceWorkloadRunnerTests._result(
                    argv,
                    "Row: 0 capable=1, package=dev.meomeoplayer.performanceprobe, "
                    "uid=2000, schema=meomeoplayer.performance-probe-provider.v1\n",
                )

        client = FakeClient()
        reader, receipt = module.select_private_reader(client, 2000, module.CommandCapture())
        self.assertEqual(reader, module.PRIVATE_READER_PROVIDER)
        self.assertEqual(receipt["preflight"], "passed")
        self.assertEqual(client.calls, [
            ("shell", "content", "query", "--uri", module.PROBE_CAPABILITY_URI),
        ])

    def test_nonroot_provider_failure_falls_back_to_legacy_run_as(self) -> None:
        class FakeClient:
            def __init__(self) -> None:
                self.calls: list[tuple[str, ...]] = []

            def run(self, argv: tuple[str, ...], **kwargs: object) -> object:
                self.calls.append(argv)
                if argv[1] == "content":
                    return PerformanceWorkloadRunnerTests._result(argv, "Permission Denial\n", 1)
                return PerformanceWorkloadRunnerTests._result(argv, "uid=10000(u0_a123) gid=10000(u0_a123)\n")

        client = FakeClient()
        reader, receipt = module.select_private_reader(client, 2000, module.CommandCapture())
        self.assertEqual(reader, module.PRIVATE_READER_RUN_AS)
        self.assertEqual(receipt["preflight"], "passed_legacy_run_as")
        self.assertEqual(len(client.calls), 2)
        self.assertEqual(client.calls[1][:3], ("exec-out", "run-as", module.PROBE_PACKAGE))

    def test_nondebuggable_run_as_stdout_failure_is_rejected_before_polling(self) -> None:
        class FakeClient:
            def __init__(self) -> None:
                self.calls: list[tuple[str, ...]] = []

            def run(self, argv: tuple[str, ...], **kwargs: object) -> object:
                self.calls.append(argv)
                if argv[1] == "content":
                    return PerformanceWorkloadRunnerTests._result(argv, "Unknown URI\n", 1)
                return PerformanceWorkloadRunnerTests._result(
                    argv, "run-as: package not debuggable\n", 0,
                )

        client = FakeClient()
        with self.assertRaisesRegex(module.RunnerError, "preflight before workload"):
            module.select_private_reader(client, 2000, module.CommandCapture())
        self.assertEqual(len(client.calls), 2)
        self.assertNotIn("files/results-", " ".join(" ".join(call) for call in client.calls))

    def test_provider_file_reader_uses_only_allowlisted_content_uri(self) -> None:
        class FakeClient:
            def __init__(self) -> None:
                self.argv: tuple[str, ...] | None = None

            def run(self, argv: tuple[str, ...], **kwargs: object) -> object:
                self.argv = argv
                return PerformanceWorkloadRunnerTests._result(argv, "{}\n")

        client = FakeClient()
        result = module.read_private_file(
            client, "files/results-gpu-1.json", capture=module.CommandCapture(),
            private_reader=module.PRIVATE_READER_PROVIDER, label="read result",
        )
        self.assertEqual(result.stdout, "{}\n")
        self.assertEqual(client.argv, (
            "shell", "content", "read", "--uri",
            "content://dev.meomeoplayer.performanceprobe.results/files/results-gpu-1.json",
        ))

    def test_explicit_player_bundle_is_absolute_app_and_exact_executable(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / "Disposable Player.app"
            executable = bundle / "Contents" / "MacOS" / "MeoMeoPlayer"
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"fixture executable")
            executable.chmod(0o755)

            selected_bundle, selected_executable = module.player_paths(
                SimpleNamespace(device_id="ignored"), bundle
            )
            self.assertEqual(selected_bundle, bundle.resolve())
            self.assertEqual(selected_executable, executable.resolve())

            with self.assertRaisesRegex(module.RunnerError, "absolute path"):
                module.player_paths(SimpleNamespace(device_id="ignored"), Path("relative.app"))
            with self.assertRaisesRegex(module.RunnerError, "does not exist"):
                module.player_paths(SimpleNamespace(device_id="ignored"), root / "missing.app")
            with self.assertRaisesRegex(module.RunnerError, r"\.app bundle"):
                module.player_paths(SimpleNamespace(device_id="ignored"), root / "not-an-app")

    def test_explicit_player_bundle_rejects_missing_or_escaped_executable(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            missing = root / "Missing.app"
            (missing / "Contents" / "MacOS").mkdir(parents=True)
            with self.assertRaisesRegex(module.RunnerError, "path mismatch"):
                module.player_paths(SimpleNamespace(device_id="ignored"), missing)

            escaped = root / "Escaped.app"
            target = root / "outside-player"
            target.write_bytes(b"outside executable")
            target.chmod(0o755)
            executable = escaped / "Contents" / "MacOS" / "MeoMeoPlayer"
            executable.parent.mkdir(parents=True)
            executable.symlink_to(target)
            with self.assertRaisesRegex(module.RunnerError, "resolves outside"):
                module.player_paths(SimpleNamespace(device_id="ignored"), escaped)

    def test_player_bundle_cli_is_recorded_without_changing_default(self) -> None:
        parser = module.build_parser()
        default = parser.parse_args(["--self-test"])
        self.assertIsNone(default.player_bundle)
        explicit = "/tmp/disposable-final/MeoMeo Android Device.app"
        args = parser.parse_args(["--player-bundle", explicit, "--self-test"])
        self.assertEqual(str(args.player_bundle), explicit)
        plan = module.make_plan(args)
        self.assertEqual(plan["player_bundle"], explicit)
        self.assertEqual(plan["requested"]["player_bundle"], explicit)

    def test_require_player_flag_is_explicit_and_in_plan(self) -> None:
        parser = module.build_parser()
        default_args = parser.parse_args(["--self-test"])
        self.assertFalse(default_args.require_player)
        args = parser.parse_args(["--require-player", "--self-test"])
        self.assertTrue(args.require_player)
        self.assertTrue(module.make_plan(args)["requested"]["require_player"])

    def test_player_process_identity_requires_exact_path_pid_start_and_hash(self) -> None:
        executable = module.Path(
            "/Users/test/Library/Application Support/MeoMeoPlayer/Instances/"
            "d53b5e9d-2953-4c9f-aab0-2b74824b9e73/MeoMeo Android Device.app/"
            "Contents/MacOS/MeoMeoPlayer"
        )
        rows = module.parse_player_process_rows(
            " 93368 1 Mon Oct 19 16:01:31 2026 " + str(executable) + "\n"
            " 93369 1 Mon Oct 19 16:01:31 2026 " + str(executable) + "-replacement\n",
            executable,
        )
        self.assertEqual(len(rows), 1)
        identity = module.dataclasses.replace(rows[0], executable_sha256="a" * 64)
        self.assertTrue(identity.matches(module.dataclasses.replace(identity, observed_at_utc="later")))
        self.assertFalse(identity.matches(module.dataclasses.replace(identity, pid=93369)))
        self.assertFalse(identity.matches(module.dataclasses.replace(identity, start_time="Mon Oct 19 16:02:31 2026")))
        self.assertFalse(identity.matches(module.dataclasses.replace(identity, executable_sha256="b" * 64)))

    def test_discover_player_ignores_non_utf8_unrelated_ps_row(self) -> None:
        executable = Path(
            "/Users/test/Library/Application Support/MeoMeoPlayer/Instances/"
            "d53b5e9d-2953-4c9f-aab0-2b74824b9e73/MeoMeo Android Device.app/"
            "Contents/MacOS/MeoMeoPlayer"
        )
        bundle = executable.parent.parent.parent
        session = module.SessionIdentity(
            session_file=Path("/tmp/session.json"), adb_path=Path("/tmp/adb"),
            sdk_root=None, adb_server_port=5047, adb_serial="emulator-5554",
            device_id="D53B5E9D-2953-4C9F-AAB0-2B74824B9E73", session_id="session",
            epoch="43F9FCB3-4544-408F-B46B-0FE9A064D9C2", process_id=1234,
            avd_name="orbit_test", process_executable_path=None,
        )
        selected = (
            b" 93368 1 Mon Oct 19 16:01:31 2026 "
            + str(executable).encode("utf-8") + b"\n"
        )
        unrelated = b" 93369 1 Mon Oct 19 16:01:31 2026 /usr/bin/other-\xff\n"
        with mock.patch.object(module, "player_paths", return_value=(bundle, executable)), \
             mock.patch.object(module.subprocess, "run", return_value=SimpleNamespace(
                 returncode=0, stdout=selected + unrelated, stderr=b""
             )), \
             mock.patch.object(module.os, "kill"):
            identity = module.discover_player(session, include_hash=False)
        self.assertEqual(identity.pid, 93368)
        self.assertEqual(identity.executable_path, executable)

    def test_selected_non_utf8_ps_row_fails_closed_and_path_mismatch_is_rejected(self) -> None:
        executable = Path(
            "/Users/test/Library/Application Support/MeoMeoPlayer/Instances/"
            "d53b5e9d-2953-4c9f-aab0-2b74824b9e73/MeoMeo Android Device.app/"
            "Contents/MacOS/MeoMeoPlayer"
        )
        selected_invalid = (
            b" 93368 1 Mon Oct 19 16:01:31 2026 "
            + str(executable).encode("utf-8") + b" --invalid-\xff\n"
        )
        with self.assertRaisesRegex(module.RunnerError, "not valid UTF-8"):
            module.parse_player_process_payload(selected_invalid, executable)

        replacement = (
            b" 93368 1 Mon Oct 19 16:01:31 2026 "
            + str(executable).encode("utf-8") + b"-replacement\n"
        )
        self.assertEqual(module.parse_player_process_payload(replacement, executable), [])

    def test_recorded_process_ps_decode_failure_becomes_runner_error(self) -> None:
        with mock.patch.object(module.subprocess, "run", return_value=SimpleNamespace(
            returncode=0, stdout=b"/usr/bin/qemu-\xff\n", stderr=b""
        )):
            with self.assertRaisesRegex(module.RunnerError, "not valid UTF-8"):
                module.host_process_command(1234)

    def test_parser_accepts_root_receipt_alias_and_async_matrix(self) -> None:
        args = module.build_parser().parse_args([
            "--apk", "/tmp/probe.apk",
            "--installed-probe-receipt", "/tmp/probe-install-receipt.json",
            "--duration", "30", "--warmup", "5", "--repeats", "1",
            "--modes", "scroll,gpu", "--gpu-iterations", "0,32",
            "--async-gpu",
        ])
        module.validate_arguments(args, module.build_parser())
        specs = module.workload_specs(args)
        self.assertEqual(len(specs), 5)
        self.assertEqual(
            [(row["mode"], row["worker_mode"], row["iterations"], row["finish_each_frame"]) for row in specs],
            [
                ("scroll", "scroll", 0, True),
                ("gpu", "gpu", 0, True),
                ("gpu", "gpu", 32, True),
                ("gpu-async", "gpu", 0, False),
                ("gpu-async", "gpu", 32, False),
            ],
        )

    def test_parser_can_request_exact_depth_and_async_only_matrix(self) -> None:
        args = module.build_parser().parse_args([
            "--apk", "/tmp/probe.apk", "--duration", "30", "--warmup", "5",
            "--repeats", "1", "--modes", "gpu", "--gpu-iterations", "0,512",
            "--gpu-depth-size", "0", "--async-gpu", "--async-only",
        ])
        module.validate_arguments(args, module.build_parser())
        self.assertEqual(args.gpu_depth_size, 0)
        self.assertEqual(
            [(row["mode"], row["iterations"], row["finish_each_frame"]) for row in module.workload_specs(args)],
            [("gpu-async", 0, False), ("gpu-async", 512, False)],
        )

    def test_target_fps_is_optional_and_bounded_to_guest_gpu_specs(self) -> None:
        parser = module.build_parser()
        default = parser.parse_args(["--self-test"])
        self.assertIsNone(default.target_fps)
        args = parser.parse_args([
            "--apk", "/tmp/probe.apk", "--modes", "gpu", "--gpu-iterations", "32",
            "--repeats", "1", "--target-fps", "240",
        ])
        module.validate_arguments(args, parser)
        specs = module.workload_specs(args)
        self.assertEqual(len(specs), 1)
        self.assertEqual(specs[0]["target_fps"], 240)
        self.assertIsNone(specs[0]["target_fps_strategy"])
        self.assertEqual(module.parse_target_fps("30"), 30)
        self.assertEqual(module.parse_target_fps("240"), 240)
        with self.assertRaises(module.argparse.ArgumentTypeError):
            module.parse_target_fps("29")
        with self.assertRaises(module.argparse.ArgumentTypeError):
            module.parse_target_fps("241")

    def test_explicit_target_fps_strategy_validates_bounded_first_swap_trace(self) -> None:
        parser = module.build_parser()
        args = parser.parse_args([
            "--modes", "gpu", "--gpu-iterations", "32", "--repeats", "1",
            "--target-fps", "240", "--target-fps-strategy", "reapply-after-first-swap",
        ])
        module.validate_arguments(args, parser)
        specs = module.workload_specs(args)
        self.assertEqual(specs[0]["target_fps_strategy"], "reapply-after-first-swap")
        self.assertEqual(
            module.parse_target_fps_strategy("INITIAL"), "initial"
        )
        with self.assertRaises(module.argparse.ArgumentTypeError):
            module.parse_target_fps_strategy("every-frame")

        events = [
            {"kind": "surface_changed", "timestamp_nano": 1, "strategy": "reapply-after-first-swap", "trigger": "surface", "mode_hz": 240.0, "display_api_hz": 240.0},
            {"kind": "set_frame_rate_attempt", "timestamp_nano": 2, "attempt": 1,
             "strategy": "reapply-after-first-swap", "trigger": "initial", "requested_fps": 240,
             "mode_hz": 240.0, "display_api_hz": 240.0},
            {"kind": "draw_entry", "timestamp_nano": 3, "ordinal": 1,
             "strategy": "reapply-after-first-swap", "trigger": "draw-entry", "mode_hz": 240.0, "display_api_hz": 240.0},
            {"kind": "draw_entry", "timestamp_nano": 4, "ordinal": 2,
             "strategy": "reapply-after-first-swap", "trigger": "draw-entry", "mode_hz": 240.0, "display_api_hz": 240.0},
            {"kind": "reapply_post", "timestamp_nano": 5,
             "strategy": "reapply-after-first-swap", "trigger": "first-swap", "outcome": "scheduled", "mode_hz": 240.0, "display_api_hz": 240.0},
            {"kind": "set_frame_rate_attempt", "timestamp_nano": 6, "attempt": 2,
             "strategy": "reapply-after-first-swap", "trigger": "first-swap", "requested_fps": 240,
             "mode_hz": 240.0, "display_api_hz": 240.0},
            {"kind": "display_changed", "timestamp_nano": 7,
             "strategy": "reapply-after-first-swap", "trigger": "display-change",
             "mode_hz": 240.0, "display_api_hz": 60.0},
            {"kind": "reapply_post", "timestamp_nano": 8,
             "strategy": "reapply-after-first-swap", "trigger": "display-change",
             "outcome": "scheduled", "mode_hz": 240.0, "display_api_hz": 60.0},
            {"kind": "set_frame_rate_attempt", "timestamp_nano": 9, "attempt": 3,
             "strategy": "reapply-after-first-swap", "trigger": "display-change", "requested_fps": 240,
             "mode_hz": 240.0, "display_api_hz": 60.0},
            {"kind": "display_changed", "timestamp_nano": 10,
             "strategy": "reapply-after-first-swap", "trigger": "display-change",
             "mode_hz": 240.0, "display_api_hz": 60.0},
            {"kind": "reapply_post", "timestamp_nano": 11,
             "strategy": "reapply-after-first-swap", "trigger": "display-change",
             "outcome": "coalesced", "mode_hz": 240.0, "display_api_hz": 60.0},
            {"kind": "display_changed", "timestamp_nano": 12,
             "strategy": "reapply-after-first-swap", "trigger": "display-change",
             "mode_hz": 240.0, "display_api_hz": 60.0},
            {"kind": "reapply_post", "timestamp_nano": 13,
             "strategy": "reapply-after-first-swap", "trigger": "display-change",
             "outcome": "budget_exhausted", "mode_hz": 240.0, "display_api_hz": 60.0},
        ]
        payload = {
            "schema_version": 1, "status": "complete", "run_id": "gpu-32-1-strategy",
            "mode": "gpu", "iterations": 32, "finish_each_frame": True,
            "requested_warmup_ms": 5000, "requested_duration_ms": 30000,
            "actual_elapsed_ms": 35000, "surface": {"width": 1600, "height": 900},
            "egl_config": {
                "red_size": 8, "green_size": 8, "blue_size": 8, "alpha_size": 8,
                "depth_size": 0, "samples": 0, "sample_buffers": 0,
            },
            "gl": {"renderer": "test-renderer"},
            "counts": {"draw_completion_measured": 1},
            "frame_rate_request": {
                "target_provided": True, "requested_fps": 240,
                "status": "requested", "setFrameRate_called": True,
            },
            "display_modes": {
                "supported": [{"id": 1, "width": 1600, "height": 900, "refreshRate": 240.0}],
                "active": {"id": 1, "width": 1600, "height": 900, "refreshRate": 240.0},
                "getRefreshRate": 240.0,
            },
            "draw_entry": {
                "measured_count": 2,
                "measured_window": {"scheduled_wall_ns": 30000000000},
                "scope": "GLSurfaceView.Renderer.onDrawFrame entry timestamps; not SurfaceFlinger present",
            },
            "frame_rate_diagnostic": {
                "strategy": "reapply-after-first-swap", "strategy_requested": True,
                "setFrameRate_attempt_count": 3, "reapply_post_count": 1,
                "display_change_reapply_enabled": True,
                "display_change_reapply_budget": 4,
                "display_change_reapply_post_count": 1,
                "display_change_reapply_coalesced_count": 1,
                "display_change_reapply_budget_exhausted_count": 1,
                "display_change_reapply_stale_callback_count": 0,
                "event_count": len(events), "event_dropped": 0, "events": events,
            },
            "scope": {
                "frame_metrics": "Window FrameMetrics callback metrics",
                "frame_metrics_is_present_measurement": False,
                "choreographer_intervals": "Callback cadence only; not presented proof",
            },
            "files": {
                "private_app_files_only": True,
                "raw_samples_json": "samples-gpu-32-1-strategy.json",
                "raw_samples_csv": "samples-gpu-32-1-strategy.csv",
            },
        }
        checked = module.validate_worker_result(payload, {
            "run_id": "gpu-32-1-strategy", "mode": "gpu", "worker_mode": "gpu",
            "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
            "finish_each_frame": True, "target_fps": 240,
            "target_fps_strategy": "reapply-after-first-swap",
        })
        self.assertEqual(checked["target_fps_strategy"], "reapply-after-first-swap")
        self.assertEqual(checked["frame_rate_diagnostic_event_count"], len(events))

        bounded_failure = dict(payload)
        bounded_failure["frame_rate_diagnostic"] = dict(payload["frame_rate_diagnostic"])
        bounded_failure["frame_rate_diagnostic"]["event_count"] = 129
        with self.assertRaisesRegex(module.RunnerError, "event bounds"):
            module.validate_worker_result(bounded_failure, {
                "run_id": "gpu-32-1-strategy", "mode": "gpu", "worker_mode": "gpu",
                "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
                "finish_each_frame": True, "target_fps": 240,
                "target_fps_strategy": "reapply-after-first-swap",
            })

        unknown_trigger = dict(payload)
        unknown_trigger["frame_rate_diagnostic"] = dict(payload["frame_rate_diagnostic"])
        unknown_trigger["frame_rate_diagnostic"]["events"] = list(events)
        unknown_trigger["frame_rate_diagnostic"]["events"][0] = dict(events[0], trigger="unbounded")
        with self.assertRaisesRegex(module.RunnerError, "trigger is missing or unknown"):
            module.validate_worker_result(unknown_trigger, {
                "run_id": "gpu-32-1-strategy", "mode": "gpu", "worker_mode": "gpu",
                "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
                "finish_each_frame": True, "target_fps": 240,
                "target_fps_strategy": "reapply-after-first-swap",
            })

        missing_policy = dict(payload)
        missing_policy["frame_rate_diagnostic"] = dict(payload["frame_rate_diagnostic"])
        missing_policy["frame_rate_diagnostic"].pop("display_change_reapply_budget")
        with self.assertRaisesRegex(module.RunnerError, "policy telemetry"):
            module.validate_worker_result(missing_policy, {
                "run_id": "gpu-32-1-strategy", "mode": "gpu", "worker_mode": "gpu",
                "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
                "finish_each_frame": True, "target_fps": 240,
                "target_fps_strategy": "reapply-after-first-swap",
            })

    def test_target_fps_result_requires_additive_display_and_draw_entry_telemetry(self) -> None:
        payload = {
            "schema_version": 1, "status": "complete", "run_id": "gpu-32-1-target",
            "mode": "gpu", "iterations": 32, "finish_each_frame": True,
            "requested_warmup_ms": 5000, "requested_duration_ms": 30000,
            "actual_elapsed_ms": 35000, "surface": {"width": 1600, "height": 900},
            "egl_config": {
                "red_size": 8, "green_size": 8, "blue_size": 8, "alpha_size": 8,
                "depth_size": 0, "samples": 0, "sample_buffers": 0,
            },
            "gl": {"renderer": "test-renderer"},
            "counts": {"draw_completion_measured": 1, "draw_entry_measured": 2},
            "frame_rate_request": {
                "target_provided": True, "requested_fps": 240,
                "status": "requested", "setFrameRate_called": True,
            },
            "display_modes": {
                "supported": [{"id": 1, "width": 1600, "height": 900, "refreshRate": 240.0}],
                "active": {"id": 1, "width": 1600, "height": 900, "refreshRate": 240.0},
                "getRefreshRate": 240.0,
            },
            "draw_entry": {
                "measured_count": 2,
                "measured_window": {"scheduled_wall_ns": 30000000000},
                "scope": "GLSurfaceView.Renderer.onDrawFrame entry timestamps; not SurfaceFlinger present",
            },
            "scope": {
                "frame_metrics": "Window FrameMetrics callback metrics",
                "frame_metrics_is_present_measurement": False,
                "choreographer_intervals": "Callback cadence only; not presented proof",
            },
            "files": {
                "private_app_files_only": True,
                "raw_samples_json": "samples-gpu-32-1-target.json",
                "raw_samples_csv": "samples-gpu-32-1-target.csv",
            },
        }
        checked = module.validate_worker_result(payload, {
            "run_id": "gpu-32-1-target", "mode": "gpu", "worker_mode": "gpu",
            "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
            "finish_each_frame": True, "target_fps": 240,
        })
        self.assertEqual(checked["target_fps"], 240)
        self.assertEqual(checked["draw_entry_count"], 2)
        missing = dict(payload)
        missing.pop("draw_entry")
        with self.assertRaises(module.RunnerError):
            module.validate_worker_result(missing, {
                "run_id": "gpu-32-1-target", "mode": "gpu", "worker_mode": "gpu",
                "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
                "finish_each_frame": True, "target_fps": 240,
            })

    def test_gpu_contract_uses_draw_completion_when_frame_metrics_are_zero(self) -> None:
        payload = {
            "schema_version": 1, "status": "complete", "run_id": "gpu-32-1-test",
            "mode": "gpu", "iterations": 32, "finish_each_frame": True,
            "requested_warmup_ms": 5000,
            "requested_duration_ms": 30000, "actual_elapsed_ms": 35000,
            "surface": {"width": 1600, "height": 900},
            "egl_config": {
                "red_size": 8, "green_size": 8, "blue_size": 8, "alpha_size": 8,
                "depth_size": 0, "samples": 0, "sample_buffers": 0,
            },
            "gl": {"renderer": "test-renderer"},
            "counts": {"frame_metrics_measured": 0, "draw_completion_measured": 4},
            "scope": {
                "frame_metrics": "Window FrameMetrics callback metrics",
                "frame_metrics_is_present_measurement": False,
                "choreographer_intervals": "Callback cadence only; not presented proof",
            },
            "files": {
                "private_app_files_only": True,
                "raw_samples_json": "samples-gpu-32-1-test.json",
                "raw_samples_csv": "samples-gpu-32-1-test.csv",
            },
        }
        checked = module.validate_worker_result(payload, {
            "run_id": "gpu-32-1-test", "mode": "gpu", "worker_mode": "gpu",
            "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
            "finish_each_frame": True,
        })
        self.assertEqual(checked["frame_count_field"], "draw_completion_measured")

    def test_async_gpu_contract_uses_draw_submission(self) -> None:
        payload = {
            "schema_version": 1, "status": "complete", "run_id": "gpu-async-32-1-test",
            "mode": "gpu", "iterations": 32, "finish_each_frame": False,
            "requested_warmup_ms": 5000, "requested_duration_ms": 30000,
            "actual_elapsed_ms": 35000, "surface": {"width": 1600, "height": 900},
            "egl_config": {
                "red_size": 8, "green_size": 8, "blue_size": 8, "alpha_size": 8,
                "depth_size": 0, "samples": 0, "sample_buffers": 0,
            },
            "gl": {"renderer": "test-renderer"},
            "counts": {"frame_metrics_measured": 0, "draw_submission_measured": 7},
            "scope": {
                "frame_metrics": "Window FrameMetrics callback metrics",
                "frame_metrics_is_present_measurement": False,
                "choreographer_intervals": "Callback cadence only; not presented proof",
            },
            "files": {
                "private_app_files_only": True,
                "raw_samples_json": "samples-gpu-async-32-1-test.json",
                "raw_samples_csv": "samples-gpu-async-32-1-test.csv",
            },
        }
        checked = module.validate_worker_result(payload, {
            "run_id": "gpu-async-32-1-test", "mode": "gpu-async",
            "worker_mode": "gpu", "iterations": 32, "duration_ms": 30000,
            "warmup_ms": 5000, "finish_each_frame": False,
        })
        self.assertEqual(checked["frame_count_field"], "draw_submission_measured")

    def test_gpu_contract_rejects_unsupported_depth_configuration(self) -> None:
        payload = {
            "schema_version": 1, "status": "complete", "run_id": "gpu-0-1-test",
            "mode": "gpu", "iterations": 0, "finish_each_frame": True,
            "requested_warmup_ms": 5000,
            "requested_duration_ms": 30000, "actual_elapsed_ms": 35000,
            "surface": {"width": 1600, "height": 900},
            "egl_config": {
                "red_size": 8, "green_size": 8, "blue_size": 8, "alpha_size": 8,
                "depth_size": 24, "samples": 0, "sample_buffers": 0,
            },
            "gl": {"renderer": "test-renderer"},
            "counts": {"draw_completion_measured": 1},
            "scope": {
                "frame_metrics": "Window FrameMetrics callback metrics",
                "frame_metrics_is_present_measurement": False,
                "choreographer_intervals": "Callback cadence only; not presented proof",
            },
            "files": {
                "private_app_files_only": True,
                "raw_samples_json": "samples-gpu-0-1-test.json",
                "raw_samples_csv": "samples-gpu-0-1-test.csv",
            },
        }
        with self.assertRaises(module.RunnerError):
            module.validate_worker_result(payload, {
                "run_id": "gpu-0-1-test", "mode": "gpu", "worker_mode": "gpu",
                "iterations": 0, "duration_ms": 30000, "warmup_ms": 5000,
                "finish_each_frame": True, "gpu_depth_size": 0,
            })

    def test_perfetto_config_is_bounded_and_app_scoped(self) -> None:
        config = module.perfetto_config(30)
        self.assertIn("size_kb: 16384", config)
        self.assertIn("android.surfaceflinger.frametimeline", config)
        self.assertIn('atrace_apps: "dev.meomeoplayer.performanceprobe"', config)
        with self.assertRaises(module.RunnerError):
            module.perfetto_config(61)


if __name__ == "__main__":
    unittest.main()

