#!/usr/bin/env python3
"""Focused checks for the source-only host packaging recipe.

The integration assertions are opt-in through MEO_HOST_SOURCE_ASSET.  This
keeps the test useful in a clean checkout while allowing the release worker to
run the same checks against the materialized asset without hard-coding a
developer's home directory.
"""
from __future__ import annotations

import ast
import os
from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/package-host-corresponding-source.py"


class HostCorrespondingSourceRecipeTests(unittest.TestCase):
    def test_recipe_is_valid_python_and_contains_source_only_contract(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        ast.parse(source, filename=str(SCRIPT))
        for required in (
            "THIRD_PARTY_NOTICES.md",
            "curate-darwin-arm64-host.sh",
            "--remove-e2fs",
            "FIRMWARE_BASENAMES",
            "host-copyleft-codecs-source-20261030.tar.gz",
        ):
            self.assertIn(required, source)

    def test_materialized_asset_has_no_compiled_or_repository_payload(self) -> None:
        raw_asset = os.environ.get("MEO_HOST_SOURCE_ASSET")
        if not raw_asset:
            self.skipTest("set MEO_HOST_SOURCE_ASSET for materialized-asset checks")
        asset = Path(raw_asset).resolve()
        self.assertTrue(asset.is_dir(), asset)
        forbidden_suffixes = {
            ".a", ".apk", ".bin", ".dylib", ".dll", ".dtb", ".exe", ".img",
            ".jar", ".lib", ".lid", ".o", ".rom", ".so",
        }
        for path in asset.rglob("*"):
            if not path.is_file():
                continue
            self.assertFalse(any(part in {".git", ".repo", "__pycache__"} for part in path.parts), path)
            if path.name.lower() not in {"copying.lib", "license.lib"}:
                self.assertNotIn(path.suffix.lower(), forbidden_suffixes, path)
        self.assertTrue((asset / "THIRD_PARTY_NOTICES.md").is_file())
        self.assertTrue((asset / "CODEC_SOURCE_BINDING.md").is_file())
        gaps = (asset / "provenance/remaining-source-gaps.json").read_text(encoding="utf-8")
        self.assertIn("host-copyleft-codecs-source-20261030.tar.gz", gaps)

        zstd = os.environ.get("ZSTD", "zstd")
        archives = sorted((asset / "sources").glob("*.tar.zst"))
        self.assertEqual(len(archives), 8)
        for archive in archives:
            subprocess.run([zstd, "-t", str(archive)], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        qemu_archive = next(archive for archive in archives if "qemu-" in archive.name)
        listing = subprocess.run(
            [zstd, "-dc", str(qemu_archive)],
            check=True,
            stdout=subprocess.PIPE,
        ).stdout
        archive_listing = subprocess.run(
            ["tar", "-tf", "-"],
            check=True,
            input=listing,
            stdout=subprocess.PIPE,
        ).stdout.decode("utf-8", errors="replace").splitlines()
        self.assertIn("external/qemu/COPYING.LIB", archive_listing)

    def test_asset_hash_manifest_is_present(self) -> None:
        raw_asset = os.environ.get("MEO_HOST_SOURCE_ASSET")
        if not raw_asset:
            self.skipTest("set MEO_HOST_SOURCE_ASSET for materialized-asset checks")
        asset = Path(raw_asset).resolve()
        sums = asset / "SHA256SUMS"
        self.assertTrue(sums.is_file())
        self.assertIn("provenance/archive-file-inventory.json", sums.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
