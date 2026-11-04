#!/usr/bin/env python3
"""Read-only fixture coverage for app metadata cleanup boundaries."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "clean-app-metadata.py"
SPEC = importlib.util.spec_from_file_location("clean_app_metadata", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class CleanAppMetadataTests(unittest.TestCase):
    @staticmethod
    def _set_xattr(path: Path, attribute: str, value: str) -> None:
        subprocess.run(
            ["/usr/bin/xattr", "-w", attribute, value, str(path)],
            check=True,
            capture_output=True,
            text=True,
        )

    @unittest.skipUnless(
        sys.platform == "darwin" and Path("/usr/bin/xattr").is_file(),
        "requires macOS xattr for integration coverage",
    )
    def test_real_macos_xattrs_remove_only_host_finder_metadata(self) -> None:
        """Exercise the Python 3.14 macOS CLI fallback against real xattrs."""

        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "MeoMeoPlayer.app"
            package = app / "Contents/Resources/OrbitAppResources/MeoMeoAndroid.meomeosystem"
            package.mkdir(parents=True)

            host_file = app / "Contents/Resources/host-resource"
            host_file.parent.mkdir(parents=True, exist_ok=True)
            host_file.write_bytes(b"host bytes\n")
            self._set_xattr(host_file, "com.apple.FinderInfo", "0" * 32)
            self._set_xattr(host_file, "com.apple.provenance", "keep-provenance")
            self._set_xattr(host_file, "com.example.Meomeo", "keep-custom")
            host_file.chmod(0o444)
            host_mode = stat.S_IMODE(host_file.stat().st_mode)
            host_bytes = host_file.read_bytes()

            embedded_file = package / "emulator/lib64/libusb-1.0.0.dylib"
            embedded_file.parent.mkdir(parents=True)
            embedded_file.write_bytes(b"signed Mach-O bytes and embedded signature\n")
            self._set_xattr(embedded_file, "com.apple.FinderInfo", "0" * 32)
            embedded_file.chmod(0o444)
            embedded_mode = stat.S_IMODE(embedded_file.stat().st_mode)
            embedded_bytes = embedded_file.read_bytes()

            result = MODULE.clean(app, [package], dry_run=False)

            self.assertEqual(result["attributes_removed"], 1)
            self.assertNotIn("com.apple.FinderInfo", MODULE._list_attributes(host_file))
            self.assertIn("com.apple.provenance", MODULE._list_attributes(host_file))
            self.assertIn("com.example.Meomeo", MODULE._list_attributes(host_file))
            self.assertIn("com.apple.FinderInfo", MODULE._list_attributes(embedded_file))
            self.assertEqual(host_file.read_bytes(), host_bytes)
            self.assertEqual(stat.S_IMODE(host_file.stat().st_mode), host_mode)
            self.assertEqual(embedded_file.read_bytes(), embedded_bytes)
            self.assertEqual(stat.S_IMODE(embedded_file.stat().st_mode), embedded_mode)

    def test_readonly_embedded_package_is_not_walked_or_mutated(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "MeoMeoPlayer.app"
            package = app / "Contents/Resources/OrbitAppResources/MeoMeoAndroid.meomeosystem"
            package.mkdir(parents=True)
            signed_file = package / "emulator/lib64/libusb-1.0.0.dylib"
            signed_file.parent.mkdir(parents=True)
            signed_bytes = b"signed Mach-O bytes and embedded signature\n"
            signed_file.write_bytes(signed_bytes)
            signed_file.chmod(0o444)
            app_owned = app / "Contents/Resources/FinderOwned.txt"
            app_owned.parent.mkdir(parents=True, exist_ok=True)
            app_owned.write_bytes(b"host resource\n")
            before_mode = stat.S_IMODE(signed_file.stat().st_mode)
            before_bytes = signed_file.read_bytes()

            result = MODULE.clean(app, [package], dry_run=True)
            self.assertTrue(result["dry_run"])
            walked = {path for path in MODULE.iter_targets(app, [package])}
            self.assertNotIn(package, walked)
            self.assertNotIn(signed_file, walked)
            self.assertEqual(signed_file.read_bytes(), before_bytes)
            self.assertEqual(stat.S_IMODE(signed_file.stat().st_mode), before_mode)

    def test_non_package_readonly_file_can_be_restored_to_original_mode(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "MeoMeoPlayer.app"
            app.mkdir(parents=True)
            host_file = app / "readonly-resource"
            host_file.write_bytes(b"host bytes\n")
            host_file.chmod(0o444)
            original_mode = stat.S_IMODE(host_file.stat().st_mode)
            original_bytes = host_file.read_bytes()
            result = MODULE.clean(app, [], dry_run=True)
            self.assertEqual(result["attributes_removed"], 0)
            self.assertEqual(host_file.read_bytes(), original_bytes)
            self.assertEqual(stat.S_IMODE(host_file.stat().st_mode), original_mode)

    def test_xattr_retry_restores_readonly_mode(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "readonly-resource"
            path.write_bytes(b"host bytes\n")
            path.chmod(0o444)
            original_mode = stat.S_IMODE(path.stat().st_mode)
            with mock.patch.object(MODULE, "_list_attributes", return_value={"com.apple.FinderInfo"}), mock.patch.object(
                MODULE.os,
                "removexattr",
                side_effect=[OSError("read-only fixture"), None],
                create=True,
            ):
                self.assertTrue(MODULE._remove_attribute("com.apple.FinderInfo", path))
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), original_mode)


if __name__ == "__main__":
    unittest.main()
