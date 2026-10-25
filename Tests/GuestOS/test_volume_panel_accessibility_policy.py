from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "GuestOS/systemui/patch-volume-panel.py"


def load_patcher():
    spec = importlib.util.spec_from_file_location("patch_volume_panel", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def fixture_sources() -> tuple[bytes, bytes]:
    root = b"""package sample

import androidx.compose.ui.Modifier
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle

@Composable
fun VolumePanelRoot(viewModel: Any, modifier: Modifier = Modifier) {
    val components by viewModel.componentsLayout.collectAsStateWithLifecycle()

    with(VolumePanelComposeScope(state)) {
        Column(modifier = modifier) {
            if (isPortrait || isLargeScreen) {
                VerticalVolumePanelContent(layout = layout)
            } else {
                HorizontalVolumePanelContent(layout = layout)
            }
        }
    }
}
"""
    media = b"""package sample

import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.height
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

fun MediaOutput() {
    Expandable(
        modifier =
                Modifier.fillMaxWidth().height(80.dp).semantics {
            liveRegion = LiveRegionMode.Polite
        },
    ) { _ ->
            Row(modifier = Modifier, verticalAlignment = Alignment.CenterVertically) {
                ConnectedDeviceText()
                ConnectedDeviceIcon()
            }
    }
}

fun IconFixture() {
                Modifier.padding(16.dp).fillMaxHeight().aspectRatio(1f).motionTestValues {
                }
}
"""
    return root, media


def configure_fixture(module, tmp_path: Path) -> tuple[Path, Path]:
    root, media = fixture_sources()
    root_path = tmp_path / module.ROOT_RELATIVE
    media_path = tmp_path / module.MEDIA_OUTPUT_RELATIVE
    root_path.parent.mkdir(parents=True)
    media_path.parent.mkdir(parents=True)
    root_path.write_bytes(root)
    media_path.write_bytes(media)
    root_after = module.patched_root(root)
    media_after = module.patched_media_output(media)
    module.ROOT_BASE_SHA256 = hashlib.sha256(root).hexdigest()
    module.ROOT_PATCHED_SHA256 = hashlib.sha256(root_after).hexdigest()
    module.MEDIA_OUTPUT_BASE_SHA256 = hashlib.sha256(media).hexdigest()
    module.MEDIA_OUTPUT_PATCHED_SHA256 = hashlib.sha256(media_after).hexdigest()
    return root_path, media_path


class VolumePanelAccessibilityPolicyTests(unittest.TestCase):
    def test_patch_is_idempotent_and_preserves_normal_layout_contract(self) -> None:
        module = load_patcher()
        with tempfile.TemporaryDirectory() as directory:
            root_path, media_path = configure_fixture(module, Path(directory))

            first = module.patch_tree(Path(directory))
            self.assertEqual(first["status"], "applied")
            self.assertTrue(first["design"]["normal_font_scale_layout_unchanged"])
            self.assertIn("LocalDensity.current.fontScale", root_path.read_text())
            self.assertIn("fontScale > 1f", root_path.read_text())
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
