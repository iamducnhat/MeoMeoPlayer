from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zlib


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/audit-guest-visual-matrix.py"


def valid_png(width: int = 1600, height: int = 900) -> bytes:
    """Return a complete tiny PNG stream with the requested IHDR size."""
    signature = b"\x89PNG\r\n\x1a\n"

    def chunk(kind: bytes, payload: bytes) -> bytes:
        return (
            len(payload).to_bytes(4, "big")
            + kind
            + payload
            + (zlib.crc32(kind + payload) & 0xFFFFFFFF).to_bytes(4, "big")
        )

    ihdr = (
        width.to_bytes(4, "big")
        + height.to_bytes(4, "big")
        + b"\x08\x06\x00\x00\x00"
    )
    # The runner validates stream/chunk integrity; the fixture need not be a
    # full-size raster because no visual decoder is part of this unit test.
    idat = zlib.compress(b"\x00\x00\x00\x00")
    return signature + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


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
        self.assertEqual(len(required), 9)
        self.assertTrue(all(item["status"] == "incomplete" for item in required))
        blocked = [
            item
            for item in report["cases"]
            if item["case"]["status"] != "required"
        ]
        self.assertTrue(all(item["status"].startswith("blocked_") for item in blocked))
        self.assertEqual(report["gates"]["host_presentation"], "not_claimed")
        self.assertEqual(report["gates"]["visual_review"], "required")

    def test_selected_case_ids_are_canonical_and_typo_safe(self) -> None:
        selected = self.module.validate_selected_case_ids(
            self.plan,
            {
                "landscape-low-density-120-font2-light",
                "landscape-mid-480-font13-dark",
                "compact-dark-640-font2",
            },
        )
        self.assertEqual(
            selected,
            {
                "landscape-low-density-120-font2-light",
                "landscape-mid-480-font13-dark",
                "compact-dark-640-font2",
            },
        )
        with self.assertRaises(self.module.AuditError) as context:
            self.module.validate_selected_case_ids(self.plan, {"typo-case"})
        self.assertIn("typo-case", str(context.exception))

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

    def test_home_scroll_fingerprint_requires_a_scoped_cell_or_bounds_change(self) -> None:
        before = b"""<hierarchy>
          <node class="android.widget.ScrollView" scrollable="true" bounds="[0,0][320,180]">
            <node class="android.widget.ImageButton" content-desc="Files"
                  clickable="true" bounds="[16,16][80,80]" />
          </node>
        </hierarchy>"""
        after = before.replace(b"[16,16][80,80]", b"[16,0][80,64]")
        no_op = before
        first = self.module.home_scroll_content_fingerprint(before, (0, 0, 320, 180))
        moved = self.module.home_scroll_content_fingerprint(after, (0, 0, 320, 180))
        same = self.module.home_scroll_content_fingerprint(no_op, (0, 0, 320, 180))
        self.assertNotEqual(first["sha256"], moved["sha256"])
        self.assertEqual(first["sha256"], same["sha256"])
        self.assertTrue(moved["target_found"])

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

    def test_guest_tap_uses_explicit_touchscreen_source(self) -> None:
        module = self.module

        class FakeADB:
            def __init__(self) -> None:
                self.calls: list[tuple[str, ...]] = []

            def shell(self, args, *, check=True):  # type: ignore[no-untyped-def]
                command = tuple(str(value) for value in args)
                self.calls.append(command)
                return module.CommandResult(command, 0, b"", b"")

        adb = FakeADB()
        result = module.tap_node(adb, (10, 20, 50, 80))
        self.assertEqual(
            adb.calls,
            [("input", "touchscreen", "tap", "30", "50")],
        )
        self.assertEqual(
            result["command"],
            ["input", "touchscreen", "tap", "30", "50"],
        )

    def test_guest_swipe_uses_explicit_touchscreen_source_and_positive_duration(self) -> None:
        module = self.module

        class FakeADB:
            def __init__(self) -> None:
                self.calls: list[tuple[str, ...]] = []

            def shell(self, args, *, check=True):  # type: ignore[no-untyped-def]
                command = tuple(str(value) for value in args)
                self.calls.append(command)
                return module.CommandResult(command, 0, b"", b"")

        adb = FakeADB()
        result = module.touch_swipe(adb, (100, 700), (100, 200), 450)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(
            adb.calls,
            [("input", "touchscreen", "swipe", "100", "700", "100", "200", "450")],
        )
        with self.assertRaises(module.AuditError):
            module.touch_swipe(adb, (100, 700), (100, 200), 0)

    def test_dismiss_ime_sends_back_only_for_visible_ime_and_verifies_hidden(self) -> None:
        module = self.module

        class FakeADB:
            def __init__(self, state: str) -> None:
                self.state = state
                self.calls: list[tuple[str, ...]] = []

            def shell(self, args, *, check=True):  # type: ignore[no-untyped-def]
                command = tuple(str(value) for value in args)
                self.calls.append(command)
                if command == ("dumpsys", "input_method"):
                    visible = self.state == "visible"
                    mismatch = self.state == "server_visible_client_hidden"
                    ime_window_vis = (
                        "3"
                        if mismatch
                        else ("2" if visible else ("1" if self.state == "active_only" else "0"))
                    )
                    output = (
                        f"mImeWindowVis={ime_window_vis} "
                        f"mInputShown={'true' if visible or mismatch else 'false'} "
                        f"mIsInputViewShown={'false' if mismatch else ('true' if visible else 'false')}\n"
                    )
                    return module.CommandResult(command, 0, output.encode(), b"")
                if command == ("input", "keyevent", "KEYCODE_BACK"):
                    self.state = "hidden"
                return module.CommandResult(command, 0, b"", b"")

        visible_adb = FakeADB("visible")
        visible_result = module.dismiss_ime_for_drawer(visible_adb)
        self.assertEqual(visible_result["action"], "back")
        self.assertEqual(
            visible_adb.calls,
            [
                ("dumpsys", "input_method"),
                ("input", "keyevent", "KEYCODE_BACK"),
                ("dumpsys", "input_method"),
            ],
        )
        self.assertEqual(visible_result["ime_after"]["status"], "hidden")

        hidden_adb = FakeADB("hidden")
        hidden_result = module.dismiss_ime_for_drawer(hidden_adb)
        self.assertEqual(hidden_result["action"], "already_hidden")
        self.assertNotIn(("input", "keyevent", "KEYCODE_BACK"), hidden_adb.calls)
        self.assertEqual(hidden_result["ime_after"]["status"], "hidden")

        active_only_adb = FakeADB("active_only")
        active_only_result = module.dismiss_ime_for_drawer(active_only_adb)
        self.assertEqual(active_only_result["action"], "already_hidden")
        self.assertNotIn(("input", "keyevent", "KEYCODE_BACK"), active_only_adb.calls)
        self.assertEqual(active_only_result["ime_before"]["ime_window_vis"], 1)
        self.assertEqual(active_only_result["ime_before"]["status"], "hidden")

        request_pending = module.parse_ime_visibility(
            "mImeWindowVis=0 mInputShown=true mIsInputViewShown=false\n"
        )
        self.assertEqual(request_pending["status"], "hidden")
        self.assertTrue(request_pending["input_shown"])
        self.assertFalse(request_pending["input_view_shown"])

        mismatch_adb = FakeADB("server_visible_client_hidden")
        mismatch_result = module.dismiss_ime_for_drawer(mismatch_adb)
        self.assertEqual(mismatch_result["action"], "skipped_visibility_unconfirmed")
        self.assertEqual(
            mismatch_result["ime_before"]["visibility_consensus"],
            "server_visible_client_view_hidden",
        )
        self.assertEqual(mismatch_result["ime_before"]["ime_window_vis"], 3)
        self.assertTrue(mismatch_result["ime_before"]["input_shown"])
        self.assertFalse(mismatch_result["ime_before"]["input_view_shown"])
        self.assertNotIn(("input", "keyevent", "KEYCODE_BACK"), mismatch_adb.calls)
        self.assertEqual(mismatch_result["ime_after"]["status"], "visibility_unconfirmed")

    def test_dismiss_ime_fails_closed_for_missing_or_conflicting_visibility(self) -> None:
        module = self.module

        class FakeADB:
            def __init__(self, output: bytes) -> None:
                self.output = output
                self.calls: list[tuple[str, ...]] = []

            def shell(self, args, *, check=True):  # type: ignore[no-untyped-def]
                command = tuple(str(value) for value in args)
                self.calls.append(command)
                return module.CommandResult(command, 0, self.output, b"")

        for output in (
            b"mImeWindowVis=0 mInputShown=false\n",
            b"mImeWindowVis=3 mImeWindowVis=0 mInputShown=true mIsInputViewShown=false\n",
            b"mImeWindowVis=6 mInputShown=true mIsInputViewShown=true\n",
        ):
            with self.subTest(output=output):
                adb = FakeADB(output)
                with self.assertRaises(module.AuditError) as context:
                    module.dismiss_ime_for_drawer(adb)
                self.assertIn("parsed_fields", str(context.exception))
                self.assertNotIn(("input", "keyevent", "KEYCODE_BACK"), adb.calls)

    def test_drawer_query_is_rechecked_after_ime_dismissal(self) -> None:
        module = self.module
        query = "NoSuchMeoMeoApp999"
        dump_record = {
            "compressed": True,
            "dump": {"returncode": 0, "stdout": "", "stderr": ""},
            "cat": {"returncode": 0, "stdout": "", "stderr": ""},
        }
        home_xml = b"""<hierarchy>
          <node package="dev.meomeoplayer.home" bounds="[0,0][320,180]">
            <node class="android.widget.Button" content-desc="Search apps"
                  clickable="true" bounds="[16,16][304,56]" />
          </node>
        </hierarchy>"""
        drawer_search_xml = b"""<hierarchy>
          <node package="dev.meomeoplayer.home" bounds="[0,0][320,180]">
            <node class="android.widget.EditText" content-desc="Search apps"
                  focusable="true" text="Search apps" hint="Search apps"
                  bounds="[16,16][304,56]" />
          </node>
        </hierarchy>"""
        drawer_empty_xml = f"""<hierarchy>
          <node package="dev.meomeoplayer.home" bounds="[0,0][320,180]">
            <node class="android.widget.EditText" content-desc="Search apps"
                  focusable="true" text="{query}" hint="Search apps"
                  bounds="[16,16][304,56]" />
            <node text="No matching apps" bounds="[40,80][280,112]" />
          </node>
        </hierarchy>""".encode()

        class FakeADB:
            def __init__(self) -> None:
                self.ime_state = "visible"
                self.calls: list[tuple[str, ...]] = []

            def shell(self, args, *, check=True):  # type: ignore[no-untyped-def]
                command = tuple(str(value) for value in args)
                self.calls.append(command)
                if command == ("dumpsys", "input_method"):
                    visible = self.ime_state == "visible"
                    ime_window_vis = "2" if visible else "0"
                    output = (
                        f"mImeWindowVis={ime_window_vis} "
                        f"mInputShown={'true' if visible else 'false'} "
                        f"mIsInputViewShown={'true' if visible else 'false'}\n"
                    )
                    return module.CommandResult(command, 0, output.encode(), b"")
                if command == ("input", "keyevent", "KEYCODE_BACK"):
                    self.ime_state = "hidden"
                return module.CommandResult(command, 0, b"", b"")

        home_ready = (home_xml, dump_record, {"status": "ready", "signature": "home"})
        drawer_ready = (
            drawer_search_xml,
            dump_record,
            {"status": "ready", "signature": "drawer-search"},
        )
        final_ready = (
            drawer_empty_xml,
            dump_record,
            {"status": "ready", "signature": "drawer-empty"},
        )
        adb = FakeADB()
        with mock.patch.object(
            module,
            "start_and_verify_home_ready",
            return_value=([], home_ready),
        ), mock.patch.object(
            module,
            "wait_for_surface_ready",
            side_effect=[drawer_ready, drawer_ready, final_ready],
        ):
            actions, _ = module.open_drawer_and_query_ready(
                adb,
                query,
                expect_empty=True,
            )
        self.assertEqual(
            [item["step"] for item in actions if item["step"] == "drawer_state_assertion"],
            ["drawer_state_assertion"],
        )
        assertion = next(item for item in actions if item["step"] == "drawer_state_assertion")
        self.assertEqual(assertion["observed_query"], query)
        dismiss = next(item for item in actions if item["step"] == "dismiss_ime")
        self.assertEqual(dismiss["ime_after"]["status"], "hidden")
        self.assertIn(("input", "keyevent", "KEYCODE_BACK"), adb.calls)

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

    def test_restore_normalizes_font_scale_and_reapplies_locale_backing(self) -> None:
        module = self.module

        class FakeADB:
            def __init__(self) -> None:
                self.font_scale = "1.25"
                self.system_locales = "en-US"
                self.night_mode = "no"
                self.night_backing = "1"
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
                    stdout = f"{self.font_scale}\n"
                elif command == ("settings", "get", "system", "system_locales"):
                    stdout = f"{self.system_locales}\n"
                elif command == ("settings", "get", "secure", "ui_night_mode"):
                    stdout = f"{self.night_backing}\n"
                elif command == ("cmd", "uimode", "night"):
                    stdout = f"Night mode: {self.night_mode}\n"
                elif command[:3] == ("cmd", "uimode", "night"):
                    self.night_mode = command[3]
                    self.night_backing = "1"
                elif command == ("settings", "delete", "secure", "ui_night_mode"):
                    self.night_backing = "null"
                elif command[:4] == ("settings", "put", "secure", "ui_night_mode"):
                    self.night_backing = command[4]
                elif command == ("settings", "put", "system", "font_scale", "1.00"):
                    # Android's settings provider canonicalizes the textual
                    # representation when it is read back.
                    self.font_scale = "1.0"
                elif command == ("settings", "delete", "system", "font_scale"):
                    self.font_scale = "null"
                elif command == ("settings", "delete", "system", "system_locales"):
                    self.system_locales = "null"
                elif command[:4] == ("settings", "put", "system", "system_locales"):
                    self.system_locales = command[4]
                elif command == ("am", "start", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"):
                    # Starting Home can initialize the locale backing key on a
                    # fresh guest before the restore write runs.
                    self.system_locales = "en-US"
                elif command == ("cmd", "locale", "get", "--user", "0"):
                    stdout = "en-US\n"
                elif command == ("settings", "get", "secure", "theme_customization_overlay_packages"):
                    stdout = "null\n"
                elif command == ("settings", "get", "secure", "theme_customization_color_source"):
                    stdout = "0\n"
                elif command == ("settings", "get", "secure", "theme_customization_color_source_previous"):
                    stdout = "0\n"
                elif command == ("settings", "get", "secure", "theme_customization_color_source_preview"):
                    stdout = "0\n"
                elif command == ("settings", "get", "global", "debug.force_rtl"):
                    stdout = "0\n"
                elif command == ("getprop", "debug.force_rtl"):
                    stdout = "0\n"
                return module.CommandResult(command, 0, stdout.encode(), b"")

        baseline_stdout = {
            "wm_size": "Physical size: 1600x900\nOverride size: 1600x900\n",
            "wm_density": "Physical density: 240\nOverride density: 240\n",
            "font_scale": "1.00\n",
            "ui_night_mode_setting": "null\n",
            "ui_night_mode_command": "Night mode: no\n",
            "rtl_setting": "0\n",
            "rtl_property": "0\n",
            "system_locales": "null\n",
            "locale_command": "en-US\n",
            "dynamic_color_overlay_packages": "null\n",
            "dynamic_color_source": "0\n",
            "dynamic_color_previous": "0\n",
            "dynamic_color_preview": "0\n",
        }
        baseline = {
            key: {"returncode": 0, "stdout": value, "stderr": ""}
            for key, value in baseline_stdout.items()
        }
        adb = FakeADB()
        with mock.patch.object(module.time, "sleep", return_value=None):
            result = module.restore_state(adb, baseline)

        locale_delete = ("settings", "delete", "system", "system_locales")
        home_start = ("am", "start", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME")
        self.assertLess(adb.calls.index(home_start), adb.calls.index(locale_delete))
        self.assertEqual(result["status"], "pass")
        self.assertTrue(result["font_scale_restore"]["effective_match"])
        self.assertFalse(result["font_scale_restore"]["raw_exact_match"])
        self.assertEqual(result["font_scale_restore"]["captured_raw"], "1.00")
        self.assertEqual(result["font_scale_restore"]["observed_raw"], "1.0")
        self.assertEqual(result["system_locales_restore"]["backing_command"], list(locale_delete))
        self.assertEqual(result["state_stable"]["system_locales"]["stdout"].strip(), "null")

    def test_restore_rejects_nonfinite_font_scale(self) -> None:
        module = self.module
        baseline = {
            key: {"returncode": 0, "stdout": "", "stderr": ""}
            for key, _ in module.STATE_COMMANDS
        }
        baseline["wm_size"]["stdout"] = "Physical size: 1600x900\n"
        baseline["wm_density"]["stdout"] = "Physical density: 240\n"
        baseline["font_scale"]["stdout"] = "NaN\n"
        baseline["ui_night_mode_command"]["stdout"] = "Night mode: no\n"
        with self.assertRaises(module.AuditError):
            module.restore_state(mock.Mock(), baseline)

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

    def test_scrolled_home_requires_a_launcher_anchor_even_without_search_pill(self) -> None:
        scrolled = b"""<hierarchy>
          <node package="dev.meomeoplayer.home" class="android.widget.FrameLayout"
                bounds="[0,0][320,180]">
            <node class="android.widget.ImageButton" content-desc="Settings"
                  clickable="true" bounds="[32,32][96,96]" />
          </node>
        </hierarchy>"""
        missing_anchor = scrolled.replace(b'content-desc="Settings"', b'content-desc=""')
        self.assertEqual(
            self.module.surface_readiness(scrolled, "home-scrolled")["status"],
            "ready",
        )
        self.assertEqual(
            self.module.surface_readiness(missing_anchor, "home-scrolled")["status"],
            "not_ready",
        )

    def test_root_readiness_requires_main_activity_title_and_search(self) -> None:
        consent = b"""<hierarchy>
          <node package="dev.meomeoplayer.root" class="android.app.Dialog"
                bounds="[0,0][320,180]">
            <node text="Root access request" bounds="[16,16][304,48]" />
          </node>
        </hierarchy>"""
        manager = b"""<hierarchy>
          <node package="dev.meomeoplayer.root" class="android.widget.FrameLayout"
                bounds="[0,0][320,180]">
            <node text="MeoMeo Root" bounds="[16,16][200,48]" />
            <node class="android.widget.SearchView"
                  content-desc="Search installed apps by name, package name, or UID"
                  focusable="true" bounds="[16,56][304,104]" />
          </node>
        </hierarchy>"""
        self.assertEqual(
            self.module.surface_readiness(consent, "root")["status"],
            "not_ready",
        )
        ready = self.module.surface_readiness(manager, "root")
        self.assertEqual(ready["status"], "ready")
        self.assertTrue(ready["root_main_activity"]["title_visible"])
        self.assertTrue(ready["root_main_activity"]["search_visible"])

    def test_root_readiness_accepts_high_density_manager_with_switch_in_viewport(self) -> None:
        high_density_manager = b"""<hierarchy>
          <node package="dev.meomeoplayer.root" class="android.widget.FrameLayout"
                bounds="[0,0][400,225]">
            <node text="MeoMeo Root" bounds="[16,12][260,48]" />
            <node text="App permissions" bounds="[16,52][320,86]" />
            <node text="Root access" bounds="[16,104][240,140]" />
            <node class="android.widget.Switch"
                  content-desc="Root access for apps" clickable="true"
                  bounds="[320,96][384,152]" />
          </node>
        </hierarchy>"""
        ready = self.module.surface_readiness(high_density_manager, "root")
        self.assertEqual(ready["status"], "ready")
        observation = ready["root_main_activity"]
        self.assertTrue(observation["title_visible"])
        self.assertFalse(observation["search_visible"])
        self.assertTrue(observation["root_access_switch_visible"])
        self.assertEqual(observation["visible_anchors"], ["title", "root_access_switch"])

    def test_surface_readiness_rejects_stale_home_for_quick_settings(self) -> None:
        stale_home = b"""<hierarchy>
          <node package="dev.meomeoplayer.home" class="android.widget.FrameLayout"
                bounds="[0,0][1600,900]">
            <node content-desc="Search apps" clickable="true"
                  class="android.widget.LinearLayout" bounds="[512,112][1088,304]" />
          </node>
        </hierarchy>"""
        observation = self.module.surface_readiness(stale_home, "quick_settings")
        self.assertEqual(observation["status"], "not_ready")
        self.assertEqual(observation["package"], "dev.meomeoplayer.home")
        self.assertIn("com.android.systemui", observation["reason"])

    def test_surface_readiness_accepts_qs_with_clock_change_after_two_samples(self) -> None:
        first = b"""<hierarchy>
          <node package="com.android.systemui"
                resource-id="com.android.systemui:id/legacy_window_root"
                class="android.widget.FrameLayout" bounds="[0,0][1600,900]">
            <node package="com.android.systemui"
                  resource-id="com.android.systemui:id/qs_frame"
                  class="android.widget.FrameLayout" bounds="[0,128][1600,900]" />
            <node package="com.android.systemui"
                  resource-id="com.android.systemui:id/expanded_qs_scroll_view"
                  class="android.widget.ScrollView" scrollable="true"
                  bounds="[0,128][1600,660]" />
            <node package="com.android.systemui" text="3:33"
                  class="android.widget.TextView" bounds="[64,0][237,159]" />
          </node>
        </hierarchy>"""
        second = first.replace(b'text="3:33"', b'text="3:34"')

        class FakeADB:
            pass

        dump_record = {
            "compressed": True,
            "dump": {"returncode": 0, "stdout": "", "stderr": ""},
            "cat": {"returncode": 0, "stdout": "", "stderr": ""},
        }
        with mock.patch.object(
            self.module,
            "dump_hierarchy",
            side_effect=[(first, dump_record), (second, dump_record)],
        ), mock.patch.object(self.module.time, "sleep", return_value=None):
            xml, _, readiness = self.module.wait_for_surface_ready(
                FakeADB(),
                "quick_settings",
                timeout_seconds=1.0,
                max_attempts=2,
            )
        self.assertEqual(xml, second)
        self.assertEqual(readiness["status"], "ready")
        self.assertEqual(readiness["stable_samples"], 2)
        self.assertEqual(len(readiness["attempts"]), 2)

    def test_quick_settings_readiness_retries_lost_expansion_once_after_two_dumps(self) -> None:
        stale_home = b"""<hierarchy>
          <node package="dev.meomeoplayer.home" class="android.widget.FrameLayout"
                bounds="[0,0][1600,900]">
            <node content-desc="Search apps" clickable="true"
                  class="android.widget.LinearLayout" bounds="[512,112][1088,304]" />
          </node>
        </hierarchy>"""
        ready_qs = b"""<hierarchy>
          <node package="com.android.systemui"
                resource-id="com.android.systemui:id/legacy_window_root"
                class="android.widget.FrameLayout" bounds="[0,0][1600,900]">
            <node package="com.android.systemui"
                  resource-id="com.android.systemui:id/qs_frame"
                  class="android.widget.FrameLayout" bounds="[0,128][1600,900]" />
          </node>
        </hierarchy>"""
        dump_record = {
            "compressed": True,
            "dump": {"returncode": 0, "stdout": "", "stderr": ""},
            "cat": {"returncode": 0, "stdout": "", "stderr": ""},
        }
        retry_calls: list[int] = []

        def retry() -> dict[str, object]:
            retry_calls.append(1)
            return {"returncode": 0, "step": "retry_expand_quick_settings"}

        with mock.patch.object(
            self.module,
            "dump_hierarchy",
            side_effect=[
                (stale_home, dump_record),
                (stale_home, dump_record),
                (ready_qs, dump_record),
                (ready_qs, dump_record),
            ],
        ), mock.patch.object(self.module.time, "sleep", return_value=None):
            _, _, readiness = self.module.wait_for_surface_ready(
                object(),
                "quick_settings",
                retry_action=retry,
                timeout_seconds=1.0,
                max_attempts=4,
            )
        self.assertEqual(retry_calls, [1])
        self.assertTrue(readiness["retry_used"])
        self.assertTrue(any("retry_action" in attempt for attempt in readiness["attempts"]))

    def test_capture_surface_brackets_screencap_with_a_second_semantic_dump(self) -> None:
        xml = b"""<hierarchy>
          <node package="com.android.systemui"
                resource-id="com.android.systemui:id/legacy_window_root"
                class="android.widget.FrameLayout" bounds="[0,0][1600,900]">
            <node package="com.android.systemui"
                  resource-id="com.android.systemui:id/qs_frame"
                  class="android.widget.FrameLayout" bounds="[0,128][1600,900]" />
          </node>
        </hierarchy>"""
        png = valid_png()
        dump_record = {
            "compressed": True,
            "dump": {"returncode": 0, "stdout": "", "stderr": ""},
            "cat": {"returncode": 0, "stdout": "", "stderr": ""},
        }
        readiness = self.module.surface_readiness(xml, "quick_settings")
        module = self.module

        class FakeADB:
            def __init__(self) -> None:
                self.exec_calls: list[tuple[str, ...]] = []

            def exec_out(self, args, *, check=True):  # type: ignore[no-untyped-def]
                command = tuple(str(value) for value in args)
                self.exec_calls.append(command)
                return module.CommandResult(command, 0, png, b"")

        adb = FakeADB()
        with tempfile.TemporaryDirectory() as temporary, mock.patch.object(
            self.module, "assert_guest_fence", return_value=None
        ), mock.patch.object(
            self.module,
            "dump_hierarchy",
            side_effect=[(xml, dump_record)],
        ):
            result = self.module.capture_surface(
                adb,
                Path(temporary),
                "quick_settings",
                identity_before={},
                ready=(xml, dump_record, readiness),
            )
        self.assertEqual(adb.exec_calls, [("screencap", "-p")])
        self.assertEqual(result["hierarchy"]["bytes"], len(xml))
        self.assertEqual(result["screenshot"]["bytes"], len(png))
        self.assertEqual(result["readiness"]["status"], "ready")
        self.assertEqual(result["semantic_bracket"]["status"], "stable_bracket")
        self.assertFalse(result["semantic_bracket"]["same_frame_proven"])

    def test_capture_surface_marks_xml_pixel_state_transition_incomplete(self) -> None:
        before_xml = b"""<hierarchy>
          <node package="com.android.systemui"
                resource-id="com.android.systemui:id/legacy_window_root"
                class="android.widget.FrameLayout" bounds="[0,0][1600,900]">
            <node package="com.android.systemui"
                  resource-id="com.android.systemui:id/qs_frame"
                  class="android.widget.FrameLayout" bounds="[0,128][1600,900]" />
          </node>
        </hierarchy>"""
        after_xml = before_xml.replace(b"[0,128][1600,900]", b"[0,160][1600,900]")
        png = valid_png()
        dump_record = {
            "compressed": True,
            "dump": {"returncode": 0, "stdout": "", "stderr": ""},
            "cat": {"returncode": 0, "stdout": "", "stderr": ""},
        }
        module = self.module

        class FakeADB:
            def exec_out(self, args, *, check=True):  # type: ignore[no-untyped-def]
                return module.CommandResult(tuple(str(value) for value in args), 0, png, b"")

        readiness = module.surface_readiness(before_xml, "quick_settings")
        with tempfile.TemporaryDirectory() as temporary, mock.patch.object(
            module, "assert_guest_fence", return_value=None
        ), mock.patch.object(
            module,
            "dump_hierarchy",
            return_value=(after_xml, dump_record),
        ):
            result = module.capture_surface(
                FakeADB(),
                Path(temporary),
                "quick_settings",
                identity_before={},
                ready=(before_xml, dump_record, readiness),
            )
        self.assertEqual(result["status"], "incomplete")
        self.assertEqual(result["semantic_bracket"]["status"], "changed")
        self.assertFalse(result["semantic_bracket"]["signature_match"])

    def test_surface_readiness_timeout_keeps_last_package_diagnostic(self) -> None:
        stale_home = b"""<hierarchy>
          <node package="dev.meomeoplayer.home" class="android.widget.FrameLayout"
                bounds="[0,0][1600,900]" />
        </hierarchy>"""
        dump_record = {
            "compressed": True,
            "dump": {"returncode": 0, "stdout": "", "stderr": ""},
            "cat": {"returncode": 0, "stdout": "", "stderr": ""},
        }
        with mock.patch.object(
            self.module,
            "dump_hierarchy",
            side_effect=[(stale_home, dump_record)] * 3,
        ), mock.patch.object(self.module.time, "sleep", return_value=None):
            with self.assertRaises(self.module.AuditError) as context:
                self.module.wait_for_surface_ready(
                    object(),
                    "quick_settings",
                    timeout_seconds=1.0,
                    max_attempts=3,
                )
        message = str(context.exception)
        self.assertIn("surface readiness timeout", message)
        self.assertIn('"last_package": "dev.meomeoplayer.home"', message)
        self.assertIn('"attempt_count": 3', message)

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
        png = valid_png()
        self.assertEqual(self.module.png_dimensions(png), (1600, 900))
        with self.assertRaises(self.module.AuditError):
            self.module.png_dimensions(b"not-a-png")
        with self.assertRaises(self.module.AuditError):
            self.module.png_dimensions(png[:-12])
        corrupted = bytearray(png)
        corrupted[-5] ^= 0x01
        with self.assertRaises(self.module.AuditError):
            self.module.png_dimensions(bytes(corrupted))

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
        self.assertIn("surface_readiness", source)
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
