from __future__ import annotations

import hashlib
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
    / "overlay/frameworks/base/core/res/res/drawable-nodpi-v4/default_wallpaper.xml",
    OVERLAY
    / "overlay/frameworks/base/core/res/res/drawable-sw600dp-nodpi-v13/default_wallpaper.xml",
    OVERLAY
    / "overlay/frameworks/base/core/res/res/drawable-sw720dp-nodpi-v13/default_wallpaper.xml",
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

    def test_every_aosp_default_wallpaper_qualifier_uses_one_alias_source(self) -> None:
        for alias in ALIASES:
            self.assertTrue(alias.is_file(), alias)
            self.assertFalse(alias.is_symlink(), alias)
            text = alias.read_text(encoding="utf-8")
            self.assertIn("<bitmap", text)
            self.assertIn(
                'android:src="@drawable/meomeo_default_wallpaper"', text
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


if __name__ == "__main__":
    unittest.main()
