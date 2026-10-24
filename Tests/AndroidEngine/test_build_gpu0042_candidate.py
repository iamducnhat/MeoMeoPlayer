#!/usr/bin/env python3
"""Behavioral contract checks for the GPU0042 candidate driver."""

from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "Scripts/build-gpu0042-candidate.py"
SPEC = importlib.util.spec_from_file_location("build_gpu0042_candidate", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class GPU0042CandidateContractTests(unittest.TestCase):
    def _entry(self, relative: str, payload: bytes) -> dict[str, object]:
        digest = hashlib.sha256(payload).hexdigest()
        return {
            "path": relative,
            "postimage_sha256": digest,
            "postimage_size_bytes": len(payload),
            "preimage_present": True,
            "preimage_sha256": digest,
        }

    def test_incomplete_overlay_is_rejected(self) -> None:
        first = b"first postimage"
        second = b"second postimage"
        entries = [self._entry("host/first.h", first), self._entry("host/second.h", second)]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "hardware/google/gfxstream"
            (root / "host").mkdir(parents=True)
            (root / "host/first.h").write_bytes(first)
            with self.assertRaises(MODULE.CandidateBuildError):
                MODULE.verify_overlay_inventory(root, entries)

    def test_overlay_hash_drift_is_rejected(self) -> None:
        payload = b"recorded postimage"
        entries = [self._entry("host/frame_buffer.h", payload)]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "hardware/google/gfxstream"
            target = root / "host/frame_buffer.h"
            target.parent.mkdir(parents=True)
            target.write_bytes(b"drifted postimage")
            with self.assertRaises(MODULE.CandidateBuildError):
                MODULE.verify_overlay_inventory(root, entries)

    def test_archive_member_count_and_order_are_strict(self) -> None:
        expected = ["one.o", "two.o", "three.o"]
        self.assertEqual(
            MODULE.verify_member_order(["__.SYMDEF", *expected], expected), expected
        )
        for actual in (
            ["__.SYMDEF", "one.o", "two.o"],
            ["__.SYMDEF", "one.o", "three.o", "two.o"],
            ["__.SYMDEF", *expected, "unexpected.o"],
        ):
            with self.subTest(actual=actual):
                with self.assertRaises(MODULE.CandidateBuildError):
                    MODULE.verify_member_order(actual, expected)


if __name__ == "__main__":
    unittest.main()
