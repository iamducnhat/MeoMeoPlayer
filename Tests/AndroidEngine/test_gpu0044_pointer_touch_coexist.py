#!/usr/bin/env python3
"""Focused offline contract tests for the GPU0044 input-device candidate."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "apply-gpu0044-pointer-touch-coexist.py"
PATCH = ROOT / "NativeRuntime/AndroidEngine/patches/new0044-pointer-touch-coexist.patch"
PROVENANCE = ROOT / "NativeRuntime/AndroidEngine/patches/new0044-pointer-touch-coexist.provenance.json"
QEMU_SOURCE = Path(
    "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/source/external/qemu"
)
TARGET = Path("android-qemu2-glue/main.cpp")

SPEC = importlib.util.spec_from_file_location("gpu0044_pointer_touch", SCRIPT)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError(f"could not load {SCRIPT}")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class GPU0044PointerTouchCoexistTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.record = MODULE.load_contract(PROVENANCE)
        MODULE.validate_patch_metadata(PATCH, cls.record)

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-gpu0044-input-")
        root = Path(self.temp.name)
        self.qemu = root / "qemu"
        target = self.qemu / TARGET
        target.parent.mkdir(parents=True)
        shutil.copy2(QEMU_SOURCE / TARGET, target)
        subprocess.run(["/usr/bin/git", "-C", str(self.qemu), "init", "-q"], check=True)
        subprocess.run(
            ["/usr/bin/git", "-C", str(self.qemu), "add", str(TARGET)],
            check=True,
        )
        subprocess.run(
            [
                "/usr/bin/git",
                "-C",
                str(self.qemu),
                "-c",
                "user.name=MeoMeo GPU0044 tests",
                "-c",
                "user.email=gpu0044-tests@example.invalid",
                "commit",
                "-qm",
                "pinned QEMU preimage fixture",
            ],
            check=True,
        )

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_patch_targets_only_main_cpp(self) -> None:
        self.assertEqual(MODULE.patch_paths(PATCH), {TARGET.as_posix()})
        self.assertEqual(self.record["files"][0]["path"], TARGET.as_posix())

    def test_fixture_forward_apply_and_reverse_check_match_recorded_hashes(self) -> None:
        entry = self.record["files"][0]
        self.assertEqual(MODULE.classify_state(self.qemu, entry), "preimage")
        MODULE.verify_git_state(self.qemu, PATCH, "preimage")
        MODULE.run_git(self.qemu, "apply", "--whitespace=error", "-p1", str(PATCH))
        self.assertEqual(MODULE.classify_state(self.qemu, entry), "postimage")
        MODULE.verify_git_state(self.qemu, PATCH, "postimage")

    def test_postimage_contains_dual_mouse_and_all_eleven_touch_ids(self) -> None:
        MODULE.run_git(self.qemu, "apply", "--whitespace=error", "-p1", str(PATCH))
        text = (self.qemu / TARGET).read_text(encoding="utf-8")
        self.assertEqual(text.count('"virtio-dual-mode-mouse-pci"'), 1)
        self.assertEqual(text.count('"virtio_input_multi_touch_pci_%d"'), 2)
        self.assertIn("for (int id = 1; id <= VIRTIO_INPUT_MAX_NUM; id++)", text)
        self.assertIn("androidHwConfig_isScreenMultiTouch(hw)", text)
        self.assertIn("} else if (fc::isEnabled(fc::VirtioTablet)) {", text)

    def test_changed_preimage_is_rejected(self) -> None:
        target = self.qemu / TARGET
        target.write_text(target.read_text(encoding="utf-8") + "\n// drift\n", encoding="utf-8")
        self.assertEqual(MODULE.classify_state(self.qemu, self.record["files"][0]), "unknown")
        with self.assertRaises(MODULE.ContractError):
            MODULE.verify_git_state(self.qemu, PATCH, "unknown")

    def test_real_canonical_qemu_source_is_read_only_preimage(self) -> None:
        # The helper check uses only git apply --check and reverse-check; it
        # must not modify the shared QEMU checkout.
        result = subprocess.run(
            [
                "python3",
                str(SCRIPT),
                "--qemu-root",
                str(QEMU_SOURCE),
                "--check",
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("state=preimage", result.stdout)


if __name__ == "__main__":
    unittest.main()
