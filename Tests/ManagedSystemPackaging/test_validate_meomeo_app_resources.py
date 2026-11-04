#!/usr/bin/env python3
"""Tool-backed tests for the compiled MeoMeo APK resource contract."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import os
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/validate-meomeo-app-resources.py"
MODULE_SPEC = importlib.util.spec_from_file_location("validate_meomeo_app_resources", SCRIPT)
assert MODULE_SPEC is not None and MODULE_SPEC.loader is not None
MODULE = importlib.util.module_from_spec(MODULE_SPEC)
MODULE_SPEC.loader.exec_module(MODULE)


PLATFORM_CERT = "c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8"


class CompiledMeomeoResourceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-app-resources-")
        self.root = Path(self.temp.name)
        self.aapt2 = self.root / "aapt2"
        self.apksigner = self.root / "apksigner"
        self.aapt2.write_text(
            """#!/usr/bin/env python3
import pathlib
import sys

apk = pathlib.Path(sys.argv[-1])
name = apk.name
if 'badging' in sys.argv:
    if name.startswith('old-root'):
        print("package: name='dev.meomeoplayer.root' versionCode='2026102102' versionName='0.5.1'")
        print("launchable-activity: name='dev.meomeoplayer.root.MainActivity' label='' icon=''")
    elif name.startswith('root') or name.startswith('missing-root'):
        print("package: name='dev.meomeoplayer.root' versionCode='2026102503' versionName='0.5.13'")
        print("launchable-activity: name='dev.meomeoplayer.root.MainActivity' label='' icon=''")
    elif name.startswith('current-home'):
        print("package: name='dev.meomeoplayer.home' versionCode='2026102508' versionName='0.9.27'")
        print("launchable-activity: name='dev.meomeoplayer.home.MainActivity' label='' icon=''")
    elif name.startswith('old'):
        print("package: name='dev.meomeoplayer.home' versionCode='2026101711' versionName='0.8.0'")
        print("launchable-activity: name='dev.meomeoplayer.home.MainActivity' label='' icon=''")
    else:
        print("package: name='dev.meomeoplayer.home' versionCode='2026102507' versionName='0.9.26'")
        print("launchable-activity: name='dev.meomeoplayer.home.MainActivity' label='' icon=''")
elif 'resources' in sys.argv:
    if name.startswith('old-root') or name.startswith('root') or name.startswith('missing-root'):
        print('  type drawable id=02 entryCount=4')
        if not name.startswith('missing-root-drawable'):
            print('    resource 0x7f020000 drawable/ic_root_foreground')
            print('    resource 0x7f020001 drawable/phosphor_magnifying_glass_bold')
            if not name.startswith('missing-root-shield-id'):
                print('    resource 0x7f020002 drawable/phosphor_shield_check_bold')
            print('    resource 0x7f020003 drawable/phosphor_x_bold')
        print('  type mipmap id=03 entryCount=1')
        if not name.startswith('missing-root-adaptive'):
            print('    resource 0x7f030000 mipmap/ic_launcher')
    else:
        print('  type color id=00 entryCount=1')
        if not name.startswith('missing-home-color-id'):
            print('    resource 0x7f000000 color/meomeo_home_icon_background')
        print('  type anim id=01 entryCount=2')
        print('    resource 0x7f010000 anim/meomeo_home_enter')
        print('    resource 0x7f010001 anim/meomeo_home_exit')
        print('  type drawable id=02 entryCount=9')
        if name == 'missing-home.apk':
            print('    resource 0x7f020000 drawable/meomeo_folder')
            print('    resource 0x7f020001 drawable/meomeo_root')
        else:
            print('    resource 0x7f020000 drawable/meomeo_folder')
            print('    resource 0x7f020001 drawable/meomeo_root')
            print('    resource 0x7f020002 drawable/meomeo_settings')
        if not name.startswith('missing-home-adaptive-id'):
            print('    resource 0x7f020003 drawable/ic_home_foreground')
        if not name.startswith('missing-home-phosphor-id'):
            print('    resource 0x7f020010 drawable/phosphor_folder_simple_bold')
            print('    resource 0x7f020011 drawable/phosphor_gear_bold')
            print('    resource 0x7f020012 drawable/phosphor_magnifying_glass_bold')
            print('    resource 0x7f020013 drawable/phosphor_shield_check_bold')
            print('    resource 0x7f020014 drawable/phosphor_x_bold')
        if name.startswith('current-home') and not name.startswith('current-home-missing-regular'):
            print('    resource 0x7f020020 drawable/phosphor_folder_simple_regular')
            print('    resource 0x7f020021 drawable/phosphor_gear_regular')
            print('    resource 0x7f020022 drawable/phosphor_magnifying_glass_regular')
            print('    resource 0x7f020023 drawable/phosphor_shield_check_regular')
            print('    resource 0x7f020024 drawable/phosphor_x_regular')
        print('  type mipmap id=03 entryCount=1')
        if not name.startswith('missing-home-adaptive-id'):
            print('    resource 0x7f030000 mipmap/ic_launcher')
""",
            encoding="utf-8",
        )
        self.apksigner.write_text(
            f"""#!/usr/bin/env python3
import pathlib
import sys

apk = pathlib.Path(sys.argv[-1])
signer = '{PLATFORM_CERT}'
if apk.name.startswith('mismatch'):
    signer = 'f' * 64
print('Verified using v3 scheme (APK Signature Scheme v3): true')
print('Signer #1 certificate SHA-256 digest: ' + signer)
""",
            encoding="utf-8",
        )
        self.aapt2.chmod(0o755)
        self.apksigner.chmod(0o755)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def apk(
        self,
        name: str,
        *,
        include_payloads: bool = True,
        empty_payload: str | None = None,
    ) -> Path:
        path = self.root / name
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("AndroidManifest.xml", b"compiled manifest")
            archive.writestr("resources.arsc", b"compiled resource table")
            if include_payloads:
                if name.startswith("old-root") or name.startswith("root") or name.startswith("missing-root"):
                    entries = (
                        "res/drawable/ic_root_foreground.xml",
                        "res/drawable/phosphor_magnifying_glass_bold.xml",
                        "res/drawable/phosphor_shield_check_bold.xml",
                        "res/drawable/phosphor_x_bold.xml",
                        "res/mipmap-anydpi-v26/ic_launcher.xml",
                    )
                else:
                    entries = (
                        "res/anim/meomeo_home_enter.xml",
                        "res/anim/meomeo_home_exit.xml",
                        "res/drawable-nodpi-v4/meomeo_folder.png",
                        "res/drawable-nodpi-v4/meomeo_root.png",
                        "res/drawable-nodpi-v4/meomeo_settings.png",
                        "res/drawable/ic_home_foreground.xml",
                        "res/drawable/phosphor_folder_simple_bold.xml",
                        "res/drawable/phosphor_gear_bold.xml",
                        "res/drawable/phosphor_magnifying_glass_bold.xml",
                        "res/drawable/phosphor_shield_check_bold.xml",
                        "res/drawable/phosphor_x_bold.xml",
                        "res/mipmap-anydpi-v26/ic_launcher.xml",
                    )
                    if name.startswith("current-home"):
                        entries += (
                            "res/drawable/phosphor_folder_simple_regular.xml",
                            "res/drawable/phosphor_gear_regular.xml",
                            "res/drawable/phosphor_magnifying_glass_regular.xml",
                            "res/drawable/phosphor_shield_check_regular.xml",
                            "res/drawable/phosphor_x_regular.xml",
                        )
                if name == "missing-home-phosphor-payload.apk":
                    entries = tuple(
                        entry
                        for entry in entries
                        if entry != "res/drawable/phosphor_shield_check_bold.xml"
                    )
                if name == "missing-home-adaptive-payload.apk":
                    entries = tuple(
                        entry
                        for entry in entries
                        if entry != "res/drawable/ic_home_foreground.xml"
                    )
                if name == "current-home-missing-regular-payload.apk":
                    entries = tuple(
                        entry
                        for entry in entries
                        if entry != "res/drawable/phosphor_shield_check_regular.xml"
                    )
                if name == "missing-root-adaptive-payload.apk":
                    entries = tuple(
                        entry
                        for entry in entries
                        if entry != "res/mipmap-anydpi-v26/ic_launcher.xml"
                    )
                if name == "missing-root-shield-payload.apk":
                    entries = tuple(
                        entry
                        for entry in entries
                        if entry != "res/drawable/phosphor_shield_check_bold.xml"
                    )
                for entry in entries:
                    archive.writestr(entry, b"" if entry == empty_payload else b"payload")
        return path

    def validate(
        self,
        home: Path,
        root: Path,
        root_manifest: Path | None = None,
        home_manifest: Path | None = None,
    ):
        return MODULE.validate(
            home,
            root,
            self.aapt2,
            self.apksigner,
            PLATFORM_CERT,
            root_manifest,
            home_manifest,
        )

    def test_validates_compiled_table_payloads_versions_and_shared_platform_signer(self) -> None:
        result = self.validate(self.apk("home.apk"), self.apk("root.apk"))
        self.assertEqual(result["status"], "PASSED")
        self.assertEqual(result["platform_cert_sha256"], PLATFORM_CERT)
        self.assertEqual(
            result["apps"]["home"]["compiled_resources"],
            [
                "anim/meomeo_home_enter",
                "anim/meomeo_home_exit",
                "color/meomeo_home_icon_background",
                "drawable/ic_home_foreground",
                "drawable/meomeo_folder",
                "drawable/meomeo_root",
                "drawable/meomeo_settings",
                "drawable/phosphor_folder_simple_bold",
                "drawable/phosphor_gear_bold",
                "drawable/phosphor_magnifying_glass_bold",
                "drawable/phosphor_shield_check_bold",
                "drawable/phosphor_x_bold",
                "mipmap/ic_launcher",
            ],
        )
        self.assertEqual(
            result["apps"]["root"]["compiled_resources"],
            [
                "drawable/ic_root_foreground",
                "drawable/phosphor_magnifying_glass_bold",
                "drawable/phosphor_shield_check_bold",
                "drawable/phosphor_x_bold",
                "mipmap/ic_launcher",
            ],
        )

    def test_records_and_enforces_root_source_contract(self) -> None:
        manifest = self.root / "AndroidManifest.xml"
        manifest.write_text(
            """<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"
    package=\"dev.meomeoplayer.root\"
    android:versionCode=\"2026102503\"
    android:versionName=\"0.5.13\" />\n""",
            encoding="utf-8",
        )
        result = self.validate(self.apk("home.apk"), self.apk("root.apk"), manifest)
        self.assertEqual(result["source_contract"]["root_version_code"], 2026102503)
        self.assertEqual(result["source_contract"]["root_version_name"], "0.5.13")
        self.assertEqual(result["source_contract"]["root_manifest_sha256"], MODULE.sha256(manifest))

    def test_records_and_enforces_home_source_contract(self) -> None:
        manifest = self.root / "HomeManifest.xml"
        manifest.write_text(
            """<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"
    package=\"dev.meomeoplayer.home\"
    android:versionCode=\"2026102507\"
    android:versionName=\"0.9.26\" />\n""",
            encoding="utf-8",
        )
        result = self.validate(self.apk("home.apk"), self.apk("root.apk"), home_manifest=manifest)
        self.assertEqual(result["source_contracts"]["home"]["version_code"], 2026102507)
        self.assertEqual(result["source_contracts"]["home"]["version_name"], "0.9.26")
        self.assertEqual(
            result["source_contracts"]["home"]["manifest_sha256"],
            MODULE.sha256(manifest),
        )

    def test_rejects_home_apk_without_compiled_drawable_resource(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "missing compiled resource IDs"):
            self.validate(self.apk("missing-home.apk"), self.apk("root.apk"))

    def test_rejects_home_apk_without_compiled_phosphor_resource_id(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "phosphor_shield_check_bold"):
            self.validate(
                self.apk("missing-home-phosphor-id.apk"),
                self.apk("root.apk"),
            )

    def test_rejects_home_apk_without_compiled_adaptive_icon_resource_id(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "ic_home_foreground|mipmap/ic_launcher"):
            self.validate(
                self.apk("missing-home-adaptive-id.apk"),
                self.apk("root.apk"),
            )

    def test_rejects_home_apk_without_compiled_adaptive_icon_color_resource_id(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "meomeo_home_icon_background"):
            self.validate(
                self.apk("missing-home-color-id.apk"),
                self.apk("root.apk"),
            )

    def test_rejects_home_apk_without_phosphor_payload_even_when_id_is_compiled(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "phosphor_shield_check_bold"):
            self.validate(
                self.apk("missing-home-phosphor-payload.apk"),
                self.apk("root.apk"),
            )

    def test_rejects_home_apk_without_adaptive_icon_payload_even_when_id_is_compiled(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "ic_home_foreground"):
            self.validate(
                self.apk("missing-home-adaptive-payload.apk"),
                self.apk("root.apk"),
            )

    def test_rejects_root_apk_without_compiled_adaptive_icon_resource_id(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "mipmap/ic_launcher"):
            self.validate(
                self.apk("home.apk"),
                self.apk("missing-root-adaptive-id.apk"),
            )

    def test_rejects_root_apk_without_compiled_notification_icon_resource_id(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "phosphor_shield_check_bold"):
            self.validate(
                self.apk("home.apk"),
                self.apk("missing-root-shield-id.apk"),
            )

    def test_rejects_root_apk_without_adaptive_icon_payload_even_when_id_is_compiled(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "mipmap/ic_launcher"):
            self.validate(
                self.apk("home.apk"),
                self.apk("missing-root-adaptive-payload.apk"),
            )

    def test_rejects_root_apk_without_notification_icon_payload_even_when_id_is_compiled(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "phosphor_shield_check_bold"):
            self.validate(
                self.apk("home.apk"),
                self.apk("missing-root-shield-payload.apk"),
            )

    def test_rejects_stale_home_version_even_when_resources_are_present(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "must be version"):
            self.validate(self.apk("old-home.apk"), self.apk("root.apk"))

    def test_rejects_stale_root_version_even_when_resources_are_present(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "must be version"):
            self.validate(self.apk("home.apk"), self.apk("old-root.apk"))

    def test_rejects_missing_root_apk(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "root APK must be a regular file"):
            self.validate(self.apk("home.apk"), self.root / "missing-root.apk")

    def test_source_manifest_version_is_authoritative_for_root_apk(self) -> None:
        manifest = self.root / "AndroidManifest.xml"
        manifest.write_text(
            """<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"
    package=\"dev.meomeoplayer.root\"
    android:versionCode=\"2026102401\"
    android:versionName=\"0.6.0\" />\n""",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "must be version 2026102401/0.6.0"):
            self.validate(self.apk("home.apk"), self.apk("root.apk"), manifest)

    def test_current_home_source_requires_regular_phosphor_vectors(self) -> None:
        manifest = self.root / "Home927Manifest.xml"
        manifest.write_text(
            """<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"
    package=\"dev.meomeoplayer.home\"
    android:versionCode=\"2026102508\"
    android:versionName=\"0.9.27\" />\n""",
            encoding="utf-8",
        )
        result = self.validate(
            self.apk("current-home.apk"),
            self.apk("root.apk"),
            home_manifest=manifest,
        )
        self.assertEqual(result["source_contracts"]["home"]["version_name"], "0.9.27")
        self.assertIn(
            "drawable/phosphor_shield_check_regular",
            result["apps"]["home"]["compiled_resources"],
        )

    def test_current_home_rejects_missing_regular_phosphor_vector(self) -> None:
        manifest = self.root / "Home927Manifest.xml"
        manifest.write_text(
            """<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"
    package=\"dev.meomeoplayer.home\"
    android:versionCode=\"2026102508\"
    android:versionName=\"0.9.27\" />\n""",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(
            MODULE.ResourceValidationError,
            "phosphor_shield_check_regular",
        ):
            self.validate(
                self.apk("current-home-missing-regular.apk"),
                self.apk("root.apk"),
                home_manifest=manifest,
            )

    def test_home_source_manifest_version_is_authoritative_for_home_apk(self) -> None:
        manifest = self.root / "HomeManifest.xml"
        manifest.write_text(
            """<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\"
    package=\"dev.meomeoplayer.home\"
    android:versionCode=\"2026102312\"
    android:versionName=\"0.9.11\" />\n""",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "must be version 2026102312/0.9.11"):
            self.validate(self.apk("old-home.apk"), self.apk("root.apk"), home_manifest=manifest)

    def test_rejects_different_platform_signer(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "different certificates"):
            self.validate(self.apk("mismatch-home.apk"), self.apk("root.apk"))

    def test_rejects_empty_compiled_payload(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "empty compiled payload"):
            self.validate(
                self.apk(
                    "empty-home.apk",
                    empty_payload="res/drawable-nodpi-v4/meomeo_settings.png",
                ),
                self.apk("root.apk"),
            )


if __name__ == "__main__":
    unittest.main()
