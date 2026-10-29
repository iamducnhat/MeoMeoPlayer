from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-continuous-corners-patch.py"
VOLUME_HELPER = ROOT / "GuestOS/systemui/patch-volume-panel.py"
COMPACT_HELPER = ROOT / "GuestOS/systemui/apply-compact-notification-width-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch"
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json"
GEOMETRY = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"
PATH_ADAPTER = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"


def load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load module: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_helper():
    return load_module(HELPER, "continuous_corners_patch")


def init_project(root: Path, files: dict[str, bytes]) -> tuple[Path, str]:
    project = root / "frameworks/base"
    for relative, data in files.items():
        path = project / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
    subprocess.run(
        ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
        check=True,
    )
    subprocess.run(
        ["git", "-C", str(project), "config", "user.name", "Pinned AOSP fixture"],
        check=True,
    )
    subprocess.run(["git", "-C", str(project), "add", "."], check=True)
    subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "r4 fixture"], check=True)
    revision = subprocess.check_output(
        ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
    ).strip()
    return project, revision


def synthetic_patch() -> bytes:
    return (
        b"diff --git a/frameworks/base/packages/SystemUI/CornerOne.java "
        b"b/frameworks/base/packages/SystemUI/CornerOne.java\n"
        b"--- a/frameworks/base/packages/SystemUI/CornerOne.java\n"
        b"+++ b/frameworks/base/packages/SystemUI/CornerOne.java\n"
        b"@@ -1 +1 @@\n"
        b"-base-one\n"
        b"+after-one\n"
        b"diff --git a/frameworks/base/packages/SystemUI/CornerTwo.java "
        b"b/frameworks/base/packages/SystemUI/CornerTwo.java\n"
        b"--- a/frameworks/base/packages/SystemUI/CornerTwo.java\n"
        b"+++ b/frameworks/base/packages/SystemUI/CornerTwo.java\n"
        b"@@ -1 +1 @@\n"
        b"-base-two\n"
        b"+after-two\n"
    )


class ContinuousCornersPatchTests(unittest.TestCase):
    def test_provenance_binds_patch_and_canonical_geometry(self) -> None:
        helper = load_helper()
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), helper.PATCH_SHA256)
        record = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        self.assertEqual(record["patch"]["sha256"], helper.PATCH_SHA256)
        self.assertEqual(
            hashlib.sha256(GEOMETRY.read_bytes()).hexdigest(),
            record["geometry"]["geometry_sha256"],
        )
        self.assertEqual(
            hashlib.sha256(PATH_ADAPTER.read_bytes()).hexdigest(),
            record["geometry"]["path_adapter_sha256"],
        )
        self.assertFalse(record["source_scope"]["full_activity_clip"])
        self.assertFalse(record["source_scope"]["touch_target_changes"])

        volume = load_module(VOLUME_HELPER, "volume_panel_patch")
        compact = load_module(COMPACT_HELPER, "compact_notification_width_patch")
        composition = record["composition"]
        self.assertEqual(
            composition["required_order"],
            ["volume-panel-accessibility", "compact-notification-width", "continuous-corners"],
        )
        preimages = {entry["path"]: entry for entry in composition["reviewed_preimages"]}
        media_path = (
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
            "volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
        )
        stack_path = (
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/"
            "stack/NotificationStackScrollLayout.java"
        )
        self.assertEqual(preimages[media_path]["sha256"], volume.MEDIA_OUTPUT_PATCHED_SHA256)
        self.assertEqual(preimages[stack_path]["sha256"], compact.SOURCE_AFTER_SHA256)
        self.assertEqual(
            composition["volume_panel_root"]["postimage_sha256"],
            volume.ROOT_PATCHED_SHA256,
        )
        self.assertEqual(
            composition["volume_panel_root"]["path"],
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
            "volume/panel/ui/composable/VolumePanelRoot.kt",
        )
        self.assertEqual(composition["restore_api"]["command"], "--restore-composed-preimage")
        self.assertEqual(composition["restore_api"]["reverse_fuzz"], 0)
        self.assertEqual(composition["restore_api"]["unknown_or_mixed_state"], "reject")
        self.assertTrue(composition["unknown_preimages_rejected"])

    def test_real_patch_is_scoped_to_declared_systemui_surfaces(self) -> None:
        payload = PATCH.read_text(encoding="utf-8")
        allowed_prefixes = (
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/",
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/",
            "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/",
            "frameworks/base/packages/SystemUI/src/dev/meomeoplayer/ui/",
        )
        paths = [
            line.split()[2][2:]
            for line in payload.splitlines()
            if line.startswith("diff --git a/")
        ]
        self.assertEqual(len(paths), 11)
        self.assertTrue(all(path.startswith(allowed_prefixes) for path in paths), paths)
        self.assertNotIn("setClipToOutline", payload)
        self.assertNotIn("dispatchTouchEvent", payload)
        self.assertNotIn("fontScale", payload)

    def test_volume_preimage_contract_keeps_high_font_scale_layout(self) -> None:
        volume_source = VOLUME_HELPER.read_text(encoding="utf-8")
        self.assertIn("LocalDensity.current.fontScale > 1f", volume_source)
        self.assertIn("heightIn(min = 80.dp)", volume_source)
        self.assertIn("Modifier.padding(16.dp).size(48.dp)", volume_source)
        self.assertIn("modifier = Modifier.fillMaxWidth()", volume_source)
        self.assertIn('"font_clamping": False', volume_source)

        media_section = PATCH.read_text(encoding="utf-8").split(
            "diff --git a/frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
            "volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt",
            1,
        )[1].split(
            "diff --git a/frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/",
            1,
        )[0]
        self.assertIn(
            "+            shape = MeoMeoContinuousCornerShape(RoundedCornerShape(28.dp)),",
            media_section,
        )
        self.assertNotIn("-import androidx.compose.foundation.layout.height", media_section)
        self.assertNotIn("-import androidx.compose.foundation.layout.aspectRatio", media_section)
        self.assertNotIn("-                Modifier.padding(16.dp).fillMaxHeight()", media_section)

    def test_exact_patch_applies_and_resumes_through_helper(self) -> None:
        helper = load_helper()
        base = {"packages/SystemUI/CornerOne.java": b"base-one\n", "packages/SystemUI/CornerTwo.java": b"base-two\n"}
        after = {"packages/SystemUI/CornerOne.java": b"after-one\n", "packages/SystemUI/CornerTwo.java": b"after-two\n"}
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-") as raw:
            root = Path(raw)
            project, revision = init_project(root, base)
            patch = root / "continuous.patch"
            patch.write_bytes(synthetic_patch())
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            original_files = helper.SOURCE_FILES
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            helper.SOURCE_FILES = {
                Path(relative): {
                    "before": hashlib.sha256(base[relative]).hexdigest(),
                    "after": hashlib.sha256(after[relative]).hexdigest(),
                }
                for relative in base
            }
            try:
                first = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                restore = helper.restore_composed_preimage(
                    root,
                    report=root / "restore-receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                already_preimage = helper.restore_composed_preimage(
                    root,
                    report=root / "restore-receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                second = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                third = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
                reverse_dry_run = subprocess.run(
                    [
                        "patch",
                        "--batch",
                        "--reverse",
                        "--fuzz=0",
                        "--no-backup-if-mismatch",
                        "--dry-run",
                        "-p1",
                        "-d",
                        str(root),
                    ],
                    input=patch.read_bytes(),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    check=False,
                )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
                helper.SOURCE_FILES = original_files
            self.assertEqual(first["status"], "applied")
            self.assertEqual(restore["status"], "restored")
            self.assertEqual(already_preimage["status"], "already_preimage")
            self.assertEqual(second["status"], "applied")
            self.assertEqual(third["status"], "already_applied")
            self.assertEqual(
                reverse_dry_run.returncode,
                0,
                reverse_dry_run.stdout.decode("utf-8", "replace"),
            )
            for relative, expected in after.items():
                self.assertEqual((project / relative).read_bytes(), expected)
            self.assertEqual((root / "receipt.json").stat().st_mode & 0o777, 0o600)

    def test_mixed_state_is_rejected_before_patch_mutation(self) -> None:
        helper = load_helper()
        base = {"packages/SystemUI/CornerOne.java": b"base-one\n", "packages/SystemUI/CornerTwo.java": b"base-two\n"}
        after = {"packages/SystemUI/CornerOne.java": b"after-one\n", "packages/SystemUI/CornerTwo.java": b"after-two\n"}
        with tempfile.TemporaryDirectory(prefix="meomeo-continuous-corners-reject-") as raw:
            root = Path(raw)
            project, revision = init_project(root, base)
            patch = root / "continuous.patch"
            patch.write_bytes(synthetic_patch())
            (project / "packages/SystemUI/CornerOne.java").write_bytes(after["packages/SystemUI/CornerOne.java"])
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_hash = helper.PATCH_SHA256
            original_files = helper.SOURCE_FILES
            helper.SYSTEMUI_PROJECT_REVISION = revision
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            helper.SOURCE_FILES = {
                Path(relative): {
                    "before": hashlib.sha256(base[relative]).hexdigest(),
                    "after": hashlib.sha256(after[relative]).hexdigest(),
                }
                for relative in base
            }
            try:
                with self.assertRaises(helper.PatchError):
                    helper.patch_tree(
                        root,
                        report=root / "receipt.json",
                        dry_run=False,
                        supplied_patch_path=patch,
                    )
                with self.assertRaises(helper.PatchError):
                    helper.restore_composed_preimage(
                        root,
                        report=root / "restore-receipt.json",
                        dry_run=False,
                        supplied_patch_path=patch,
                    )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
                helper.SOURCE_FILES = original_files
            self.assertEqual(
                (project / "packages/SystemUI/CornerTwo.java").read_bytes(),
                base["packages/SystemUI/CornerTwo.java"],
            )
            self.assertFalse((root / "receipt.json").exists())


if __name__ == "__main__":
    unittest.main()
