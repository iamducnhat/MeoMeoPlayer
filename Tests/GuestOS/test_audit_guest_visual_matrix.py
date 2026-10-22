from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/audit-guest-visual-matrix.py"


def load_module():
    spec = importlib.util.spec_from_file_location("audit_guest_visual_matrix", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class GuestVisualMatrixAuditTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.module = load_module()
        cls.plan = cls.module.load_plan(ROOT, None)

    def test_offline_report_is_readable_and_never_claims_a_required_pass(self) -> None:
        report = self.module.offline_report(self.plan)
        self.assertEqual(report["schema"], self.module.AUDIT_SCHEMA)
        self.assertEqual(report["mode"], "offline-plan")
        self.assertEqual(report["status"], "incomplete")
        required = [
            item
            for item in report["cases"]
            if item["case"]["status"] == "required"
        ]
        self.assertEqual(len(required), 6)
        self.assertTrue(all(item["status"] == "incomplete" for item in required))
        blocked = [
            item
            for item in report["cases"]
            if item["case"]["status"] != "required"
        ]
        self.assertTrue(all(item["status"].startswith("blocked_") for item in blocked))
        self.assertEqual(report["gates"]["host_presentation"], "not_claimed")
        self.assertEqual(report["gates"]["visual_review"], "required")

    def test_bounds_parser_detects_clipping_and_sibling_interactive_overlap(self) -> None:
        xml = b"""<hierarchy>
          <node bounds="[0,0][100,100]" class="root">
            <node text="first" clickable="true" bounds="[0,0][60,60]" />
            <node text="second" clickable="true" bounds="[50,50][120,100]" />
            <node text="clipped" clickable="true" bounds="[-2,80][10,110]" />
          </node>
        </hierarchy>"""
        result = self.module.audit_hierarchy(xml, 100, 100)
        self.assertEqual(result["status"], "incomplete")
        self.assertEqual(len(result["clipped_nodes"]), 2)
        self.assertEqual(len(result["interactive_overlap_pairs"]), 1)
        self.assertEqual(result["interactive_overlap_pairs"][0]["intersection_area_px"], 100)

    def test_bounds_parser_rejects_invalid_bounds_without_crashing(self) -> None:
        xml = b"""<hierarchy>
          <node bounds="[1,2][bad,4]" text="bad" clickable="true" />
          <node bounds="[4,4][1,2]" text="reversed" clickable="true" />
        </hierarchy>"""
        result = self.module.audit_hierarchy(xml, 100, 100)
        self.assertEqual(result["status"], "incomplete")
        self.assertEqual(len(result["invalid_bounds"]), 2)

    def test_hierarchy_reports_48dp_targets_and_measured_labels(self) -> None:
        xml = b"""<hierarchy>
          <node bounds="[0,0][320,180]" class="android.view.ViewGroup">
            <node text="Tiny action" content-desc="Tiny action" clickable="true" bounds="[8,8][40,40]" />
            <node text="Readable label" bounds="[48,8][240,56]" />
          </node>
        </hierarchy>"""
        result = self.module.audit_hierarchy(xml, 320, 180, density_dpi=160, font_scale=2.0)
        self.assertEqual(result["status"], "incomplete")
        self.assertEqual(result["touch_target_min_dp"], 48)
        self.assertEqual(len(result["touch_target_violations"]), 1)
        self.assertEqual(result["touch_target_violations"][0]["width_dp"], 32.0)
        self.assertTrue(result["label_metrics"])
        self.assertFalse(result["font_metrics_available"])
        self.assertIn("manual", result["label_notes"])

    def test_home_scroll_candidates_ignore_hidden_offscreen_cells(self) -> None:
        xml = b"""<hierarchy>
          <node class="android.widget.ScrollView" scrollable="false" bounds="[0,0][320,180]">
            <node class="android.widget.LinearLayout" clickable="true" bounds="[8,8][72,72]">
              <node class="android.widget.TextView" text="Visible app" bounds="[12,44][68,68]" />
            </node>
            <node class="android.widget.LinearLayout" clickable="true" visible-to-user="false" bounds="[8,170][72,250]">
              <node class="android.widget.TextView" text="Offscreen app" bounds="[12,190][68,230]" />
            </node>
          </node>
        </hierarchy>"""
        candidates = self.module.labeled_clickable_nodes_within(xml, (0, 0, 320, 180))
        self.assertEqual([candidate["label"] for candidate in candidates], ["Visible app"])
        self.assertTrue(candidates[0]["fully_within_scroll_view"])
        self.assertEqual(
            len(self.module.visible_nodes(xml, class_suffix="ScrollView")),
            1,
        )

    def test_home_scroll_gesture_stays_inside_a_32dp_edge_guard(self) -> None:
        gesture = self.module.interior_scroll_gesture(
            (0, 0, 1600, 900),
            (0, 0, 1600, 900),
            640,
        )
        self.assertEqual(gesture["raw_start_y"], 720)
        self.assertEqual(gesture["raw_end_y"], 225)
        self.assertEqual(gesture["start"], {"x": 800, "y": 720})
        self.assertEqual(gesture["end"], {"x": 800, "y": 225})
        self.assertEqual(gesture["edge_guard_dp"], 32)
        self.assertEqual(gesture["edge_guard_px"], 128)
        self.assertEqual(gesture["safe_bounds"], (128, 128, 1472, 772))

    def test_quick_settings_target_requires_the_known_scroll_container(self) -> None:
        xml = b"""<hierarchy>
          <node class="android.view.ViewGroup" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/expanded_qs_scroll_view"
                  class="android.widget.ScrollView" scrollable="true"
                  bounds="[0,96][1600,660]">
              <node resource-id="com.android.systemui:id/quick_settings_panel"
                    class="android.view.View" bounds="[0,128][1600,660]" />
            </node>
            <node resource-id="com.android.systemui:id/qs_pager"
                  class="android.view.View" scrollable="true"
                  bounds="[64,512][1536,660]" />
          </node>
        </hierarchy>"""
        result = self.module.quick_settings_scroll_target(xml, (0, 0, 1600, 900))
        self.assertEqual(result["status"], "ready")
        selected = result["selected"]
        self.assertEqual(selected["resource_id"], "com.android.systemui:id/expanded_qs_scroll_view")
        self.assertTrue(selected["scrollable"])
        self.assertEqual(len(result["candidates"]), 1)

    def test_quick_settings_target_blocks_unknown_or_non_scrollable_viewports(self) -> None:
        xml = b"""<hierarchy>
          <node class="android.view.ViewGroup" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/expanded_qs_scroll_view"
                  class="android.widget.ScrollView" scrollable="false"
                  bounds="[0,96][1600,660]" />
            <node resource-id="com.android.systemui:id/qs_pager"
                  class="android.view.View" scrollable="true"
                  bounds="[64,512][1536,660]" />
          </node>
        </hierarchy>"""
        result = self.module.quick_settings_scroll_target(xml, (0, 0, 1600, 900))
        self.assertEqual(result["status"], "blocked")
        self.assertIn("not marked scrollable", result["reason"])
        self.assertIsNone(result["selected"])
        # A generic scrollable pager cannot be promoted to the QS overflow
        # target merely because it happens to have a large bounds rectangle.
        self.assertEqual(len(result["candidates"]), 1)

    def test_quick_settings_fingerprint_is_scoped_and_detects_content_shift(self) -> None:
        before = b"""<hierarchy>
          <node class="android.view.ViewGroup" bounds="[0,0][1600,900]">
            <node resource-id="com.android.systemui:id/expanded_qs_scroll_view"
                  class="android.widget.ScrollView" scrollable="true"
                  bounds="[0,96][1600,660]">
              <node class="android.widget.TextView" text="Wi-Fi"
                    bounds="[80,160][260,220]" />
            </node>
            <node class="android.widget.TextView" text="12:00"
                  bounds="[1400,0][1550,60]" />
          </node>
        </hierarchy>"""
        after = before.replace(b"[80,160][260,220]", b"[80,100][260,160]").replace(
            b"12:00", b"12:01"
        )
        target = self.module.quick_settings_scroll_target(before, (0, 0, 1600, 900))["selected"]
        self.assertIsNotNone(target)
        first = self.module.quick_settings_scroll_content_fingerprint(before, target)
        second = self.module.quick_settings_scroll_content_fingerprint(after, target)
        self.assertTrue(first["target_found"])
        self.assertTrue(second["target_found"])
        self.assertNotEqual(first["sha256"], second["sha256"])
        self.assertEqual(first["node_count"], second["node_count"])

    def test_quick_settings_gesture_geometry_has_an_interior_container_contract(self) -> None:
        # A viewport that fills the whole hierarchy does not expose enough
        # evidence to separate the shade header/footer from scroll content.
        # The live worker must block rather than guess a whole-screen swipe;
        # this source-level geometry contract is enforced in the runner before
        # input is issued.
        root = (0, 0, 1600, 900)
        self.assertTrue(
            self.module.quick_settings_container_is_interior((0, 96, 1600, 660), root)
        )
        self.assertFalse(
            self.module.quick_settings_container_is_interior((0, 0, 1600, 900), root)
        )
        self.assertFalse(
            self.module.quick_settings_container_is_interior((0, 96, 1600, 900), root)
        )
        self.assertFalse(
            self.module.quick_settings_container_is_interior((0, 96, 1600, 660), None)
        )

    def test_favorite_dock_rejects_clamped_or_small_button_bounds(self) -> None:
        valid_xml = b"""<hierarchy>
          <node class="android.view.ViewGroup" bounds="[0,0][1600,900]">
            <node content-desc="Favorite apps" bounds="[300,600][1300,900]">
              <node class="android.widget.ImageButton" content-desc="Open Settings"
                    clickable="true" bounds="[400,650][600,842]" />
              <node class="android.widget.ImageButton" content-desc="Open Files"
                    clickable="true" bounds="[700,650][900,842]" />
            </node>
          </node>
        </hierarchy>"""
        clipped_xml = valid_xml.replace(
            b"[400,650][600,842]",
            b"[400,650][600,900]",
        )
        small_xml = valid_xml.replace(
            b"[400,650][600,842]",
            b"[400,650][600,806]",
        )
        valid = self.module.favorite_dock_button_evidence(valid_xml, (0, 0, 1600, 900), 640)
        clipped = self.module.favorite_dock_button_evidence(clipped_xml, (0, 0, 1600, 900), 640)
        small = self.module.favorite_dock_button_evidence(small_xml, (0, 0, 1600, 900), 640)
        self.assertTrue(valid["fully_in_screen"])
        self.assertFalse(clipped["fully_in_screen"])
        self.assertTrue(clipped["edge_clipped_suspected"])
        self.assertFalse(small["fully_in_screen"])
        self.assertFalse(small["buttons_have_min_touch_target"])

    def test_empty_search_field_uses_hint_aware_query(self) -> None:
        empty = self.module.ET.fromstring(
            '<node class="android.widget.EditText" text="Search apps" hint="Search apps" />'
        )
        filled = self.module.ET.fromstring(
            '<node class="android.widget.EditText" text="Settings" hint="Search apps" />'
        )
        self.assertEqual(self.module.edit_text_query(empty), "")
        self.assertEqual(self.module.edit_text_query(filled), "Settings")

    def test_restore_night_mode_deletes_a_captured_null_after_effective_settle(self) -> None:
        module = self.module

        class FakeADB:
            def __init__(self) -> None:
                self.effective = "no"
                self.backing = "null"
                self.calls: list[tuple[str, ...]] = []

            def shell(self, args, *, check=True):  # type: ignore[no-untyped-def]
                command = tuple(str(value) for value in args)
                self.calls.append(command)
                stdout = ""
                if command == ("wm", "size"):
                    stdout = "Physical size: 1600x900\nOverride size: 1600x900\n"
                elif command == ("wm", "density"):
                    stdout = "Physical density: 240\nOverride density: 240\n"
                elif command == ("settings", "get", "system", "font_scale"):
                    stdout = "1.0\n"
                elif command == ("settings", "get", "secure", "ui_night_mode"):
                    stdout = f"{self.backing}\n"
                elif command == ("cmd", "uimode", "night"):
                    stdout = f"Night mode: {self.effective}\n"
                elif command[:3] == ("cmd", "uimode", "night"):
                    self.effective = command[3]
                    # Reproduce the delayed side effect observed by the live
                    # matrix: cmd uimode materializes a backing value.
                    self.backing = "1"
                    stdout = ""
                elif command == ("settings", "delete", "secure", "ui_night_mode"):
                    self.backing = "null"
                elif command[:4] == ("settings", "put", "secure", "ui_night_mode"):
                    self.backing = command[4]
                elif command == ("settings", "get", "secure", "ui_night_mode"):
                    stdout = f"{self.backing}\n"
                elif command == ("settings", "get", "secure", "theme_customization_overlay_packages"):
                    stdout = "null\n"
                elif command[:3] == ("settings", "get", "secure"):
                    stdout = "0\n"
                elif command == ("settings", "get", "global", "debug.force_rtl"):
                    stdout = "0\n"
                elif command == ("getprop", "debug.force_rtl"):
                    stdout = "0\n"
                elif command == ("settings", "get", "system", "system_locales"):
                    stdout = "en-US\n"
                elif command[:3] == ("cmd", "locale", "get"):
                    stdout = "en-US\n"
                return module.CommandResult(command, 0, stdout.encode(), b"")

        adb = FakeADB()
        baseline = module.capture_state(adb)
        adb.effective = "yes"
        adb.backing = "1"
        with mock.patch.object(module.time, "sleep", return_value=None):
            result = module.restore_state(adb, baseline)

        effective_index = adb.calls.index(("cmd", "uimode", "night", "no"))
        delete_index = adb.calls.index(("settings", "delete", "secure", "ui_night_mode"))
        self.assertLess(effective_index, delete_index)
        self.assertNotIn(("settings", "put", "secure", "ui_night_mode", "null"), adb.calls)
        self.assertEqual(result["status"], "pass")
        self.assertTrue(result["night_mode_restore"]["settled_between_reads"])
        self.assertEqual(result["state_stable"]["ui_night_mode_setting"]["stdout"].strip(), "null")

    def test_home_state_assertion_rejects_drawer_and_requires_search_pill(self) -> None:
        home = b"""<hierarchy>
          <node class="android.view.ViewGroup" bounds="[0,0][1600,900]">
            <node class="android.widget.LinearLayout" content-desc="Search apps"
                  clickable="true" bounds="[40,40][400,100]" />
          </node>
        </hierarchy>"""
        drawer = b"""<hierarchy>
          <node class="android.view.ViewGroup" bounds="[0,0][1600,900]">
            <node class="android.widget.EditText" content-desc="Search apps"
                  focusable="true" bounds="[40,40][400,100]" />
          </node>
        </hierarchy>"""
        self.assertTrue(self.module.assert_home_hierarchy(home)["search_pill_visible"])
        with self.assertRaises(self.module.AuditError):
            self.module.assert_home_hierarchy(drawer)

    def test_hierarchy_does_not_measure_descendants_of_hidden_ancestors(self) -> None:
        xml = b"""<hierarchy>
          <node bounds="[0,0][320,180]" visible-to-user="false">
            <node text="Hidden tiny action" clickable="true" bounds="[1,1][20,20]" />
          </node>
        </hierarchy>"""
        result = self.module.audit_hierarchy(xml, 320, 180)
        self.assertEqual(result["interactive_node_count"], 0)
        self.assertEqual(result["touch_target_violations"], [])
        self.assertEqual(result["clipped_nodes"], [])

    def test_png_dimensions_are_read_from_actual_png_header(self) -> None:
        png = b"\x89PNG\r\n\x1a\n" + b"\x00\x00\x00\rIHDR" + (1600).to_bytes(4, "big") + (900).to_bytes(4, "big") + b"\x08\x06\x00\x00\x00"
        self.assertEqual(self.module.png_dimensions(png), (1600, 900))
        with self.assertRaises(self.module.AuditError):
            self.module.png_dimensions(b"not-a-png")

    def test_session_binding_rejects_default_adb_port_before_runtime(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "session.json"
            path.write_text(
                json.dumps(
                    {
                        "adb_path": "/tmp/adb",
                        "adbServerPort": 5037,
                        "session": {
                            "adbSerial": "emulator-test",
                            "deviceID": "device",
                            "epoch": "epoch",
                            "processID": 1,
                            "startedAt": 2,
                        },
                    }
                ),
                encoding="utf-8",
            )
            with self.assertRaises(self.module.AuditError):
                self.module.bind_session(path, require_adb=False)

    def test_cli_requires_explicit_mutation_gate_for_live_mode(self) -> None:
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(ROOT), "--live"],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("--allow-mutations", result.stderr)

    def test_source_has_no_unsafe_root_stop_or_adb_connect_operation(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("adb connect", source)
        self.assertNotIn("am force-stop dev.meomeoplayer.root", source)
        self.assertNotIn("pm grant", source)
        self.assertNotIn("pm clear", source)
        self.assertIn("restore_state", source)
        self.assertIn("baseline_state", source)
        self.assertIn("abort_after_restore_failure", source)
        self.assertIn("finally:", source)
        self.assertIn("session identity changed", source)
        self.assertIn("captured_pending_visual_review", source)
        self.assertIn("drawer_empty", source)
        self.assertIn("drawer_filled", source)
        self.assertIn("input", source)
        self.assertIn("keycombination", source)
        self.assertIn("favorite_dock", source)
        self.assertIn("restored_to_top", source)
        self.assertIn("hierarchy_compressed=False", source)
        self.assertIn("start_and_verify_home", source)
        self.assertIn("class_suffix=\"ScrollView\"", source)
        self.assertIn("logical_height_dp < 360.0", source)
        self.assertIn("night_mode_backing_command", source)
        self.assertIn("state_stable", source)
        self.assertIn("interior_scroll_gesture", source)
        self.assertIn("edge_guard_dp", source)
        self.assertIn("favorite_dock_button_evidence", source)
        self.assertIn("edge_clipped_suspected", source)
        self.assertIn("quick_settings_scroll_target", source)
        self.assertIn("expanded_qs_scroll_view", source)
        self.assertIn("NonInterceptingScrollView", source)
        self.assertIn("tile_reachability_claim", source)
        self.assertIn("quick-settings-scroll-before", source)
        self.assertIn("quick-settings-scroll-after", source)
        self.assertIn("system_edges_excluded_by_edge_guard", source)
        self.assertIn("quick_settings_container_is_interior", source)


if __name__ == "__main__":
    unittest.main()
