#!/usr/bin/env python3
"""Synthetic, no-ADB tests for the managed root/store acceptance contract."""

from __future__ import annotations

from contextlib import redirect_stdout
import importlib.util
import io
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "check-managed-root-store.py"
spec = importlib.util.spec_from_file_location("managed_root_store_acceptance", SCRIPT)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)


class ManagedRootAcceptanceParserTests(unittest.TestCase):
    @staticmethod
    def _fake_acceptance(*, observe_store_launch: bool) -> object:
        args = SimpleNamespace(
            adb="/bin/false",
            serial="synthetic-managed-guest",
            adb_server_port=55_555,
            command_timeout=1.0,
            allow_adb_root=False,
            observe_store_launch=observe_store_launch,
            root_probe_apk=None,
            probe_timeout=0.1,
        )

        class FakeAcceptance(module.LiveAcceptance):
            def __init__(self, fake_args: object) -> None:
                super().__init__(fake_args)
                self._broker = module.BrokerStatus(
                    daemon="meomeorootd",
                    enabled=True,
                    root_only=True,
                    root_visible=True,
                    granted_uids=(),
                )

            def read_boot_id(self) -> str:
                return "01234567-89ab-cdef-0123-456789abcdef"

            def read_adb_uid(self) -> int:
                return 0

            def read_broker(self) -> module.BrokerStatus:
                return self._broker

            def ensure_adb_root(self) -> None:
                return None

            def package_inventory(self) -> dict[str, dict[str, object]]:
                packages = {
                    module.ROOT_PROBE_PACKAGE: 10123,
                    "com.android.vending": 10120,
                    "com.google.android.gms": 10121,
                    "com.google.android.gsf": 10122,
                }
                return {
                    package: {
                        "package": package,
                        "uid": uid,
                        "uids": [uid],
                        "ambiguous_uid": False,
                        "raw": [],
                    }
                    for package, uid in packages.items()
                }

            def install_probe_if_requested(self, packages: dict[str, dict[str, object]]) -> dict[str, object]:
                return {"performed": False, "preexisting": True, "path": None}

            def resolve_probe_uid(self) -> tuple[int, list[str]]:
                self.probe_uid = 10123
                return self.probe_uid, [module.ROOT_PROBE_PACKAGE]

            def package_paths(self, package: str) -> list[str]:
                return [f"/data/app/{package}/base.apk"]

            def resolved_activity(self, package: str) -> str:
                return f"{package}/.MainActivity"

            def launch_store(self, activity: str | None) -> dict[str, object]:
                self.assert_store_activity(activity)
                return {
                    "status": "observed",
                    "launched": True,
                    "activity": activity,
                    "exit_code": 0,
                    "output": "Status: ok",
                    "boot_id": self.boot_id,
                }

            @staticmethod
            def assert_store_activity(activity: str | None) -> None:
                if activity != "com.android.vending/.MainActivity":
                    raise AssertionError(activity)

            def probe_once(self, label: str, *, expect_root: bool) -> dict[str, object]:
                return {
                    "label": label,
                    "nonce": f"{label}-synthetic",
                    "expected": "root" if expect_root else "denied",
                    "verified": True,
                    "boot_id": self.boot_id,
                }

            def rootctl(self, action: str, uid: int | None = None) -> module.BrokerStatus:
                if action == "grant":
                    self._broker = module.BrokerStatus("meomeorootd", True, True, True, (uid,))  # type: ignore[arg-type]
                elif action == "revoke":
                    self._broker = module.BrokerStatus("meomeorootd", True, True, True, ())
                elif action == "disable":
                    self._broker = module.BrokerStatus("meomeorootd", False, True, True, self._broker.granted_uids)
                elif action == "enable":
                    self._broker = module.BrokerStatus("meomeorootd", True, True, True, self._broker.granted_uids)
                return self._broker

            def cleanup(self, report: dict[str, object]) -> None:
                report["cleanup"] = {
                    "attempted": True,
                    "same_boot": True,
                    "restored": True,
                    "errors": [],
                }

        return FakeAcceptance(args)

    def test_live_report_keeps_not_requested_store_launch_shape(self) -> None:
        acceptance = self._fake_acceptance(observe_store_launch=False)
        report = acceptance.run()  # type: ignore[attr-defined]

        self.assertEqual(report["status"], "passed")
        inventory = report["store_inventory"]
        self.assertFalse(inventory["launch_requested"])
        self.assertEqual(inventory["launch"]["status"], "not_requested")
        self.assertFalse(inventory["launch"]["launched"])
        self.assertFalse(report["claims"]["store_launch_observed"])

    def test_live_report_keeps_observed_store_launch_shape(self) -> None:
        acceptance = self._fake_acceptance(observe_store_launch=True)
        report = acceptance.run()  # type: ignore[attr-defined]

        self.assertEqual(report["status"], "passed")
        inventory = report["store_inventory"]
        self.assertTrue(inventory["launch_requested"])
        self.assertEqual(inventory["launch"]["status"], "observed")
        self.assertTrue(inventory["launch"]["launched"])
        self.assertTrue(report["claims"]["store_launch_observed"])

    def test_probe_timeout_captures_filtered_diagnostics_before_cleanup(self) -> None:
        args = SimpleNamespace(
            adb="/synthetic/adb",
            serial="synthetic-managed-guest",
            adb_server_port=55_555,
            command_timeout=1.0,
            probe_timeout=1.0,
        )
        acceptance = module.LiveAcceptance(args)
        acceptance.probe_uid = 10_123
        acceptance.last_report = {"probe": {"stages": {}}, "session": {}}

        calls: list[tuple[str, ...]] = []

        class FakeADB:
            def shell(
                self,
                command: tuple[str, ...],
                *,
                check: bool = True,
                timeout: float | None = None,
                output_limit: int = module.MAX_COMMAND_OUTPUT_BYTES,
            ) -> module.CommandResult:
                del check, timeout, output_limit
                calls.append(command)
                if command[:2] == ("am", "start"):
                    return module.CommandResult(command, 0, "Starting: Intent { cmp=dev.meomeoplayer.rootprobe/.MainActivity }", "")
                if command[0] == "pidof":
                    return module.CommandResult(command, 0, "311\n" if command[1] == "meomeorootd" else "4242\n", "")
                if command[:2] == ("ps", "-T"):
                    return module.CommandResult(command, 0, "PID TID STAT WCHAN NAME\n4242 4242 S futex_wait_queue dev.meomeoplayer.rootprobe\n", "")
                if command[0] == "ps":
                    return module.CommandResult(command, 0, "USER PID PPID VSZ RSS WCHAN ADDR S NAME\nu0_a123 4242 1 0 0 0 0 S dev.meomeoplayer.rootprobe\n", "")
                if command[0] == "logcat":
                    return module.CommandResult(command, 0, "I/RootProbe: unrelated marker\n", "")
                return module.CommandResult(command, 0, "", "")

        acceptance.adb = FakeADB()  # type: ignore[assignment]
        acceptance.require_same_boot = lambda label: None  # type: ignore[method-assign]

        with patch.object(module.time, "monotonic", side_effect=(0.0, 0.0, 2.0)), patch.object(
            module.time, "sleep", return_value=None
        ):
            with self.assertRaises(module.AcceptanceError):
                acceptance.probe_once("before-grant", expect_root=False)

        diagnostics = acceptance.last_report["probe"]["timeout_diagnostics"]["before-grant"]
        self.assertEqual(diagnostics["launch"]["exit_code"], 0)
        self.assertIn("Starting: Intent", diagnostics["launch"]["stdout"])
        self.assertEqual(diagnostics["process"]["pids"], [4242])
        self.assertEqual(diagnostics["process"]["ps"][0]["exit_code"], 0)
        self.assertEqual(diagnostics["process"]["threads"][0]["exit_code"], 0)
        self.assertEqual(diagnostics["process"]["daemon"]["pids"], [311])
        self.assertEqual(diagnostics["process"]["process_table"]["exit_code"], 0)
        self.assertIn("root_probe", diagnostics["logcat"])
        self.assertIn("framework", diagnostics["logcat"])

        logcat_calls = [call for call in calls if call[0] == "logcat"]
        self.assertGreaterEqual(len(logcat_calls), 3)
        self.assertTrue(all("-t" not in call for call in logcat_calls))
        self.assertIn(("logcat", "-d", "-s", "RootProbe:V", "*:S"), logcat_calls)
        self.assertTrue(
            any(
                "AndroidRuntime:V" in call
                and "ActivityManager:V" in call
                and "ActivityTaskManager:V" in call
                for call in logcat_calls
            )
        )

    def test_broker_status_requires_the_custom_visible_root_contract(self) -> None:
        status = module.parse_broker_status(
            '{"daemon":"meomeorootd","enabled":true,"root_only":true,'
            '"root_visible":true,"granted_uids":[10123]}'
        )
        self.assertEqual(status.granted_uids, (10123,))
        self.assertTrue(status.enabled)

        for payload in (
            '{"daemon":"other","enabled":true,"root_only":true,"root_visible":true,"granted_uids":[]}',
            '{"daemon":"meomeorootd","enabled":true,"root_only":false,"root_visible":true,"granted_uids":[]}',
            '{"daemon":"meomeorootd","enabled":true,"root_only":true,"root_visible":false,"granted_uids":[]}',
            '{"daemon":"meomeorootd","enabled":true,"root_only":true,"root_visible":true,"granted_uids":[10123,10123]}',
        ):
            with self.assertRaises(module.AcceptanceError):
                module.parse_broker_status(payload)

    def test_package_inventory_marks_shared_or_conflicting_uids(self) -> None:
        inventory = module.parse_package_inventory(
            "\n".join(
                (
                    "package:dev.meomeoplayer.rootprobe uid:10123",
                    "package:com.google.android.gms uid:10120",
                    "package:com.google.android.gsf uid:10120",
                    "package:dev.meomeoplayer.rootprobe uid:10124",
                    "package:invalid-name uid:10125",
                )
            )
        )
        self.assertTrue(inventory[module.ROOT_PROBE_PACKAGE]["ambiguous_uid"])
        self.assertIsNone(inventory[module.ROOT_PROBE_PACKAGE]["uid"])
        self.assertEqual(inventory["com.google.android.gms"]["uid"], 10120)
        self.assertEqual(inventory["com.google.android.gsf"]["uid"], 10120)
        self.assertNotIn("invalid-name", inventory)

    def test_probe_marker_is_bound_to_nonce_package_and_uid(self) -> None:
        payload = (
            'I/RootProbe: ROOT_PROBE_RESULT '
            '{"nonce":"before-grant-abc","package":"dev.meomeoplayer.rootprobe",'
            '"pid":4321,"caller_uid":10123,"caller_context":"u:r:untrusted_app:s0",'
            '"caller_context_exit":0,'
            '"status":"denied","su_exit":125,"su_uid":null}\n'
            'I/RootProbe: ROOT_PROBE_RESULT '
            '{"nonce":"unrelated","package":"dev.meomeoplayer.rootprobe",'
            '"pid":4322,"caller_uid":10123,"caller_context":"u:r:untrusted_app:s0",'
            '"caller_context_exit":0,'
            '"status":"root","su_exit":0,"su_uid":0}\n'
        )
        result = module.parse_probe_results(payload, "before-grant-abc")
        self.assertEqual(len(result), 1)
        module.validate_probe_result(result[0], 10123, expect_root=False)
        with self.assertRaises(module.AcceptanceError):
            module.validate_probe_result(result[0], 10124, expect_root=False)

    def test_root_probe_result_requires_uid_zero_for_positive_stage(self) -> None:
        result = {
            "nonce": "after-grant-abc",
            "package": module.ROOT_PROBE_PACKAGE,
            "pid": 4321,
            "caller_uid": 10123,
            "caller_context": "u:r:untrusted_app:s0",
            "caller_context_exit": 0,
            "status": "root",
            "su_exit": 0,
            "su_uid": 0,
        }
        module.validate_probe_result(result, 10123, expect_root=True)
        result["su_uid"] = 10124
        with self.assertRaises(module.AcceptanceError):
            module.validate_probe_result(result, 10123, expect_root=True)

    def test_root_probe_result_requires_a_positive_pid(self) -> None:
        result = {
            "nonce": "pid-check",
            "package": module.ROOT_PROBE_PACKAGE,
            "pid": 0,
            "caller_uid": 10123,
            "caller_context": "u:r:untrusted_app:s0",
            "caller_context_exit": 0,
            "status": "denied",
            "su_exit": 125,
            "su_uid": None,
        }
        with self.assertRaises(module.AcceptanceError):
            module.validate_probe_result(result, 10123, expect_root=False)

    def test_pidof_parser_keeps_only_bounded_positive_pids(self) -> None:
        self.assertEqual(module.parse_pid_list("4321 4322\nnot-a-pid 0 -7"), {4321, 4322})

    def test_dry_run_is_side_effect_free_and_does_not_claim_store_acceptance(self) -> None:
        report = module.dry_run_report()
        self.assertEqual(report["mode"], "dry-run")
        self.assertEqual(report["status"], "not_run")
        self.assertFalse(report["claims"]["app_uid_root_after_grant"])
        self.assertFalse(report["claims"]["play_sign_in"])
        self.assertFalse(report["claims"]["play_downloads"])
        self.assertFalse(report["claims"]["play_integrity"])
        self.assertFalse(report["claims"]["play_service_acceptance"])
        self.assertFalse(report["store_inventory"]["launch_requested"])
        self.assertEqual(report["store_inventory"]["launch"]["status"], "not_requested")
        self.assertEqual(report["play_sign_in"]["status"], "not_run")
        self.assertEqual(report["play_downloads"]["status"], "not_run")
        self.assertEqual(report["play_integrity"]["status"], "not_run")
        self.assertEqual(report["play_service_acceptance"]["status"], "not_run")

    def test_cli_defaults_to_dry_run_without_invoking_adb(self) -> None:
        output = io.StringIO()
        with redirect_stdout(output):
            exit_code = module.main([])
        self.assertEqual(exit_code, 0)
        self.assertIn('"mode": "dry-run"', output.getvalue())
        self.assertIn('"status": "not_run"', output.getvalue())

    def test_store_launch_is_opt_in(self) -> None:
        parser = module.build_parser()
        self.assertFalse(parser.parse_args([]).observe_store_launch)
        self.assertTrue(parser.parse_args(["--observe-store-launch"]).observe_store_launch)

    def test_live_mode_requires_an_explicit_isolated_server_port(self) -> None:
        with self.assertRaises(SystemExit):
            module.main(["--live", "--adb", "/bin/false", "--serial", "emulator-5554"])


if __name__ == "__main__":
    unittest.main()
