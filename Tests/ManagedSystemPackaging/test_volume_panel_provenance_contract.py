#!/usr/bin/env python3
"""Focused contract tests for the optional Volume Panel export receipt."""

from __future__ import annotations

import hashlib
import importlib.util
import json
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


def selected_fixture(root: Path) -> Path:
    for relative in MODULE.SELECTED_FILES:
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(relative.encode("utf-8"))
    return root


def write_volume_group(root: Path, *, include_receipt: bool = True, artifact_digest: str | None = None) -> None:
    receipt = root / MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME
    receipt_sha = "f" * 64
    if include_receipt:
        receipt.write_text(
            json.dumps({"schema": MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA}) + "\n",
            encoding="utf-8",
        )
        receipt_sha = digest(receipt)
    source_lines = []
    for role, suffix in MODULE.SYSTEMUI_VOLUME_PANEL_SOURCE_PATHS.items():
        value = receipt_sha if role.endswith("report-export") else "a" * 64
        source_lines.append(f"{role} {value}  /srv/source/{suffix}\n")
    (root / "meomeoplayer-source.sha256").write_text("".join(source_lines), encoding="utf-8")
    (root / "meomeoplayer-artifacts.sha256").write_text(
        f"{artifact_digest or receipt_sha}  /srv/out/{MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME}\n",
        encoding="utf-8",
    )


class VolumePanelProvenanceContractTests(unittest.TestCase):
    def test_legacy_absence_and_current_group_are_both_explicit(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-volume-contract-") as directory:
            root = selected_fixture(Path(directory))
            legacy = MODULE.selected_inventory(root)
            self.assertEqual(len(legacy["payload"]["files"]), 33)
            self.assertFalse(legacy["volume_panel"]["present"])

            write_volume_group(root)
            current = MODULE.selected_inventory(root, require_volume_panel=True)
            self.assertEqual(len(current["payload"]["files"]), 34)
            self.assertTrue(current["volume_panel"]["present"])
            receipt = root / MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME
            self.assertIn(
                {"path": receipt.name, "size": receipt.stat().st_size, "sha256": digest(receipt)},
                current["payload"]["files"],
            )

    def test_required_volume_group_rejects_legacy_product(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-volume-required-") as directory:
            root = selected_fixture(Path(directory))
            with self.assertRaisesRegex(MODULE.FinalizationError, "requires the complete"):
                MODULE.selected_inventory(root, require_volume_panel=True)

    def test_volume_receipt_artifact_digest_is_bound(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-volume-tamper-") as directory:
            root = selected_fixture(Path(directory))
            write_volume_group(root, artifact_digest="0" * 64)
            with self.assertRaisesRegex(MODULE.FinalizationError, "artifact inventory Volume Panel"):
                MODULE.selected_inventory(root, require_volume_panel=True)


if __name__ == "__main__":
    unittest.main()
