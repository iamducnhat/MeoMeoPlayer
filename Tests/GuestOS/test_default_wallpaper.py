from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import subprocess
import sys
import unittest


ROOT = Path(__file__).resolve().parents[2]
OVERLAY = ROOT / "GuestOS/device/meomeo/meomeo_arm64"
SOURCE = (
    OVERLAY
    / "overlay/frameworks/base/core/res/res/drawable-nodpi/meomeo_default_wallpaper.jpg"
)
LEGACY_SOURCE = (
    OVERLAY
    / "overlay/frameworks/base/core/res/res/drawable-nodpi/default_wallpaper.jpg"
)
ALIASES = (
    OVERLAY
    / "overlay/frameworks/base/core/res/res/values-nodpi-v4/default_wallpaper.xml",
    OVERLAY
    / "overlay/frameworks/base/core/res/res/values-sw600dp-nodpi-v13/default_wallpaper.xml",
    OVERLAY
    / "overlay/frameworks/base/core/res/res/values-sw720dp-nodpi-v13/default_wallpaper.xml",
)
EXPECTED_SHA256 = "1d5afe1c57a9ccb75c59d6fa7dc5727c2cc8f0733a72735ffac9ea5d6518dad1"


class DefaultWallpaperOverlayTests(unittest.TestCase):
    def test_source_is_the_reviewed_user_asset(self) -> None:
        self.assertTrue(SOURCE.is_file())
        self.assertFalse(SOURCE.is_symlink())
        self.assertEqual(
            hashlib.sha256(SOURCE.read_bytes()).hexdigest(), EXPECTED_SHA256
        )
        self.assertFalse(LEGACY_SOURCE.exists())

    def test_every_aosp_default_wallpaper_qualifier_uses_one_jpeg_reference(self) -> None:
        for alias in ALIASES:
            self.assertTrue(alias.is_file(), alias)
            self.assertFalse(alias.is_symlink(), alias)
            text = alias.read_text(encoding="utf-8")
            self.assertNotIn("<bitmap", text)
            self.assertIn(
                '<itemtype="drawable"name="default_wallpaper">@drawable/meomeo_default_wallpaper</item>',
                "".join(text.split()),
            )
            self.assertNotIn("@drawable/default_wallpaper", text)

    def test_build_runs_source_and_compiled_wallpaper_gates(self) -> None:
        build_script = (ROOT / "Scripts/build-android-guest.sh").read_text()
        self.assertIn("Scripts/validate-default-wallpaper.py", build_script)
        self.assertIn('--overlay-root "$OVERLAY_SRC"', build_script)
        self.assertIn("--framework-res \"$FRAMEWORK_RES_APK\"", build_script)
        self.assertIn("FRAMEWORK_RES_OVERLAY_APK=", build_script)
        self.assertIn("--compiled-overlay \"$FRAMEWORK_RES_OVERLAY_APK\"", build_script)
        self.assertIn("IDMAP2_PATH=\"${AOSP_HOST_OUT_EXECUTABLES}/idmap2\"", build_script)
        self.assertIn("--idmap2 \"$IDMAP2_PATH\"", build_script)
        self.assertIn("WALLPAPER_RESOURCE_PROOF_SHA256", build_script)

    def test_source_validator_accepts_overlay(self) -> None:
        validator = ROOT / "Scripts/validate-default-wallpaper.py"
        result = subprocess.run(
            [sys.executable, str(validator), "--overlay-root", str(OVERLAY)],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_compiled_validator_records_offline_rro_mapping_contract(self) -> None:
        validator = (ROOT / "Scripts/validate-default-wallpaper.py").read_text()
        self.assertIn("validate_idmap_wallpaper_binding", validator)
        self.assertIn("qualifier_lookups", validator)
        self.assertIn("offline-probe-ignore-overlayable", validator)

    def test_compiled_aapt2_reference_table_accepts_three_jpeg_qualifiers(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "validate_default_wallpaper",
            ROOT / "Scripts/validate-default-wallpaper.py",
        )
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        dump = """\
    resource 0x7f050000 drawable/default_wallpaper
      (nodpi) @drawable/meomeo_default_wallpaper
      (sw600dp-nodpi) @drawable/meomeo_default_wallpaper
      (sw720dp-nodpi) @drawable/meomeo_default_wallpaper
    resource 0x7f050001 drawable/meomeo_default_wallpaper
"""
        entries = module.compiled_reference_entries(dump)
        self.assertEqual(
            set(entries),
            {"nodpi", "sw600dp-nodpi", "sw720dp-nodpi"},
        )
        self.assertTrue(
            all(entry["type"] == "TYPE_REFERENCE" for entry in entries.values())
        )
        self.assertTrue(
            all(
                entry["payload"]
                == "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg"
                for entry in entries.values()
            )
        )

    def test_compiled_aapt2_rejects_xml_bitmap_wrapper(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "validate_default_wallpaper",
            ROOT / "Scripts/validate-default-wallpaper.py",
        )
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        dump = """\
    resource 0x7f050000 drawable/default_wallpaper
      (nodpi) (file) res/drawable-nodpi-v4/default_wallpaper.xml type=XML
      (sw600dp-nodpi) (file) res/drawable-sw600dp-nodpi-v13/default_wallpaper.xml type=XML
      (sw720dp-nodpi) (file) res/drawable-sw720dp-nodpi-v13/default_wallpaper.xml type=XML
"""
        with self.assertRaises(module.WallpaperValidationError):
            module.compiled_reference_entries(dump)

    def test_idmap_reference_lookup_binds_numeric_id_to_compiled_jpeg(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "validate_default_wallpaper",
            ROOT / "Scripts/validate-default-wallpaper.py",
        )
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        proof = module.parse_idmap_reference_lookup(
            "cookie=1 config='nodpi' value=dataType=0x01 data=0x02050001",
            "nodpi",
            "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
            "0x7f050001",
        )
        self.assertEqual(proof["type"], "TYPE_REFERENCE")
        self.assertEqual(proof["resolved_resource_id"], "0x02050001")
        self.assertEqual(
            proof["resolved_path"],
            "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
        )

    def test_idmap_reference_lookup_rejects_wrong_resource_id(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "validate_default_wallpaper",
            ROOT / "Scripts/validate-default-wallpaper.py",
        )
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with self.assertRaises(module.WallpaperValidationError):
            module.parse_idmap_reference_lookup(
                "cookie=1 config='nodpi' value=dataType=0x01 data=0x02050002",
                "nodpi",
                "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                "0x7f050001",
            )


if __name__ == "__main__":
    unittest.main()
