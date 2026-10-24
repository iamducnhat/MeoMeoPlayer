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


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_compact_qs_patch", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the SystemUI compact QS patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SystemUICompactQSPatchTests(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
