#!/usr/bin/env python3
import importlib.util
import contextlib
import hashlib
import io
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).with_name("apply-system-apps-modernization.py")
spec = importlib.util.spec_from_file_location(
    "system_apps_modernization", SCRIPT
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

class ModernizationHelperTest(unittest.TestCase):
    def _fixture_aosp(self, root: Path):
        aosp = root / "aosp"
        revisions = {}
        preimages = {}
        for app in module.ALLOWED_APP_ROOTS:
            project = aosp / "packages/apps" / app
            project.mkdir(parents=True)
            (project / "Android.bp").write_text("base Android.bp\n")
            for relative in sorted(
                key.split("/", 1)[1]
                for key in module.PREIMAGE_EXPECTED
                if key.startswith(app + "/")
            ):
                path = project / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                content = f"fixture:{app}:{relative}\n".encode()
                path.write_bytes(content)
                preimages[f"{app}/{relative}"] = hashlib.sha256(content).hexdigest()
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(project), "config", "user.name", "test"], check=True)
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(["git", "-C", str(project), "commit", "-qm", "fixture"], check=True)
            revisions[app] = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
        flag = (
            aosp
            / "build/release/aconfig/bp4a/com.android.documentsui.flags"
            / "use_material3_flag_values.textproto"
        )
        flag.parent.mkdir(parents=True, exist_ok=True)
        flag.write_text("state: ENABLED\n")
        return aosp, revisions, preimages

    def test_overlay_is_resource_only_and_xml_is_parseable(self):
        failures = module.verify_overlay(module.OVERLAY_ROOT)
        self.assertEqual([], failures, "\\n".join(failures))
        for path in module.overlay_files(module.OVERLAY_ROOT):
            self.assertIn("/res/", path.as_posix())

    def test_documentsui_rro_qualifies_private_target_resources(self):
        """Keep the DocumentsUI overlay linkable in its generated RRO namespace.

        A generated RRO does not inherit the target app's package namespace for
        unqualified references.  The overlay therefore has to use AAPT2's
        private framework/target namespaces while retaining the upstream M3
        resources and styles.
        """
        root = module.OVERLAY_ROOT / "DocumentsUI/res"
        for relative in ("values/themes.xml", "values-night/themes.xml"):
            tree = ET.parse(root / relative)
            items = {
                item.attrib["name"]: (item.text or "").strip()
                for item in tree.findall("./style[@name='DocumentsTheme']/item")
            }
            self.assertEqual(
                "@*android:color/ripple_material_light",
                items["android:colorControlHighlight"],
            )
            self.assertEqual(
                "@*com.android.documentsui:drawable/list_divider",
                items["android:listDivider"],
            )

        styles_path = (
            root
            / "flag(com.android.documentsui.flags.use_material3)"
            / "values/styles_m3.xml"
        )
        tree = ET.parse(styles_path)
        resources = tree.getroot()
        self.assertIn(
            'xmlns:documentsuiprv="http://schemas.android.com/apk/prv/res/com.android.documentsui"',
            styles_path.read_text(),
        )
        styles = {style.attrib["name"]: style for style in resources.findall("style")}
        target_parents = {
            "SearchChipItemStyle": "@*com.android.documentsui:style/Widget.Material3.Chip.Filter",
            "ThumbnailCardViewStyle": "@*com.android.documentsui:style/Widget.Material3.CardView.Outlined",
            "MaterialButtonM3": "@*com.android.documentsui:style/Widget.Material3.Button.UnelevatedButton",
            "MaterialTonalButton": "@*com.android.documentsui:style/Widget.Material3.Button.TonalButton",
            "MaterialOutlinedButtonM3": "@*com.android.documentsui:style/Widget.Material3.Button.OutlinedButton",
        }
        for name, parent in target_parents.items():
            self.assertEqual(parent, styles[name].attrib["parent"])

        chip_items = {
            item.attrib["name"]: (item.text or "").strip()
            for item in styles["SearchChipItemStyle"].findall("item")
        }
        self.assertEqual(
            "@*com.android.documentsui:color/search_chip_background_color_m3",
            chip_items["documentsuiprv:chipBackgroundColor"],
        )
        self.assertEqual(
            "@*com.android.documentsui:color/search_chip_stroke_color_m3",
            chip_items["documentsuiprv:chipStrokeColor"],
        )

        for style_name in (
            "MeoMeoChipShape",
            "MeoMeoCardShape",
            "MeoMeoControlShape",
        ):
            for item in styles[style_name].findall("item"):
                self.assertTrue(
                    item.attrib["name"].startswith("documentsuiprv:"),
                    (style_name, item.attrib["name"]),
                )

        for style_name in (
            "SearchChipItemStyle",
            "ThumbnailCardViewStyle",
            "ListThumbnailCardViewStyle",
            "MaterialButtonM3",
            "MaterialTonalButton",
            "MaterialOutlinedButtonM3",
        ):
            for item in styles[style_name].findall("item"):
                name = item.attrib["name"]
                if not name.startswith("android:"):
                    self.assertTrue(name.startswith("documentsuiprv:"), (style_name, name))

        for style_name in (
            "MaterialButtonM3",
            "MaterialTonalButton",
            "MaterialOutlinedButtonM3",
        ):
            text_appearance = next(
                item.text.strip()
                for item in styles[style_name].findall("item")
                if item.attrib["name"] == "android:textAppearance"
            )
            self.assertEqual(
                "@*com.android.documentsui:style/MaterialButtonTextAppearanceM3",
                text_appearance,
            )

        search_text_appearance = next(
            item.text.strip()
            for item in styles["SearchChipItemStyle"].findall("item")
            if item.attrib["name"] == "android:textAppearance"
        )
        self.assertEqual(
            "@*com.android.documentsui:style/SearchChipTextM3",
            search_text_appearance,
        )
        overlay_text = styles_path.read_text()
        self.assertNotIn('android:textAppearance">@style/MaterialButtonTextAppearanceM3', overlay_text)
        self.assertNotIn('android:textAppearance">@style/SearchChipTextM3', overlay_text)

        bottom_sheet_path = (
            root
            / "flag(com.android.documentsui.flags.use_material3)"
            / "drawable/bottom_sheet_dialog_background_m3.xml"
        )
        bottom_sheet_text = bottom_sheet_path.read_text()
        self.assertIn(
            'xmlns:documentsuiprv="http://schemas.android.com/apk/prv/res/com.android.documentsui"',
            bottom_sheet_text,
        )
        bottom_sheet = ET.parse(bottom_sheet_path).getroot()
        android_namespace = "{http://schemas.android.com/apk/res/android}"
        items = bottom_sheet.findall("item")
        self.assertEqual(2, len(items))
        self.assertEqual(
            "@*com.android.documentsui:dimen/bottom_sheet_dialog_radius",
            items[0].attrib[android_namespace + "bottom"],
        )
        self.assertEqual(
            "@*com.android.documentsui:dimen/bottom_sheet_dialog_radius",
            items[1].attrib[android_namespace + "top"],
        )
        color = items[1].find("color")
        self.assertIsNotNone(color)
        self.assertEqual(
            "?documentsuiprv:attr/colorSurfaceContainerLow",
            color.attrib[android_namespace + "color"],
        )

    def test_deskclock_rro_qualifies_private_target_resources(self):
        """Keep the DeskClock overlay linkable in its generated RRO namespace."""
        root = module.OVERLAY_ROOT / "DeskClock/res"
        private_namespace = (
            'xmlns:deskclockprv="http://schemas.android.com/apk/prv/res/com.android.deskclock"'
        )
        expected_theme_items = {
            "android:colorBackgroundFloating": "?deskclockprv:attr/colorBackgroundFloating",
            "android:popupTheme": "?deskclockprv:attr/popupTheme",
            "android:timePickerStyle": "@*com.android.deskclock:style/Widget.TimePicker",
            "deskclockprv:imageButtonStyle": "@*com.android.deskclock:style/Widget.ImageButton",
            "deskclockprv:popupTheme": "@*com.android.deskclock:style/ThemeOverlay.Popup",
        }
        target_attribute_items = {
            "deskclockprv:colorAccent",
            "deskclockprv:colorBackgroundFloating",
            "deskclockprv:colorControlActivated",
            "deskclockprv:colorControlNormal",
            "deskclockprv:colorPrimary",
            "deskclockprv:colorPrimaryDark",
        }
        for relative in ("values/themes.xml", "values-night/themes.xml"):
            path = root / relative
            text = path.read_text()
            self.assertIn(private_namespace, text)
            tree = ET.parse(path)
            theme = tree.find("./style[@name='Theme.DeskClock']")
            self.assertIsNotNone(theme)
            self.assertEqual(
                "@*com.android.deskclock:style/Theme.AppCompat.NoActionBar",
                theme.attrib["parent"],
            )
            items = {
                item.attrib["name"]: (item.text or "").strip()
                for item in theme.findall("item")
            }
            for name, value in expected_theme_items.items():
                self.assertEqual(value, items[name], (relative, name))
            self.assertTrue(target_attribute_items.issubset(items), relative)
            self.assertTrue(
                all(name.startswith("android:") or name.startswith("deskclockprv:")
                    for name in items),
                relative,
            )

        styles_path = root / "values/styles.xml"
        styles = ET.parse(styles_path).getroot()
        tab = styles.find("./style[@name='TextAppearance.Tab']")
        self.assertIsNotNone(tab)
        self.assertEqual(
            "@*com.android.deskclock:style/TextAppearance.Design.Tab",
            tab.attrib["parent"],
        )

    def test_expected_provenance_is_pinned(self):
        provenance = json.loads(
            (
                SCRIPT.parent
                / "system-apps-modernization.provenance.json"
            ).read_text()
        )
        self.assertEqual("resource_overlay_only", provenance["status"])
        self.assertFalse(provenance["source_patch"]["applied"])
        self.assertEqual(
            module.DESKCLOCK_REVISION,
            provenance["projects"]["packages/apps/DeskClock"]["revision"],
        )
        self.assertEqual(
            module.DOCUMENTSUI_REVISION,
            provenance["projects"]["packages/apps/DocumentsUI"]["revision"],
        )

    def test_unknown_overlay_root_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            allowed = root / "DeskClock/res/values"
            allowed.mkdir(parents=True)
            (allowed / "colors.xml").write_text("<resources/>")
            unexpected = root / "unexpected"
            unexpected.mkdir()
            (unexpected / "source.java").write_text(
                "class NotAllowed {}"
            )
            failures = module.verify_overlay(root)
            self.assertTrue(
                any("outside allowed" in failure for failure in failures)
            )

    def test_preimage_manifest_requires_exactly_eight_pinned_entries(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "preimages.json"
            for value in ([], [next(iter(module.PREIMAGE_EXPECTED.items()))]):
                path.write_text(json.dumps(value))
                failures, entries = module._manifest_failures(path)
                self.assertEqual([], entries)
                self.assertTrue(
                    any("exactly 8 pinned entries" in failure for failure in failures),
                    failures,
                )

    def test_unknown_dirty_source_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory)
            failures = module._validate_known_ui_dirty_paths(
                "DeskClock", project, " M src/com/android/deskclock/Unexpected.java"
            )
            self.assertEqual(
                ["DeskClock: unexpected dirty source path: src/com/android/deskclock/Unexpected.java"],
                failures,
            )

    def test_cli_accepts_exact_ui_patch_dirty_state_and_writes_parseable_json(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            aosp, revisions, preimages = self._fixture_aosp(root)
            synthetic_ui = {
                "DeskClock": {"Android.bp": "", "src/com/android/deskclock/Ui.java": ""},
                "DocumentsUI": {"src/com/android/documentsui/Ui.java": ""},
            }
            desk_bp = aosp / "packages/apps/DeskClock/Android.bp"
            desk_bp.write_text("patched Android.bp\n")
            synthetic_ui["DeskClock"]["Android.bp"] = hashlib.sha256(desk_bp.read_bytes()).hexdigest()
            for app, relative in (
                ("DeskClock", "src/com/android/deskclock/Ui.java"),
                ("DocumentsUI", "src/com/android/documentsui/Ui.java"),
            ):
                path = aosp / "packages/apps" / app / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(f"class {app}Ui {{}}\n")
                synthetic_ui[app][relative] = hashlib.sha256(path.read_bytes()).hexdigest()
            manifest = root / "preimages.json"
            manifest.write_text(
                json.dumps(
                    [{"path": key, "sha256": value} for key, value in preimages.items()],
                    indent=2,
                )
                + "\n"
            )
            report = root / "report.json"
            argv = [
                str(SCRIPT),
                "--aosp-root", str(aosp),
                "--preimage-manifest", str(manifest),
                "--overlay-root", str(module.OVERLAY_ROOT),
                "--apply",
                "--report", str(report),
            ]
            stdout = io.StringIO()
            with mock.patch.object(module, "PREIMAGE_EXPECTED", preimages), \
                    mock.patch.object(module, "DESKCLOCK_REVISION", revisions["DeskClock"]), \
                    mock.patch.object(module, "DOCUMENTSUI_REVISION", revisions["DocumentsUI"]), \
                    mock.patch.object(module, "UI_PATCH_ALLOWED_DIRTY", synthetic_ui), \
                    mock.patch.object(sys, "argv", argv), \
                    contextlib.redirect_stdout(stdout):
                self.assertEqual(0, module.main())
            raw = report.read_bytes()
            self.assertTrue(raw.endswith(b"\n"))
            self.assertNotIn(b"\\n", raw)
            parsed = json.loads(raw)
            self.assertEqual([], parsed["failures"])
            self.assertTrue(parsed["staged_destination"].endswith("device/meomeo/meomeo_arm64/overlay/packages/apps"))

if __name__ == "__main__":
    unittest.main()
