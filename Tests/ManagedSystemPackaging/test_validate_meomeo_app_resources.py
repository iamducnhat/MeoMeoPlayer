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
    if name.startswith('root'):
        print("package: name='dev.meomeoplayer.root' versionCode='2026102101' versionName='0.5.0'")
        print("launchable-activity: name='dev.meomeoplayer.root.MainActivity' label='' icon=''")
    elif name.startswith('old'):
        print("package: name='dev.meomeoplayer.home' versionCode='2026101711' versionName='0.8.0'")
        print("launchable-activity: name='dev.meomeoplayer.home.MainActivity' label='' icon=''")
    else:
        print("package: name='dev.meomeoplayer.home' versionCode='2026102101' versionName='0.9.0'")
        print("launchable-activity: name='dev.meomeoplayer.home.MainActivity' label='' icon=''")
elif 'resources' in sys.argv and not name.startswith('root'):
    print('  type anim id=01 entryCount=2')
    print('    resource 0x7f010000 anim/meomeo_home_enter')
    print('    resource 0x7f010001 anim/meomeo_home_exit')
    print('  type drawable id=02 entryCount=3')
    if not name.startswith('missing'):
        print('    resource 0x7f020000 drawable/meomeo_folder')
        print('    resource 0x7f020001 drawable/meomeo_root')
        print('    resource 0x7f020002 drawable/meomeo_settings')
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
                for entry in (
                    "res/anim/meomeo_home_enter.xml",
                    "res/anim/meomeo_home_exit.xml",
                    "res/drawable-nodpi-v4/meomeo_folder.png",
                    "res/drawable-nodpi-v4/meomeo_root.png",
                    "res/drawable-nodpi-v4/meomeo_settings.png",
                ):
                    archive.writestr(entry, b"" if entry == empty_payload else b"payload")
        return path

    def validate(self, home: Path, root: Path):
        return MODULE.validate(
            home,
            root,
            self.aapt2,
            self.apksigner,
            PLATFORM_CERT,
        )

    def test_validates_compiled_table_payloads_versions_and_shared_platform_signer(self) -> None:
        result = self.validate(self.apk("home.apk"), self.apk("root.apk", include_payloads=False))
        self.assertEqual(result["status"], "PASSED")
        self.assertEqual(result["platform_cert_sha256"], PLATFORM_CERT)
        self.assertEqual(
            result["apps"]["home"]["compiled_resources"],
            [
                "anim/meomeo_home_enter",
                "anim/meomeo_home_exit",
                "drawable/meomeo_folder",
                "drawable/meomeo_root",
                "drawable/meomeo_settings",
            ],
        )

    def test_rejects_home_apk_without_compiled_drawable_resource(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "missing compiled resource IDs"):
            self.validate(self.apk("missing-home.apk"), self.apk("root.apk", include_payloads=False))

    def test_rejects_stale_home_version_even_when_resources_are_present(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "must be version"):
            self.validate(self.apk("old-home.apk"), self.apk("root.apk", include_payloads=False))

    def test_rejects_different_platform_signer(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "different certificates"):
            self.validate(self.apk("mismatch-home.apk"), self.apk("root.apk", include_payloads=False))

    def test_rejects_empty_compiled_payload(self) -> None:
        with self.assertRaisesRegex(MODULE.ResourceValidationError, "empty compiled payload"):
            self.validate(
                self.apk(
                    "empty-home.apk",
                    empty_payload="res/drawable-nodpi-v4/meomeo_settings.png",
                ),
                self.apk("root.apk", include_payloads=False),
            )


if __name__ == "__main__":
    unittest.main()
