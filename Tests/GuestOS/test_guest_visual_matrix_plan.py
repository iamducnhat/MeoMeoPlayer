from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/plan-guest-visual-matrix.py"


def load_module():
    spec = importlib.util.spec_from_file_location("plan_guest_visual_matrix", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class GuestVisualMatrixPlanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.module = load_module()
        cls.plan = cls.module.build_plan(ROOT)

    def test_plan_is_bound_to_current_b629_app_membership(self) -> None:
        self.assertEqual(self.plan["release"]["release_label"], "b629 / Home094 / Root058")
        self.assertEqual(self.plan["release"]["home"]["package"], "dev.meomeoplayer.home")
        self.assertEqual(self.plan["release"]["home"]["version_name"], "0.9.4")
        self.assertEqual(self.plan["release"]["root"]["package"], "dev.meomeoplayer.root")
        self.assertEqual(self.plan["release"]["root"]["version_name"], "0.5.8")
        encoded = json.dumps(self.plan)
        self.assertNotIn("/Users/", encoded)

    def test_small_pairwise_matrix_contains_required_stress_cases(self) -> None:
        cases = {case["id"]: case for case in self.plan["cases"]}
        self.assertEqual(
            set(cases),
            {
                "baseline-restored",
                "baseline-dark",
                "low-density",
                "high-density",
                "high-density-font2",
                "high-density-font2-dark-rtl",
                "portrait-known-abi-limitation",
            },
        )
        self.assertEqual(cases["baseline-restored"]["font_scale"], 1.0)
        self.assertEqual(cases["low-density"]["display"]["density_dpi"], 72)
        self.assertEqual(cases["high-density"]["display"]["density_dpi"], 640)
        self.assertEqual(
            cases["high-density"]["display"]["logical_height_dp"], 225.0
        )
        self.assertEqual(cases["high-density-font2"]["font_scale"], 2.0)
        self.assertTrue(cases["high-density-font2-dark-rtl"]["rtl"])
        self.assertEqual(
            cases["high-density-font2-dark-rtl"]["status"],
            "blocked_known_activation_limitation",
        )
        self.assertEqual(
            cases["portrait-known-abi-limitation"]["status"],
            "blocked_known_abi_limitation",
        )
        self.assertFalse(cases["high-density-font2-dark-rtl"]["surfaces"])
        self.assertFalse(cases["portrait-known-abi-limitation"]["surfaces"])

    def test_state_contract_is_restore_first_and_locale_preserving(self) -> None:
        contract = self.plan["state_contract"]
        self.assertTrue(contract["capture_before_first_case"])
        self.assertTrue(contract["restore_after_every_case"])
        self.assertTrue(contract["abort_on_restore_guard_failure"])
        self.assertIn("system_locales", contract["locale_policy"])
        commands = contract["commands"]
        self.assertIn("MEOMEOPLAYER_ADB_SERVER_PORT", commands["placeholders"])
        command_strings = list(commands["session_guards"])
        command_strings.extend(commands["state_capture"])
        command_strings.extend(commands["state_mutation"])
        command_strings.extend(commands["restore_command_templates"])
        command_strings.append(commands["screenshot"])
        command_strings.extend(commands["launch"].values())
        for command in command_strings:
            self.assertIn(" -P \"${MEOMEOPLAYER_ADB_SERVER_PORT}\" ", command)
            self.assertNotIn("adb connect", command)
        self.assertNotIn(
            "am force-stop dev.meomeoplayer.root",
            " ".join(commands["state_mutation"]),
        )
        self.assertIn(
            "RootConsentService",
            " ".join(commands["session_guards"]),
        )
        self.assertIn("wm size", " ".join(commands["state_capture"]))
        self.assertIn("wm density", " ".join(commands["state_capture"]))
        self.assertIn("font_scale", " ".join(commands["state_capture"]))
        self.assertIn("system_locales", " ".join(commands["state_capture"]))
        self.assertIn("never mutate", commands["restore_rules"]["system_locales"])
        self.assertIn(
            "ui_night_mode",
            " ".join(commands["restore_command_templates"]),
        )
        self.assertIn("byte-for-byte", " ".join(commands["post_restore_guards"]))

    def test_rtl_is_blocked_without_the_official_property_and_locale_refresh(self) -> None:
        contract = self.plan["rtl_activation"]
        self.assertEqual(contract["status"], "blocked_known_activation_limitation")
        operations = " ".join(contract["official_operations"])
        self.assertIn("Settings.Global.putInt", operations)
        self.assertIn("DisplayProperties.debug_force_rtl", operations)
        self.assertIn("LocalePicker.updateLocales", operations)
        self.assertIn("not rendered coverage", self.plan["cases"][5]["reason"])

    def test_validator_rejects_missing_portrait_limitation(self) -> None:
        broken = json.loads(json.dumps(self.plan))
        broken["cases"] = [
            case
            for case in broken["cases"]
            if case["id"] != "portrait-known-abi-limitation"
        ]
        with self.assertRaises(self.module.MatrixPlanError):
            self.module.validate_plan(broken)

    def test_cli_is_offline_json_and_does_not_need_runtime_tools(self) -> None:
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(ROOT)],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        output = json.loads(result.stdout)
        self.assertTrue(output["offline_only"])
        self.assertEqual(output["schema"], self.module.PLAN_SCHEMA)
        self.assertNotIn("adb connect", result.stdout.lower())


if __name__ == "__main__":
    unittest.main()
