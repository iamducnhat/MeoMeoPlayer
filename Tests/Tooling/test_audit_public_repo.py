from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path


REPOSITORY = Path(__file__).resolve().parents[2]
SCRIPT = REPOSITORY / "Scripts" / "audit-public-repo.py"
SPEC = importlib.util.spec_from_file_location("audit_public_repo", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
audit = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(audit)


class TrackedPublicAuditTests(unittest.TestCase):
    def make_repository(self, root: Path) -> None:
        subprocess.run(["git", "init", "-q", str(root)], check=True)

    def add_tracked(self, root: Path, relative: str, content: str) -> None:
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        subprocess.run(["git", "-C", str(root), "add", "--", relative], check=True)

    def test_tracked_mode_scans_index_paths_and_excludes_private_records(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.make_repository(root)
            self.add_tracked(root, "README.md", "project notes at /Users/alice/work/project\n")
            self.add_tracked(root, "Documentation/PrivateRecovery/image.json", '{"private":true}\n')
            self.add_tracked(root, "Documentation/GPU0045-20261026-QA.md", "local QA record\n")
            self.add_tracked(root, "Documentation/Host015StorageFailureQA-20261022.md", "historical QA record\n")
            self.add_tracked(root, "Documentation/WorkQueue.md", "private backlog\n")
            self.add_tracked(root, "Sources/example.swift", "let value = 1\n")

            untracked = root / "untracked.txt"
            synthetic_token = "github" + "_pat_" + "12345678901234567890123456789012"
            untracked.write_text(synthetic_token + "\n", encoding="utf-8")

            report = audit.scan(root, tracked_only=True)

            self.assertEqual(report["scope"], "tracked-working-tree-paths")
            self.assertEqual(report["status"], "review_required")
            self.assertFalse(report["public_release_ready"])
            self.assertEqual(report["scanned_files"], 2)
            self.assertEqual(len(report["absolute_path_warnings"]), 1)
            self.assertEqual(report["high_confidence_secret_matches"], [])
            excluded = {item["path"] for item in report["excluded_tracked_paths"]}
            self.assertEqual(
                excluded,
                {
                    "Documentation/PrivateRecovery/image.json",
                    "Documentation/GPU0045-20261026-QA.md",
                    "Documentation/Host015StorageFailureQA-20261022.md",
                    "Documentation/WorkQueue.md",
                },
            )

    def test_tracked_mode_reports_missing_paths_and_skips_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.make_repository(root)
            self.add_tracked(root, "removed.txt", "gone\n")
            (root / "removed.txt").unlink()
            target = root / "outside.txt"
            synthetic_token = "github" + "_pat_" + "12345678901234567890123456789012"
            target.write_text(synthetic_token + "\n", encoding="utf-8")
            link = root / "linked.txt"
            link.symlink_to(target)
            subprocess.run(["git", "-C", str(root), "add", "--", "linked.txt"], check=True)

            report = audit.scan(root, tracked_only=True)

            self.assertEqual(report["scanned_files"], 0)
            self.assertEqual(report["missing_tracked_paths"][0]["path"], "removed.txt")
            self.assertEqual(report["tracked_symlinks_not_scanned"][0]["path"], "linked.txt")
            self.assertEqual(report["high_confidence_secret_matches"], [])
            self.assertEqual(report["status"], "review_required")


if __name__ == "__main__":
    unittest.main()
