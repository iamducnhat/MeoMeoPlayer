#!/usr/bin/env python3
"""Focused offline tests for the incremental guest finalization boundary."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import tarfile
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "finalize-android-guest-export.py"
SPEC = importlib.util.spec_from_file_location("finalize_android_guest_export", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class FinalizeAndroidGuestExportTests(unittest.TestCase):
    def test_selected_contract_is_explicit_and_contains_expected_files(self) -> None:
        self.assertEqual(len(MODULE.SELECTED_FILES), 33)
        self.assertIn("emulator/arm64-v8a/system.img", MODULE.SELECTED_FILES)
        self.assertIn("meomeoplayer-emulator-inputs.sha256", MODULE.SELECTED_FILES)
        self.assertNotIn("system.img", MODULE.SELECTED_FILES)

    def test_delta_archive_extracts_only_expected_regular_files(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-archive-") as directory:
            root = Path(directory)
            archive = root / "delta.tar"
            first = root / "GuestTools/MeoMeoHome/AndroidManifest.xml"
            second = root / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"
            first.parent.mkdir(parents=True)
            second.parent.mkdir(parents=True)
            first.write_text("manifest-after\n", encoding="utf-8")
            second.write_text("main-after\n", encoding="utf-8")
            with tarfile.open(archive, "w") as stream:
                stream.add(first, arcname=f"home0920/{first.relative_to(root).as_posix()}")
                stream.add(second, arcname=f"home0920/{second.relative_to(root).as_posix()}")
            destination = root / "extracted"
            extracted = MODULE.extract_delta_archive(archive, destination)
            self.assertEqual(set(extracted), set(MODULE.SOURCE_DELTA_MAP.values()))
            self.assertEqual((destination / "GuestTools/MeoMeoHome/AndroidManifest.xml").read_text(encoding="utf-8"), "manifest-after\n")

    def test_delta_archive_rejects_unexpected_member_before_writes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-archive-") as directory:
            root = Path(directory)
            archive = root / "delta.tar"
            extra = root / "unexpected.txt"
            extra.write_text("must not be accepted\n", encoding="utf-8")
            with tarfile.open(archive, "w") as stream:
                stream.add(extra, arcname="unexpected.txt")
            with self.assertRaises(MODULE.FinalizationError):
                MODULE.extract_delta_archive(archive, root / "extracted")

    def test_apply_delta_requires_expected_before_hash_and_writes_after_hash(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-apply-") as directory:
            root = Path(directory)
            source_root = root / "source"
            target = source_root / "GuestTools/MeoMeoHome/AndroidManifest.xml"
            target.parent.mkdir(parents=True)
            target.write_text("before\n", encoding="utf-8")
            member = root / "member.xml"
            member.write_text("after\n", encoding="utf-8")
            record = {
                "path": "device/meomeo/meomeo_arm64/MeoMeoHome/AndroidManifest.xml",
                "before_sha256": digest(target),
                "after_sha256": digest(member),
                "mode": "0600",
            }
            applied = MODULE.apply_delta(source_root, [record], {"GuestTools/MeoMeoHome/AndroidManifest.xml": member})
            self.assertEqual(applied[0]["after_sha256"], digest(target))
            self.assertEqual(target.read_text(encoding="utf-8"), "after\n")
            record["before_sha256"] = "0" * 64
            with self.assertRaises(MODULE.FinalizationError):
                MODULE.apply_delta(source_root, [record], {"GuestTools/MeoMeoHome/AndroidManifest.xml": member})

    def test_inventory_digest_is_stable_for_selected_file_order(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-inventory-") as directory:
            root = Path(directory)
            (root / "emulator/arm64-v8a").mkdir(parents=True)
            for relative in MODULE.SELECTED_FILES:
                path = root / relative
                if relative.startswith("data/") and relative != "data/empty_data_disk":
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(relative.encode("utf-8"))
            # The complete contract needs the data directory's explicit
            # children.  Use a smaller direct fixture for the stable digest
            # assertion instead of weakening the production inventory.
            for relative in list(MODULE.SELECTED_FILES):
                path = root / relative
                if path.exists() or path.is_symlink():
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"fixture")
            inventory = MODULE.selected_inventory(root)
            self.assertEqual(len(inventory["payload"]["files"]), 33)
            reordered = dict(inventory["payload"])
            reordered["files"] = sorted(reordered["files"], key=lambda value: value["path"])
            self.assertEqual(inventory["inventory_sha256"], MODULE.canonical_digest(reordered))


if __name__ == "__main__":
    unittest.main()
