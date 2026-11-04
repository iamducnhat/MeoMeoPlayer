from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "GuestOS/systemui/patch-volume-panel.py"
FIXTURE_ROOT = Path(__file__).resolve().parent / "fixtures" / "android-16.0.0_r4"
ROOT_FIXTURE = (
    FIXTURE_ROOT
    / "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
    / "volume/panel/ui/composable/VolumePanelRoot.kt"
)
MEDIA_OUTPUT_FIXTURE = (
    FIXTURE_ROOT
    / "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
    / "volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
)


def load_patcher():
    spec = importlib.util.spec_from_file_location("patch_volume_panel", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def fixture_sources() -> tuple[bytes, bytes]:
    root = ROOT_FIXTURE.read_bytes()
    media = MEDIA_OUTPUT_FIXTURE.read_bytes()
    return root, media


def configure_fixture(module, tmp_path: Path) -> tuple[Path, Path]:
    root, media = fixture_sources()
    root_path = tmp_path / module.ROOT_RELATIVE
    media_path = tmp_path / module.MEDIA_OUTPUT_RELATIVE
    root_path.parent.mkdir(parents=True)
    media_path.parent.mkdir(parents=True)
    root_path.write_bytes(root)
    media_path.write_bytes(media)
    assert module.sha256_bytes(root) == module.ROOT_BASE_SHA256
    assert module.sha256_bytes(media) == module.MEDIA_OUTPUT_BASE_SHA256
    return root_path, media_path


class VolumePanelAccessibilityPolicyTests(unittest.TestCase):
    def test_fixtures_are_full_pinned_aosp_sources(self) -> None:
        root, media = fixture_sources()
        self.assertGreater(len(root), 3000)
        self.assertGreater(len(media), 10000)
        self.assertIn(b"private fun VolumePanelComposeScope.Components", root)
        self.assertIn(b"class MediaOutputComponent", media)

    def test_patch_is_idempotent_and_preserves_normal_layout_contract(self) -> None:
        module = load_patcher()
        with tempfile.TemporaryDirectory() as directory:
            root_path, media_path = configure_fixture(module, Path(directory))

            first = module.patch_tree(Path(directory))
            self.assertEqual(first["status"], "applied")
            self.assertTrue(first["design"]["normal_font_scale_layout_unchanged"])
            self.assertIn("LocalDensity.current.fontScale", root_path.read_text())
            self.assertIn("fontScale > 1f", root_path.read_text())
            self.assertNotIn(
                "val fontScale = LocalDensity.current.fontScale",
                root_path.read_text(),
            )
            self.assertIn(
                "Row(\n                modifier = Modifier.fillMaxWidth()",
                media_path.read_text(),
            )
            self.assertIn("heightIn(min = 80.dp)", media_path.read_text())
            self.assertIn("size(48.dp)", media_path.read_text())
            root_after = root_path.read_bytes()
            media_after = media_path.read_bytes()

            second = module.patch_tree(Path(directory))
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(root_path.read_bytes(), root_after)
            self.assertEqual(media_path.read_bytes(), media_after)


    def test_mixed_or_modified_source_is_rejected_before_writes(self) -> None:
        module = load_patcher()
        with tempfile.TemporaryDirectory() as directory:
            root_path, media_path = configure_fixture(module, Path(directory))
            module.patch_tree(Path(directory))
            root_patched = root_path.read_bytes()
            media_patched = media_path.read_bytes()

            media_path.write_bytes(media_patched + b"\n// unrelated edit\n")
            with self.assertRaisesRegex(module.PatchError, "differs from both"):
                module.patch_tree(Path(directory))
            self.assertEqual(root_path.read_bytes(), root_patched)


    def test_symlinked_source_is_rejected(self) -> None:
        module = load_patcher()
        with tempfile.TemporaryDirectory() as directory:
            root_path, media_path = configure_fixture(module, Path(directory))
            target = Path(directory) / "root-target.kt"
            target.write_bytes(root_path.read_bytes())
            root_path.unlink()
            root_path.symlink_to(target)
            with self.assertRaisesRegex(module.PatchError, "not a regular file"):
                module.patch_tree(Path(directory))
            self.assertEqual(media_path.read_bytes(), fixture_sources()[1])


if __name__ == "__main__":
    unittest.main()
