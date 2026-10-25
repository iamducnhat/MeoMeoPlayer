#!/usr/bin/env python3
"""Focused offline checks for the pinned gfxstream process metadata patch."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
PATCH_PATH = REPO_ROOT / "GuestOS/patches/new0010-gfxstream-process-metadata.patch"
HELPER_PATH = REPO_ROOT / "GuestOS/patches/apply-gfxstream-process-metadata-patch.py"
_REMOTE_SOURCE = os.environ.get("MEO_GFXSTREAM_HOSTCONNECTION_FIXTURE")
REMOTE_SOURCE = Path(_REMOTE_SOURCE) if _REMOTE_SOURCE else None


def load_helper():
    spec = importlib.util.spec_from_file_location("gfxstream_process_metadata", HELPER_PATH)
    if spec is None or spec.loader is None:
        raise AssertionError("could not load patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class GfxstreamProcessMetadataPatchTests(unittest.TestCase):
    def test_patch_and_helper_hashes_are_pinned(self):
        helper = load_helper()
        digest = hashlib.sha256(PATCH_PATH.read_bytes()).hexdigest()
        self.assertEqual(digest, helper.PATCH_SHA256)
        self.assertEqual(helper.BEFORE_SHA256, "63f95b3cc56085a35dc1736639dc7aacd7dda2c76d29d727e84a90e941eb08b3")
        self.assertEqual(helper.AFTER_SHA256, "6c849f26d9f20fc1e96af44a0b289a0b6d3450b77012c3d3681685e01acbdb07")

    def test_contract_is_bounded_and_ordered(self):
        text = PATCH_PATH.read_text(encoding="utf-8")
        self.assertIn('#include "aemu/base/Process.h"', text)
        self.assertIn("value.size() > 255", text)
        self.assertIn("if (lead == 0)", text)
        self.assertIn("rcEnc->rcSetPuid(rcEnc, getPuid());", text)
        self.assertIn('kRcMetadataKeyProcessName[] = "process_name"', text)
        self.assertIn("rcEnc->rcSetProcessMetadata", text)
        self.assertLess(
            text.index("rcEnc->rcSetPuid(rcEnc, getPuid());"),
            text.index("rcEnc->rcSetProcessMetadata"),
        )

    @unittest.skipUnless(
        REMOTE_SOURCE is not None and REMOTE_SOURCE.is_file(),
        "set MEO_GFXSTREAM_HOSTCONNECTION_FIXTURE to the pinned source fixture",
    )
    def test_patch_dry_run_against_pinned_remote_source(self):
        with tempfile.TemporaryDirectory(prefix="meomeo-gfxstream-process-metadata-test-") as temp:
            root = Path(temp) / "aosp"
            source = root / "hardware/google/gfxstream/guest/OpenglSystemCommon/HostConnection.cpp"
            source.parent.mkdir(parents=True)
            assert REMOTE_SOURCE is not None
            source.write_bytes(REMOTE_SOURCE.read_bytes())
            result = subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "--no-backup-if-mismatch",
                    "-p1",
                    "-d",
                    str(root),
                    "--dry-run",
                ],
                input=PATCH_PATH.read_bytes(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout.decode("utf-8", "replace"))

    @unittest.skipUnless(
        REMOTE_SOURCE is not None and REMOTE_SOURCE.is_file(),
        "set MEO_GFXSTREAM_HOSTCONNECTION_FIXTURE to the pinned source fixture",
    )
    def test_helper_applies_and_attests_pinned_source_fixture(self):
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-gfxstream-process-metadata-helper-") as temp:
            temp_root = Path(temp)
            root = temp_root / "aosp"
            source = root / helper.SOURCE_RELATIVE
            source.parent.mkdir(parents=True)
            assert REMOTE_SOURCE is not None
            shutil.copyfile(REMOTE_SOURCE, source)

            fake_bin = temp_root / "bin"
            fake_bin.mkdir()
            fake_git = fake_bin / "git"
            fake_git.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = "-C" ] && [ "$3" = "rev-parse" ] && [ "$4" = "HEAD" ]; then\n'
                f'  printf "%s\\n" {helper.SOURCE_REVISION}\n'
                "  exit 0\n"
                "fi\n"
                "exec /usr/bin/git \"$@\"\n",
                encoding="utf-8",
            )
            fake_git.chmod(0o755)
            report = root / ".meomeoplayer-gfxstream-process-metadata-patch.json"
            environment = dict(os.environ)
            environment["PATH"] = f"{fake_bin}:{environment['PATH']}"
            result = subprocess.run(
                [
                    "python3",
                    str(HELPER_PATH),
                    "--aosp-root",
                    str(root),
                    "--patch",
                    str(PATCH_PATH),
                    "--report",
                    str(report),
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                env=environment,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("status=applied", result.stdout)
            receipt = json.loads(report.read_text(encoding="utf-8"))
            self.assertEqual(receipt["schema"], helper.SCHEMA)
            self.assertEqual(receipt["status"], "applied")
            self.assertFalse(receipt["verification"]["runtime_verified"])
            self.assertEqual(
                helper.sha256(source), helper.AFTER_SHA256
            )


if __name__ == "__main__":
    unittest.main()
