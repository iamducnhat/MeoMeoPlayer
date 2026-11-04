from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-compact-notification-width-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-width.patch"
ACTUAL_AOSP_FIXTURE = (
    ROOT / "Tests/GuestOS/fixtures/NotificationStackScrollLayout.android-16.0.0_r4.java"
)


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_compact_notification_width_patch", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the compact notification-width patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def fixture(
    root: Path,
    *,
    baseline: str,
    working: str | None = None,
) -> tuple[Path, Path, str, str, str, str]:
    project = root / "frameworks/base"
    project.mkdir(parents=True)
    source = project / "NotificationStackScrollLayout.java"
    source.write_text(baseline if working is None else working, encoding="utf-8")
    subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
    subprocess.run(
        ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
        check=True,
    )
    subprocess.run(["git", "-C", str(project), "config", "user.name", "Test"], check=True)
    subprocess.run(["git", "-C", str(project), "add", source.name], check=True)
    subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True)
    revision = subprocess.check_output(
        ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
    ).strip()
    blob = subprocess.check_output(
        ["git", "-C", str(project), "rev-parse", "HEAD:NotificationStackScrollLayout.java"],
        text=True,
    ).strip()
    after = "package example;\n\nboolean skinny = false;\n"
    patch = root / "notification-width.patch"
    patch.write_text(
        "--- a/frameworks/base/NotificationStackScrollLayout.java\n"
        "+++ b/frameworks/base/NotificationStackScrollLayout.java\n"
        "@@ -1,3 +1,3 @@\n"
        " package example;\n"
        " \n"
        "-boolean skinny = true;\n"
        "+boolean skinny = false;\n",
        encoding="utf-8",
    )
    return (
        project,
        source,
        revision,
        blob,
        hashlib.sha256(baseline.encode()).hexdigest(),
        hashlib.sha256(after.encode()).hexdigest(),
    )


class CompactNotificationWidthPatchTests(unittest.TestCase):
    def test_patch_payload_and_source_contract_are_pinned(self) -> None:
        helper = load_helper()
        payload = PATCH.read_text(encoding="utf-8")
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), helper.PATCH_SHA256)
        self.assertIn("!mSkinnyNotifsInLandscape", payload)
        self.assertIn("mMinimumPaddings", payload)
        self.assertIn("--fuzz=0", HELPER.read_text(encoding="utf-8"))
        self.assertIn("config_skinnyNotifsInLandscape", HELPER.read_text(encoding="utf-8"))

    def test_unified_hunk_counts_are_valid_for_gnu_patch(self) -> None:
        helper = load_helper()
        helper.validate_unified_patch_hunks(PATCH)
        with tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-width-format-") as raw:
            malformed = Path(raw) / "malformed.patch"
            malformed.write_text(
                PATCH.read_text(encoding="utf-8").replace(
                    "@@ -1030,6 +1030,11 @@", "@@ -1030,5 +1030,10 @@", 1
                ),
                encoding="utf-8",
            )
            with self.assertRaises(helper.PatchError):
                helper.validate_unified_patch_hunks(malformed)

    def test_helper_applies_strictly_to_actual_pinned_aosp_fixture(self) -> None:
        """The zero-fuzz hunk must apply to the exact r4 source blob, not a toy fixture."""
        helper = load_helper()
        source_bytes = ACTUAL_AOSP_FIXTURE.read_bytes()
        self.assertEqual(hashlib.sha256(source_bytes).hexdigest(), helper.SOURCE_BEFORE_SHA256)
        with tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-width-aosp-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            source = project / helper.SOURCE_FILE
            source.parent.mkdir(parents=True)
            source.write_bytes(source_bytes)
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Pinned AOSP fixture"],
                check=True,
            )
            relative_source = source.relative_to(project)
            subprocess.run(["git", "-C", str(project), "add", str(relative_source)], check=True)
            subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "r4 fixture"], check=True)
            fixture_revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            fixture_blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", f"HEAD:{relative_source}"], text=True
            ).strip()
            self.assertEqual(fixture_blob, helper.SOURCE_BLOB_SHA1)
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = fixture_revision
                receipt = root / "receipt.json"
                result = helper.apply_patch(root, receipt, PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertEqual(result["status"], "applied")
            self.assertEqual(
                hashlib.sha256(source.read_bytes()).hexdigest(), helper.SOURCE_AFTER_SHA256
            )
            self.assertEqual(receipt.stat().st_mode & 0o777, 0o600)

    def test_helper_applies_and_resumes_fixture(self) -> None:
        helper = load_helper()
        baseline = "package example;\n\nboolean skinny = true;\n"
        with tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-width-") as raw:
            root = Path(raw)
            project, source, revision, blob, before, after = fixture(root, baseline=baseline)
            patch = root / "notification-width.patch"
            report = root / "receipt.json"
            originals = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "SOURCE_FILE": helper.SOURCE_FILE,
                "SOURCE_BLOB_SHA1": helper.SOURCE_BLOB_SHA1,
                "SOURCE_BEFORE_SHA256": helper.SOURCE_BEFORE_SHA256,
                "SOURCE_AFTER_SHA256": helper.SOURCE_AFTER_SHA256,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("notification-width.patch")
                helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
                helper.SOURCE_FILE = Path("NotificationStackScrollLayout.java")
                helper.SOURCE_BLOB_SHA1 = blob
                helper.SOURCE_BEFORE_SHA256 = before
                helper.SOURCE_AFTER_SHA256 = after
                first = helper.apply_patch(root, report, patch)
                second = helper.apply_patch(root, report, patch)
            finally:
                for name, value in originals.items():
                    setattr(helper, name, value)
            self.assertEqual(first["status"], "applied")
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(source.read_text(encoding="utf-8"), "package example;\n\nboolean skinny = false;\n")
            self.assertEqual(report.stat().st_mode & 0o777, 0o600)

    def test_helper_rejects_unknown_working_tree_without_mutation(self) -> None:
        helper = load_helper()
        baseline = "package example;\n\nboolean skinny = true;\n"
        unknown = "package example;\n\nboolean skinny = maybe;\n"
        with tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-width-reject-") as raw:
            root = Path(raw)
            project, source, revision, blob, before, after = fixture(
                root, baseline=baseline, working=unknown
            )
            patch = root / "notification-width.patch"
            report = root / "receipt.json"
            originals = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "SOURCE_FILE": helper.SOURCE_FILE,
                "SOURCE_BLOB_SHA1": helper.SOURCE_BLOB_SHA1,
                "SOURCE_BEFORE_SHA256": helper.SOURCE_BEFORE_SHA256,
                "SOURCE_AFTER_SHA256": helper.SOURCE_AFTER_SHA256,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("notification-width.patch")
                helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
                helper.SOURCE_FILE = Path("NotificationStackScrollLayout.java")
                helper.SOURCE_BLOB_SHA1 = blob
                helper.SOURCE_BEFORE_SHA256 = before
                helper.SOURCE_AFTER_SHA256 = after
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, report, patch)
            finally:
                for name, value in originals.items():
                    setattr(helper, name, value)
            self.assertEqual(source.read_text(encoding="utf-8"), unknown)
            self.assertFalse(report.exists())


if __name__ == "__main__":
    unittest.main()
