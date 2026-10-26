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
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch"
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json"
GEOMETRY = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"
PATH_ADAPTER = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"


def load_helper():
    spec = importlib.util.spec_from_file_location("continuous_corners_patch", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load continuous-corners patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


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
                second = helper.patch_tree(
                    root,
                    report=root / "receipt.json",
                    dry_run=False,
                    supplied_patch_path=patch,
                )
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_SHA256 = original_patch_hash
                helper.SOURCE_FILES = original_files
            self.assertEqual(first["status"], "applied")
            self.assertEqual(second["status"], "already_applied")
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
