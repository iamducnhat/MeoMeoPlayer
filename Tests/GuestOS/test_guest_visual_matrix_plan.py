from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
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
        cls._membership_directory = tempfile.TemporaryDirectory()
        cls.membership_path = cls._write_synthetic_membership(
            Path(cls._membership_directory.name)
        )
        cls.plan = cls.module.build_plan(ROOT, cls.membership_path)

    @staticmethod
    def _write_synthetic_membership(directory: Path) -> Path:
        versions = (
            ("home", "dev.meomeoplayer.home", "0.9.5", 2026102209, "a"),
            ("root", "dev.meomeoplayer.root", "0.5.8", 2026102207, "b"),
        )
        apps = []
        for _, package, version_name, version_code, digest_char in versions:
            apps.append(
                {
                    "expected_package": package,
                    "expected_version_name": version_name,
                    "expected_version_code": version_code,
                    "aapt_dump_badging": {
                        "package": package,
                        "version_name": version_name,
                        "version_code": version_code,
                    },
                    "sha256": digest_char * 64,
                    "path_in_image": (
                        f"system/app/{package.rsplit('.', 1)[-1]}/"
                        f"{package.rsplit('.', 1)[-1]}.apk"
                    ),
                }
            )
        receipt = {
            "test_fixture": "synthetic membership; not evidence about a shipped image",
            "schema": "meomeoplayer.b629-image-membership-readonly.v1",
            "all_sha256_match": True,
            "all_zip_valid": True,
            "all_actual_identity_matches": True,
            "source_image_sha256_from_receipt": "c" * 64,
            "apps": apps,
        }
        path = directory / "synthetic-image-membership.json"
        path.write_text(json.dumps(receipt), encoding="utf-8")
        return path

    def test_plan_is_bound_to_explicit_synthetic_membership(self) -> None:
        self.assertEqual(
            self.plan["schema"], "meomeoplayer.guest-visual-matrix-plan.v3"
        )
        self.assertEqual(
            self.plan["release"]["release_label"],
            "b629 / Home095 / Root058",
        )
        self.assertEqual(self.plan["release"]["home"]["package"], "dev.meomeoplayer.home")
        self.assertEqual(self.plan["release"]["home"]["version_name"], "0.9.5")
        self.assertEqual(self.plan["release"]["root"]["package"], "dev.meomeoplayer.root")
        self.assertEqual(self.plan["release"]["root"]["version_name"], "0.5.8")
        encoded = json.dumps(self.plan)
        self.assertNotIn("/Users/", encoded)

    def test_matrix_contains_requested_density_and_form_factor_cases(self) -> None:
        cases = {case["id"]: case for case in self.plan["cases"]}
        self.assertEqual(
            set(cases),
            {
                "baseline-restored",
                "baseline-dark",
                "low-density-120",
                "landscape-low-density-120-font2-light",
                "landscape-mid-480-font13-dark",
                "high-density",
                "high-density-font2",
                "compact-dark-640-font2",
                "high-density-paired-2560x1440",
                "portrait-900x1600-320",
                "portrait-paired-1440x2560-640",
                "portrait-900x1600-640-font1-light",
                "portrait-900x1600-640-font1-dark",
                "portrait-900x1600-640-font2-light",
                "portrait-900x1600-640-font2-dark",
                "physical-min-logical-320x180-font2",
                "rtl-activation-blocked",
            },
        )
        self.assertEqual(cases["baseline-restored"]["display"]["density_dpi"], 240)
        self.assertEqual(cases["low-density-120"]["display"]["density_dpi"], 120)
        self.assertEqual(
            cases["landscape-low-density-120-font2-light"]["display"]["density_dpi"],
            120,
        )
        self.assertEqual(
            cases["landscape-low-density-120-font2-light"]["font_scale"],
            2.0,
        )
        self.assertEqual(
            cases["landscape-mid-480-font13-dark"]["display"]["density_dpi"],
            480,
        )
        self.assertEqual(
            cases["landscape-mid-480-font13-dark"]["font_scale"],
            1.3,
        )
        self.assertEqual(cases["landscape-mid-480-font13-dark"]["theme"], "dark")
        self.assertEqual(cases["high-density"]["display"]["density_dpi"], 640)
        self.assertEqual(cases["high-density"]["display"]["logical_height_dp"], 225.0)
        self.assertEqual(cases["high-density-font2"]["font_scale"], 2.0)
        self.assertEqual(cases["compact-dark-640-font2"]["display"]["density_dpi"], 640)
        self.assertEqual(cases["compact-dark-640-font2"]["font_scale"], 2.0)
        self.assertEqual(cases["compact-dark-640-font2"]["theme"], "dark")
        self.assertEqual(
            cases["high-density-paired-2560x1440"]["display"]["logical_width_dp"],
            640.0,
        )
        self.assertEqual(
            cases["high-density-paired-2560x1440"]["display"]["logical_height_dp"],
            360.0,
        )
        self.assertEqual(
            cases["portrait-900x1600-320"]["status"],
            "blocked_orientation_transport",
        )
        self.assertEqual(
            cases["portrait-900x1600-320"]["guest_only_surfaces"],
            ["home", "drawer_empty", "drawer_filled", "root", "quick_settings"],
        )
        for case_id, expected_font, expected_theme in (
            ("portrait-900x1600-640-font1-light", 1.0, "light"),
            ("portrait-900x1600-640-font1-dark", 1.0, "dark"),
            ("portrait-900x1600-640-font2-light", 2.0, "light"),
            ("portrait-900x1600-640-font2-dark", 2.0, "dark"),
        ):
            case = cases[case_id]
            self.assertEqual(case["status"], "blocked_orientation_transport")
            self.assertEqual(case["display"]["width_px"], 900)
            self.assertEqual(case["display"]["height_px"], 1600)
            self.assertEqual(case["display"]["density_dpi"], 640)
            self.assertEqual(case["display"]["logical_width_dp"], 225.0)
            self.assertEqual(case["display"]["logical_height_dp"], 400.0)
            self.assertEqual(case["font_scale"], expected_font)
            self.assertEqual(case["theme"], expected_theme)
            self.assertEqual(case["surfaces"], [])
            self.assertEqual(
                case["guest_only_surfaces"],
                ["home", "drawer_empty", "drawer_filled", "root", "quick_settings"],
            )
            self.assertTrue(case["restore_after_case"])
        self.assertEqual(
            cases["physical-min-logical-320x180-font2"]["status"],
            "blocked_host_layout_policy",
        )
        self.assertEqual(
            cases["physical-min-logical-320x180-font2"]["display"]["logical_height_dp"],
            180.0,
        )

    def test_required_surfaces_cover_home_drawer_root_and_quick_settings(self) -> None:
        expected = ["home", "drawer_empty", "drawer_filled", "root", "quick_settings"]
        self.assertEqual(self.module.REQUIRED_SURFACES, tuple(expected))
        for case in self.plan["cases"]:
            if case["status"] == "required":
                self.assertEqual(case["surfaces"], expected)
        self.assertEqual(set(self.plan["surfaces"]), set(expected))
        self.assertIn("ScrollView", self.plan["surfaces"]["home"]["analysis"])
        self.assertIn("80%-to-25%", self.plan["surfaces"]["home"]["analysis"])
        self.assertIn("density-scaled 32dp edge guard", self.plan["surfaces"]["home"]["analysis"])
        self.assertIn("edge-clamped evidence remains incomplete", self.plan["surfaces"]["home"]["analysis"])
        quick_settings_analysis = self.plan["surfaces"]["quick_settings"]["analysis"]
        self.assertIn("expanded_qs_scroll_view", quick_settings_analysis)
        self.assertIn("NonInterceptingScrollView", quick_settings_analysis)
        self.assertIn("32dp guard", quick_settings_analysis)
        self.assertIn("never infer that all tiles are reachable", quick_settings_analysis)

    def test_quick_settings_overflow_evidence_stays_bounded_and_manual(self) -> None:
        evidence = " ".join(self.plan["evidence_contract"]["surface"])
        self.assertIn("Optional Quick Settings overflow before/after PNG and XML", evidence)
        gates = " ".join(self.plan["acceptance_gates"])
        self.assertIn("bounded to an exposed SystemUI scroll container", gates)
        self.assertIn("never claims all-tile reachability", gates)

    def test_dynamic_color_is_captured_without_test_palette_mutation(self) -> None:
        dynamic = self.plan["dynamic_color"]
        self.assertTrue(dynamic["no_gimmicks"])
        self.assertTrue(dynamic["mutates_wallpaper"] is False)
        self.assertTrue(dynamic["mutates_overlay"] is False)
        self.assertTrue(dynamic["mutates_theme_source"] is False)
        self.assertEqual(
            self.plan["state_contract"]["dynamic_color_policy"],
            "capture Monet overlay/color-source values; no case mutates them",
        )
        for case in self.plan["cases"]:
            self.assertEqual(case["dynamic_color"], "preserve_guest_state")

    def test_state_contract_captures_identity_and_restores_in_finally(self) -> None:
        contract = self.plan["state_contract"]
        for key in (
            "capture_host_config_before_first_case",
            "capture_guest_identity_before_first_case",
            "capture_package_and_apk_identity_before_first_case",
            "capture_before_first_case",
            "restore_after_every_case",
            "restore_in_finally",
            "abort_on_restore_guard_failure",
        ):
            self.assertTrue(contract[key])
        self.assertIn("system_locales", contract["locale_policy"])
        self.assertIn("no case mutates locale", contract["locale_policy"])
        self.assertIn("MEOMEOPLAYER_ADB_SERVER_PORT", contract["commands"]["placeholders"])
        commands = contract["commands"]
        strings = []
        for key in (
            "session_guards",
            "package_snapshot",
            "state_capture",
            "state_mutation",
            "restore_command_templates",
            "post_restore_guards",
        ):
            strings.extend(str(item) for item in commands[key])
        strings.extend(str(item) for item in commands["launch"].values())
        strings.extend((commands["screenshot"], commands["hierarchy"]))
        command_text = " ".join(strings)
        self.assertNotIn("adb connect", command_text)
        self.assertNotIn("am force-stop dev.meomeoplayer.root", command_text)
        self.assertNotIn("pm grant", command_text)
        self.assertNotIn("pm clear", command_text)
        self.assertIn("wm size", command_text)
        self.assertIn("wm density", command_text)
        self.assertIn("font_scale", command_text)
        self.assertIn("RootConsentService", command_text)
        self.assertIn("dynamic-color", command_text)
        self.assertIn("CAPTURED_BACKING_VALUE", command_text)
        self.assertIn("stable exact backing and effective values", command_text)
        self.assertIn(
            "never guess 0/1",
            self.plan["state_contract"]["commands"]["restore_rules"]["ui_night_mode"],
        )

    def test_orientation_contract_forbids_fake_host_pass(self) -> None:
        contract = self.plan["orientation_contract"]
        self.assertEqual(contract["status"], "blocked_host_presentation")
        self.assertTrue(contract["do_not_fake_pass"])
        self.assertIn("mm_surface_metadata_t.orientation", contract["transport_field_missing"])
        self.assertIn("guest-only", contract["guest_only_policy"])

    def test_validator_rejects_missing_requested_cases(self) -> None:
        broken = json.loads(json.dumps(self.plan))
        broken["cases"] = [
            case for case in broken["cases"] if case["id"] != "low-density-120"
        ]
        with self.assertRaises(self.module.MatrixPlanError):
            self.module.validate_plan(broken)

        broken = json.loads(json.dumps(self.plan))
        broken["cases"] = [
            case
            for case in broken["cases"]
            if case["id"] != "portrait-900x1600-320"
        ]
        with self.assertRaises(self.module.MatrixPlanError):
            self.module.validate_plan(broken)

        broken = json.loads(json.dumps(self.plan))
        broken["cases"] = [
            case
            for case in broken["cases"]
            if case["id"] != "portrait-900x1600-640-font2-dark"
        ]
        with self.assertRaises(self.module.MatrixPlanError):
            self.module.validate_plan(broken)

    def test_cli_is_offline_json_and_does_not_need_runtime_tools(self) -> None:
        result = subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--root",
                str(ROOT),
                "--membership",
                str(self.membership_path),
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        output = json.loads(result.stdout)
        self.assertTrue(output["offline_only"])
        self.assertEqual(output["schema"], self.module.PLAN_SCHEMA)
        self.assertNotIn("adb connect", result.stdout.lower())

    def test_default_requires_an_explicit_membership_or_runtime_receipt(self) -> None:
        with self.assertRaisesRegex(self.module.MatrixPlanError, "explicit"):
            self.module.build_plan(ROOT)


if __name__ == "__main__":
    unittest.main()
