from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-compact-qs-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
LEGACY_ORIGINAL_PATH_FIXTURE = (
    ROOT / "Tests/GuestOS/fixtures/systemui-compact-qs-legacy-original-path.json"
)


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_compact_qs_patch", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the SystemUI compact QS patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SystemUICompactQSPatchTests(unittest.TestCase):
    def test_historical_original_receipt_path_is_accepted(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-history-") as raw:
            report = Path(raw) / "receipt.json"
            report.write_bytes(LEGACY_ORIGINAL_PATH_FIXTURE.read_bytes())
            value, _ = helper.validate_legacy_receipt(report)
            self.assertEqual(
                value["patch"]["path"],
                str(helper.HISTORICAL_LEGACY_PATCH_RELATIVE),
            )
            self.assertEqual(value["patch"]["sha256"], helper.LEGACY_PATCH_SHA256)

    def test_historical_receipt_rejects_unknown_patch_path(self) -> None:
        helper = load_helper()
        payload = json.loads(LEGACY_ORIGINAL_PATH_FIXTURE.read_text(encoding="utf-8"))
        payload["patch"]["path"] = "GuestOS/systemui/patches/unreviewed.patch"
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-history-") as raw:
            report = Path(raw) / "receipt.json"
            report.write_text(json.dumps(payload), encoding="utf-8")
            with self.assertRaises(helper.PatchError):
                helper.validate_legacy_receipt(report)

    def test_historical_receipt_rejects_tampered_patch_hash(self) -> None:
        helper = load_helper()
        payload = json.loads(LEGACY_ORIGINAL_PATH_FIXTURE.read_text(encoding="utf-8"))
        payload["patch"]["sha256"] = "0" * 64
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-history-") as raw:
            report = Path(raw) / "receipt.json"
            report.write_text(json.dumps(payload), encoding="utf-8")
            with self.assertRaises(helper.PatchError):
                helper.validate_legacy_receipt(report)

    def test_patch_has_reviewed_sources_and_hash(self) -> None:
        helper = load_helper()
        payload = PATCH.read_bytes()
        self.assertEqual(hashlib.sha256(payload).hexdigest(), helper.PATCH_SHA256)
        text = payload.decode("utf-8")
        for relative in helper.SOURCE_FILES:
            self.assertIn(f"--- a/{helper.SYSTEMUI_PROJECT / relative}", text)
            self.assertIn(f"+++ b/{helper.SYSTEMUI_PROJECT / relative}", text)
        self.assertIn("requiredHeightIn(min = Dimensions.TileMinimumHeight)", text)
        self.assertIn("clipToBounds()", text)

    def test_patch_preserves_one_aosp_scroll_owner(self) -> None:
        text = PATCH.read_text(encoding="utf-8")
        # The high-density fix must not introduce a second unbounded Compose
        # measurement topology.  AOSP's existing Column remains the bounded
        # viewport and retains the translation used by shade expansion.
        self.assertNotIn("wrapContentHeight(unbounded = true)", text)
        self.assertNotIn("-                    Column(", text)
        self.assertNotIn("-                                .offset", text)
        self.assertNotIn("-                                .verticalScroll", text)
        self.assertIn("Modifier.fillMaxSize()", text)
        self.assertIn(".clipToBounds()", text)

    def test_helper_applies_and_resumes_exact_fixture(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = project / "Example.kt"
            source.write_text("package example\n\nfun value() = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"], check=True
            )
            subprocess.run(["git", "-C", str(project), "add", "Example.kt"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True
            )
            before = hashlib.sha256(source.read_bytes()).hexdigest()
            after_text = "package example\n\nfun value() = 2\n"
            after = hashlib.sha256(after_text.encode("utf-8")).hexdigest()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD:Example.kt"], text=True
            ).strip()

            patch = root / "fixture.patch"
            patch.write_text(
                "--- a/frameworks/base/Example.kt\n"
                "+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n"
                " package example\n"
                " \n"
                "-fun value() = 1\n"
                "+fun value() = 2\n",
                encoding="utf-8",
            )

            helper.SYSTEMUI_PROJECT_REVISION = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            helper.SOURCE_FILES = {
                Path("Example.kt"): {
                    "blob_sha1": blob,
                    "before_sha256": before,
                    "after_sha256": after,
                }
            }
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            report = root / "receipt.json"

            first = helper.apply_patch(root, report, patch)
            self.assertEqual(first["status"], "applied")
            self.assertEqual(
                first["source_inventory_roles"],
                {
                    "patch": "systemui-compact-qs-patch",
                    "helper": "systemui-compact-qs-patch-script",
                    "checkout_report": "systemui-compact-qs-patch-report",
                    "exported_report": "systemui-compact-qs-patch-report-export",
                },
            )
            self.assertEqual(source.read_text(encoding="utf-8"), after_text)
            self.assertEqual(json.loads(report.read_text(encoding="utf-8"))["status"], "applied")

            second = helper.apply_patch(root, report, patch)
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(source.read_text(encoding="utf-8"), after_text)

    def test_helper_migrates_exact_legacy_fixture_and_archives_receipt(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-migrate-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = project / "Example.kt"
            baseline_text = "package example\n\nfun value() = 1\n"
            legacy_text = "package example\n\nfun value() = 2\n"
            current_text = "package example\n\nfun value() = 3\n"
            source.write_text(baseline_text, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"], check=True
            )
            subprocess.run(["git", "-C", str(project), "add", "Example.kt"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD:Example.kt"], text=True
            ).strip()

            legacy_patch = root / "legacy.patch"
            legacy_patch.write_text(
                "--- a/frameworks/base/Example.kt\n"
                "+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n"
                " package example\n"
                " \n"
                "-fun value() = 1\n"
                "+fun value() = 2\n",
                encoding="utf-8",
            )
            current_patch = root / "current.patch"
            current_patch.write_text(
                "--- a/frameworks/base/Example.kt\n"
                "+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n"
                " package example\n"
                " \n"
                "-fun value() = 1\n"
                "+fun value() = 3\n",
                encoding="utf-8",
            )
            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "-p1",
                    "-d",
                    str(root),
                ],
                input=legacy_patch.read_bytes(),
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            before = hashlib.sha256(baseline_text.encode("utf-8")).hexdigest()
            legacy_after = hashlib.sha256(legacy_text.encode("utf-8")).hexdigest()
            current_after = hashlib.sha256(current_text.encode("utf-8")).hexdigest()
            old_contract = {
                Path("Example.kt"): {
                    "blob_sha1": blob,
                    "before_sha256": before,
                    "after_sha256": legacy_after,
                }
            }
            current_contract = {
                Path("Example.kt"): {
                    "blob_sha1": blob,
                    "before_sha256": before,
                    "after_sha256": current_after,
                }
            }
            report = root / "receipt.json"
            old_record = {
                "schema": helper.REPORT_SCHEMA,
                "status": "already_applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_files": helper.source_file_records(old_contract),
                # This is the real pre-rename receipt spelling.  The fixture
                # must exercise the full migration path, not only the
                # receipt validator.
                "patch": {
                    "path": str(helper.HISTORICAL_LEGACY_PATCH_RELATIVE),
                    "sha256": hashlib.sha256(legacy_patch.read_bytes()).hexdigest(),
                },
                "layout_contract": dict(helper.LEGACY_LAYOUT_CONTRACT),
                "source_inventory_roles": dict(helper.SOURCE_INVENTORY_ROLES),
                "runtime_verified": False,
            }
            old_raw = json.dumps(old_record, indent=2, sort_keys=True).encode("utf-8") + b"\n"
            report.write_bytes(old_raw)

            overridden = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "LEGACY_PATCH_RELATIVE": helper.LEGACY_PATCH_RELATIVE,
                "LEGACY_PATCH_SHA256": helper.LEGACY_PATCH_SHA256,
                "SOURCE_FILES": helper.SOURCE_FILES,
                "LEGACY_SOURCE_FILES": helper.LEGACY_SOURCE_FILES,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
                helper.LEGACY_PATCH_RELATIVE = Path("legacy.patch")
                helper.LEGACY_PATCH_SHA256 = hashlib.sha256(legacy_patch.read_bytes()).hexdigest()
                helper.SOURCE_FILES = current_contract
                helper.LEGACY_SOURCE_FILES = old_contract
                result = helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)

            self.assertEqual(result["status"], "applied")
            self.assertEqual(source.read_text(encoding="utf-8"), current_text)
            archived = root / "receipt.legacy-v1.json"
            self.assertEqual(archived.read_bytes(), old_raw)
            self.assertEqual(
                json.loads(report.read_text(encoding="utf-8"))["migration"]["from"],
                "legacy-v1",
            )

    def test_helper_rejects_legacy_state_without_exact_receipt(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-reject-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = project / "Example.kt"
            source.write_text("package example\n\nfun value() = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"], check=True
            )
            subprocess.run(["git", "-C", str(project), "add", "Example.kt"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD:Example.kt"], text=True
            ).strip()
            old_text = "package example\n\nfun value() = 2\n"
            source.write_text(old_text, encoding="utf-8")
            before = hashlib.sha256("package example\n\nfun value() = 1\n".encode()).hexdigest()
            old_after = hashlib.sha256(old_text.encode()).hexdigest()
            new_text = "package example\n\nfun value() = 3\n"
            new_after = hashlib.sha256(new_text.encode()).hexdigest()
            legacy_patch = root / "legacy.patch"
            legacy_patch.write_text(
                "--- a/frameworks/base/Example.kt\n+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n package example\n \n-fun value() = 1\n+fun value() = 2\n",
                encoding="utf-8",
            )
            current_patch = root / "current.patch"
            current_patch.write_text(
                "--- a/frameworks/base/Example.kt\n+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n package example\n \n-fun value() = 1\n+fun value() = 3\n",
                encoding="utf-8",
            )
            # The fixture state is intentionally old, but the receipt is
            # missing.  The helper must fail before git apply can mutate it.
            report = root / "receipt.json"
            original = source.read_bytes()
            overridden = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "LEGACY_PATCH_RELATIVE": helper.LEGACY_PATCH_RELATIVE,
                "LEGACY_PATCH_SHA256": helper.LEGACY_PATCH_SHA256,
                "SOURCE_FILES": helper.SOURCE_FILES,
                "LEGACY_SOURCE_FILES": helper.LEGACY_SOURCE_FILES,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
                helper.LEGACY_PATCH_RELATIVE = Path("legacy.patch")
                helper.LEGACY_PATCH_SHA256 = hashlib.sha256(legacy_patch.read_bytes()).hexdigest()
                helper.SOURCE_FILES = {
                    Path("Example.kt"): {
                        "blob_sha1": blob,
                        "before_sha256": before,
                        "after_sha256": new_after,
                    }
                }
                helper.LEGACY_SOURCE_FILES = {
                    Path("Example.kt"): {
                        "blob_sha1": blob,
                        "before_sha256": before,
                        "after_sha256": old_after,
                    }
                }
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)
            self.assertEqual(source.read_bytes(), original)
            self.assertFalse((root / "receipt.legacy-v1.json").exists())


if __name__ == "__main__":
    unittest.main()
