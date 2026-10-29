#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

SCRIPT_PATH = Path(__file__).with_name("apply-system-apps-ui-patches.py")
REPO_ROOT = SCRIPT_PATH.parents[2]
spec = importlib.util.spec_from_file_location("system_app_ui_patches", SCRIPT_PATH)
if spec is None or spec.loader is None:
    raise RuntimeError("cannot load patch helper")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

DESKCLOCK_ANDROID_BP = '''package {
    // http://go/android-license-faq
    default_applicable_licenses: ["Android-Apache-2.0"],
}

android_app {
    name: "DeskClock",
    resource_dirs: ["res"],
    sdk_version: "current",
    target_sdk_version: "30",
    overrides: [
        "AlarmClock",
    ],
    srcs: [
        "src/**/*.kt",
        "gen/**/*.java",
    ],
    product_specific: true,
    static_libs: [
        "androidx.annotation_annotation",
        "androidx.collection_collection",
        "androidx.arch.core_core-common",
        "androidx.lifecycle_lifecycle-common",
        "com.google.android.material_material",
        "androidx.lifecycle_lifecycle-runtime",
        "androidx.percentlayout_percentlayout",
        "androidx.transition_transition",
        "androidx.core_core",
        "androidx.legacy_legacy-support-core-ui",
        "androidx.media_media",
        "androidx.legacy_legacy-support-v13",
        "androidx.preference_preference",
        "androidx.appcompat_appcompat",
        "androidx.gridlayout_gridlayout",
        "androidx.recyclerview_recyclerview",
    ],

    aaptflags: ["--legacy"],
}
'''.encode()


class SystemAppUiPatchTests(unittest.TestCase):
    def test_shared_inventory_and_licensed_assets_are_pinned(self):
        shared = module.shared_root_from(type("Args", (), {"shared_ui_root": None})())
        self.assertEqual(module.verify_shared_sources(shared), module.SHARED_UI_SHA256)
        self.assertEqual(module.verify_assets(), module.ASSET_SHA256)

    def test_component_bindings_leave_activity_roots_unmodified(self):
        root = REPO_ROOT / "GuestOS/device/meomeo/meomeo_arm64/overlay/packages/apps"
        ns = "{http://schemas.android.com/apk/res/android}"
        # The activity roots deliberately remain upstream edge-to-edge layouts.
        for app, layout in (("DeskClock", "desk_clock.xml"),
                            ("DocumentsUI", "fixed_layout.xml"),
                            ("DocumentsUI", "drawer_layout.xml")):
            self.assertFalse(
                (root / app / "res/layout" / layout).exists(),
                f"root layout must not be copied into the overlay: {app}/{layout}",
            )
        for layout in root.glob("*/res/layout/*.xml"):
            text = layout.read_text()
            self.assertNotIn("clipToOutline", text, layout)
            self.assertNotIn("meomeo_clock_surface", text, layout)
            self.assertNotIn("meomeo_documents_surface", text, layout)

        clock = ET.parse(root / "DeskClock/res/drawable/bg_circle_white.xml").getroot()
        self.assertEqual(clock.attrib["class"],
                         "com.android.deskclock.MeoMeoAlarmActionDrawable")
        self.assertNotIn(ns + "tint", clock.attrib)

        panel = ET.parse(
            root / "DocumentsUI/res/flag(com.android.documentsui.flags.use_material3)"
            / "drawable/bottom_sheet_dialog_background_m3.xml"
        ).getroot()
        items = panel.findall("item")
        self.assertEqual(len(items), 2)
        self.assertEqual(items[0].attrib[ns + "bottom"],
                         "@*com.android.documentsui:dimen/bottom_sheet_dialog_radius")
        self.assertEqual(items[1].attrib[ns + "top"],
                         "@*com.android.documentsui:dimen/bottom_sheet_dialog_radius")
        drawable = items[0].find("drawable")
        self.assertIsNotNone(drawable)
        self.assertEqual(drawable.attrib["class"],
                         "com.android.documentsui.MeoMeoBottomSheetDrawable")
        self.assertNotIn(ns + "tint", drawable.attrib)
        color = items[1].find("color")
        self.assertIsNotNone(color)
        self.assertEqual(color.attrib[ns + "color"],
                         "?documentsuiprv:attr/colorSurfaceContainerLow")

        for app, icon in (("DeskClock", "ic_launcher_alarmclock.xml"),
                          ("DocumentsUI", "ic_app_icon.xml")):
            icon_root = ET.parse(root / app / ("res/mipmap-anydpi-v26" if app == "DeskClock" else "res/mipmap-anydpi") / icon).getroot()
            self.assertEqual(icon_root.find("background").attrib[ns + "drawable"],
                             "@color/meomeo_clock_icon_background" if app == "DeskClock" else "@color/app_icon_background")
            foreground = icon_root.find("foreground").attrib[ns + "drawable"]
            self.assertTrue(foreground.startswith("@drawable/"))

    def test_vectors_are_exact_phosphor_paths_with_license(self):
        root = REPO_ROOT / "GuestOS/device/meomeo/meomeo_arm64/overlay/packages/apps"
        assets = module.assets_root()
        for app, vector, asset in (("DeskClock", "meomeo_clock_icon_foreground.xml", "clock-regular.svg"),
                                   ("DocumentsUI", "meomeo_files_icon_foreground.xml", "folder-simple-regular.svg")):
            svg = ET.parse(assets / asset).getroot()
            expected_path = svg.find("{http://www.w3.org/2000/svg}path").attrib["d"]
            vector_root = ET.parse(root / app / "res/drawable" / vector).getroot()
            path = vector_root.find("group/path")
            self.assertIsNotNone(path)
            self.assertEqual(path.attrib["{http://schemas.android.com/apk/res/android}pathData"], expected_path)
        self.assertIn("MIT License", (assets / "LICENSE").read_text())

    def test_patch_hashes_and_destinations_are_pinned(self):
        for app, expected in module.PATCH_SHA256.items():
            patch = module.patch_root() / ("deskclock-meomeoui.patch" if app == "DeskClock" else "documentsui-meomeoui.patch")
            self.assertEqual(module.sha256_file(patch), expected)
            self.assertEqual(
                module.expected_status_paths(app),
                {"src/dev/meomeoplayer/ui/" + name for name in module.SHARED_UI_SHA256}
                | {module.APP_WRAPPER_FILES[app]}
                | ({"Android.bp"} if app == "DeskClock" else set()),
            )

    def test_component_wrappers_resolve_typed_colors_and_explicit_radius(self):
        desk_wrapper = (module.wrappers_root() / "DeskClock" / module.APP_WRAPPER_FILES["DeskClock"]).read_text()
        self.assertIn("resources.getColor(android.R.color.white, theme)", desk_wrapper)
        self.assertIn("MeoMeoContinuousCornerDrawable.create", desk_wrapper)
        self.assertIn("Color.TRANSPARENT, 0f", desk_wrapper)
        self.assertIn("setTintList", desk_wrapper)

        docs_wrapper = (module.wrappers_root() / "DocumentsUI" / module.APP_WRAPPER_FILES["DocumentsUI"]).read_text()
        self.assertIn("colorSurfaceContainerLow", docs_wrapper)
        self.assertIn("R.dimen.bottom_sheet_dialog_radius", docs_wrapper)
        self.assertIn("resources.getDimension(radiusId)", docs_wrapper)
        self.assertIn("MeoMeoContinuousCornerDrawable.create", docs_wrapper)
        self.assertIn("Color.TRANSPARENT, 0f", docs_wrapper)
        self.assertIn("setTintList", docs_wrapper)

        for app in ("DeskClock", "DocumentsUI"):
            self.assertEqual(
                module.sha256_file(module.wrappers_root() / app / module.APP_WRAPPER_FILES[app]),
                module.APP_WRAPPER_SHA256[app],
            )

    def _fixture_repo(self, app: str) -> Path:
        root = Path(tempfile.mkdtemp(prefix="meomeo-ui-patch-test-"))
        (root / "Android.bp").write_bytes(DESKCLOCK_ANDROID_BP if app == "DeskClock" else b"package { default_applicable_licenses: [\"Android-Apache-2.0\"], }\n")
        subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
        subprocess.run(["git", "-C", str(root), "config", "user.email", "test@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(root), "config", "user.name", "test"], check=True)
        subprocess.run(["git", "-C", str(root), "add", "Android.bp"], check=True)
        subprocess.run(["git", "-C", str(root), "commit", "-qm", "fixture"], check=True)
        return root

    def _applied_deskclock_fixture(self) -> tuple[Path, Path, str]:
        """Create an actual Git fixture in the post-patch, dirty-worktree state."""
        aosp_root = Path(tempfile.mkdtemp(prefix="meomeo-ui-status-test-"))
        project = aosp_root / "packages/apps/DeskClock"
        project.mkdir(parents=True)
        bp = project / "Android.bp"
        bp.write_bytes(DESKCLOCK_ANDROID_BP)
        subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
        subprocess.run(["git", "-C", str(project), "config", "user.email", "test@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(project), "config", "user.name", "test"], check=True)
        subprocess.run(["git", "-C", str(project), "add", "Android.bp"], check=True)
        subprocess.run(["git", "-C", str(project), "commit", "-qm", "fixture"], check=True)
        revision = subprocess.check_output(
            ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
        ).strip()

        # Leave Android.bp modified in the worktree, then materialize the
        # exact pinned source files as untracked files, matching git apply's
        # state after the reviewed patch has been applied.
        bp.write_bytes(
            DESKCLOCK_ANDROID_BP.replace(
                b'    srcs: [\n        "src/**/*.kt",',
                b'    srcs: [\n        "src/**/*.java",\n        "src/**/*.kt",',
            )
        )
        shared = module.shared_root_from(type("Args", (), {"shared_ui_root": None})())
        for relative, source in (
            *(
                (Path("src/dev/meomeoplayer/ui") / name, shared / name)
                for name in module.SHARED_UI_SHA256
            ),
            (
                Path(module.APP_WRAPPER_FILES["DeskClock"]),
                module.wrappers_root() / "DeskClock" / module.APP_WRAPPER_FILES["DeskClock"],
            ),
        ):
            destination = project / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, destination)
        return aosp_root, project, revision

    def test_modified_android_bp_first_porcelain_entry_is_accepted(self):
        aosp_root, project, revision = self._applied_deskclock_fixture()
        try:
            patch = module.patch_root() / "deskclock-meomeoui.patch"
            with mock.patch.dict(module.AOSP_REVISIONS, {"DeskClock": revision}):
                state = module.validate_project_state(aosp_root, "DeskClock", patch,
                                                     module.shared_root_from(type("Args", (), {"shared_ui_root": None})()))
            self.assertEqual(state["source_state"], "applied")
            self.assertIn(" M Android.bp", state["status_lines"])
            self.assertIn("Android.bp", module.porcelain_status_paths(state["status_lines"]))
        finally:
            shutil.rmtree(aosp_root)

    def test_unrelated_dirty_file_is_still_rejected(self):
        aosp_root, project, revision = self._applied_deskclock_fixture()
        try:
            unrelated = project / "Unexpected.java"
            unrelated.write_text("class Unexpected {}\n")
            patch = module.patch_root() / "deskclock-meomeoui.patch"
            with mock.patch.dict(module.AOSP_REVISIONS, {"DeskClock": revision}):
                with self.assertRaisesRegex(module.PatchError, "Unexpected.java"):
                    module.validate_project_state(
                        aosp_root, "DeskClock", patch,
                        module.shared_root_from(type("Args", (), {"shared_ui_root": None})()),
                    )
        finally:
            shutil.rmtree(aosp_root)

    def test_applied_source_hash_mismatch_is_still_rejected(self):
        aosp_root, project, revision = self._applied_deskclock_fixture()
        try:
            corrupted = project / "src/dev/meomeoplayer/ui/MeoMeoColorMath.java"
            corrupted.write_text(corrupted.read_text() + "// changed\n")
            patch = module.patch_root() / "deskclock-meomeoui.patch"
            with mock.patch.dict(module.AOSP_REVISIONS, {"DeskClock": revision}):
                with self.assertRaisesRegex(module.PatchError, "applied source differs"):
                    module.validate_project_state(
                        aosp_root, "DeskClock", patch,
                        module.shared_root_from(type("Args", (), {"shared_ui_root": None})()),
                    )
        finally:
            shutil.rmtree(aosp_root)

    def test_each_patch_applies_to_pinned_source_fixture_and_embeds_shared_bytes(self):
        shared = module.shared_root_from(type("Args", (), {"shared_ui_root": None})())
        for app in ("DeskClock", "DocumentsUI"):
            project = self._fixture_repo(app)
            try:
                patch = module.patch_root() / ("deskclock-meomeoui.patch" if app == "DeskClock" else "documentsui-meomeoui.patch")
                module.validate_patch_payload(project, app, patch, shared)
            finally:
                for path in sorted(project.rglob("*"), reverse=True):
                    if path.is_file() or path.is_symlink():
                        path.unlink()
                    elif path.is_dir():
                        path.rmdir()
                project.rmdir()


if __name__ == "__main__":
    unittest.main()
