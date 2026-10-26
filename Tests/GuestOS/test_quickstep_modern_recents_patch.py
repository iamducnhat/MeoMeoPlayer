import hashlib
import importlib.util
from pathlib import Path
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
HELPER_PATH = REPO_ROOT / "GuestOS/navigation/apply-quickstep-modern-recents.py"
PATCH_PATH = REPO_ROOT / "GuestOS/navigation/quickstep-modern-recents.patch"


def load_helper():
    spec = importlib.util.spec_from_file_location("quickstep_modern_recents_helper", HELPER_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load {HELPER_PATH}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


class QuickstepModernRecentsPatchTests(unittest.TestCase):
    def test_patch_is_bounded_to_real_recents_components(self):
        patch = PATCH_PATH.read_text(encoding="utf-8")
        changed_paths = {
            line[6:]
            for line in patch.splitlines()
            if line.startswith("+++ b/")
        }
        expected = {
            "packages/apps/Launcher3/quickstep/res/values-w225dp/dimens.xml",
            "packages/apps/Launcher3/quickstep/res/values/dimens.xml",
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/MeoMeoRecentsGeometry.kt",
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/task/thumbnail/TaskContentView.kt",
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/task/thumbnail/TaskThumbnailView.kt",
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskMenuView.kt",
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskThumbnailViewDeprecated.java",
            "packages/apps/Launcher3/quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java",
            "packages/apps/Launcher3/quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java",
        }
        self.assertEqual(changed_paths, expected)
        self.assertNotIn("TouchInteractionService.java", patch)
        self.assertNotIn("RecentsActivity.java", patch)
        self.assertNotIn("FakeHome", patch)
        self.assertNotIn("static mock", patch.lower())

    def test_patch_binds_to_aosp_task_and_snapshot_paths(self):
        patch = PATCH_PATH.read_text(encoding="utf-8")
        for anchor in (
            "TaskThumbnailView.kt",
            "TaskContentView.kt",
            "TaskMenuView.kt",
            "TaskThumbnailViewDeprecated.java",
            "outline.setPath(outlinePath)",
            "canvas.restoreToCount(cornerSaveCount)",
            "clipPath(mContinuousCornerPath)",
        ):
            self.assertIn(anchor, patch)
        # The patch is intentionally small. The native TaskView/RecentsView
        # launch, dismiss, switch, and snapshot callbacks remain untouched;
        # their source paths are excluded from the changed-path set above.

    def test_source_receipt_and_shared_geometry_hashes_match(self):
        helper = load_helper()
        self.assertEqual(
            sha256_bytes(PATCH_PATH.read_bytes()), helper.PATCH_SHA256
        )
        for relative, expected in helper.SHARED_UI_FILES.items():
            source = REPO_ROOT / relative
            self.assertTrue(source.is_file(), source)
            self.assertEqual(sha256_bytes(source.read_bytes()), expected)
        target_paths = set(helper.SOURCE_FILES)
        self.assertEqual(
            target_paths,
            {
                Path("quickstep/res/values/dimens.xml"),
                Path("quickstep/res/values-w225dp/dimens.xml"),
                Path("quickstep/src/com/android/quickstep/MeoMeoRecentsGeometry.kt"),
                Path("quickstep/src/com/android/quickstep/task/thumbnail/TaskContentView.kt"),
                Path("quickstep/src/com/android/quickstep/task/thumbnail/TaskThumbnailView.kt"),
                Path("quickstep/src/com/android/quickstep/views/TaskMenuView.kt"),
                Path("quickstep/src/com/android/quickstep/views/TaskThumbnailViewDeprecated.java"),
                Path("quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"),
                Path("quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"),
            },
        )
        for expected in helper.SOURCE_FILES.values():
            self.assertTrue(expected["after"])
            if expected["before"] is None:
                self.assertIsNone(expected["blob_sha1"])
            else:
                self.assertTrue(expected["blob_sha1"])

    def test_compact_policy_is_adaptive_without_font_scale_mutation(self):
        patch = PATCH_PATH.read_text(encoding="utf-8")
        self.assertIn("COMPACT_MAX_WIDTH_DP = 225", patch)
        self.assertIn("ACCESSIBILITY_FONT_SCALE = 1.5f", patch)
        self.assertIn("screenWidthDp in 1..COMPACT_MAX_WIDTH_DP", patch)
        self.assertIn("fontScale >= ACCESSIBILITY_FONT_SCALE", patch)
        self.assertIn("optionLayout.orientation = LinearLayout.VERTICAL", patch)
        self.assertIn("optionText.maxLines = 2", patch)
        self.assertIn("taskName.maxLines = 2", patch)
        self.assertNotIn("fontScale =", patch)
        self.assertNotIn("fontScale = 1", patch)
        self.assertIn("values-w225dp", patch)

    def test_outline_changes_are_component_scoped_and_guard_zero_scale(self):
        patch = PATCH_PATH.read_text(encoding="utf-8")
        self.assertIn("maxOf(0.001f, minOf(abs(scaleX), abs(scaleY)))", patch)
        self.assertIn("max(0.001f, minOf(abs(scaleX), abs(scaleY)))", patch)
        self.assertIn("Math.max(0.001f", patch)
        self.assertNotIn("DecorView", patch)
        self.assertNotIn("setContentView", patch)

    def test_state_contract_accepts_only_absent_base_or_exact_after(self):
        helper = load_helper()
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "new-source"
            expected = {"before": None, "after": "after-hash"}
            self.assertEqual(helper.state_for(path, expected), "base")
            path.write_bytes(b"unknown")
            with self.assertRaises(helper.PatchError):
                helper.state_for(path, expected)


if __name__ == "__main__":
    unittest.main()
