#!/usr/bin/env python3
"""Synthetic tests for the external Google bundle staging boundary.

These tests never invoke adb, boot a guest, install an APK, or inspect Google
attestation.  They exercise only contract validation and fixed XML filtering.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
import zipfile


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "validate-meomeo-gms-bundle.py"
spec = importlib.util.spec_from_file_location("meomeo_gms_validator", SCRIPT)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class GoogleServicesBundleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-google-bundle-test-")
        self.root = Path(self.temp.name)
        self.bundle = self.root / "bundle"
        self.bundle.mkdir()
        self._write_apks()
        self._write_source_xmls()
        packages = {}
        for role, package in (
            ("play_store", "com.android.vending"),
            ("gms_core", "com.google.android.gms"),
            ("gsf", "com.google.android.gsf"),
        ):
            name = module.ROLES[role]["apk_name"]
            apk = self.bundle / name
            packages[role] = {
                "package": package,
                "apk": name,
                "sha256": digest(apk),
                "signer_cert_sha256": "a" * 64,
                "partition": module.ROLES[role]["partition"],
            }
        self.contract = {
            "schema": 1,
            "distribution": "operator-provided",
            "signing_lineage_verified": True,
            "packages": packages,
            "privileged_permissions": {
                "play_store": [
                    "android.permission.WRITE_SECURE_SETTINGS",
                    "com.android.permission.USE_INSTALLER_V2",
                ],
                "gms_core": ["com.android.voicemail.permission.READ_VOICEMAIL"],
                "gsf": ["android.permission.WRITE_GSERVICES"],
            },
        }
        (self.bundle / "bundle.json").write_text(json.dumps(self.contract), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _write_apks(self) -> None:
        for role in module.ROLES:
            apk = self.bundle / module.ROLES[role]["apk_name"]
            with zipfile.ZipFile(apk, "w") as archive:
                archive.writestr("AndroidManifest.xml", b"synthetic manifest")

    def _write_source_xmls(self) -> None:
        files = {
            "image/product/etc/permissions/privapp-permissions-google-p.xml": """<permissions>
  <privapp-permissions package="com.unrelated.google.app"><permission name="com.example.permission.UNRELATED" /></privapp-permissions>
  <privapp-permissions package="com.android.vending"><permission name="android.permission.WRITE_SECURE_SETTINGS" /><permission name="com.android.permission.USE_INSTALLER_V2" /><deny-permission name="android.permission.DUMP" /></privapp-permissions>
  <privapp-permissions package="com.google.android.gms"><permission name="com.android.voicemail.permission.READ_VOICEMAIL" /></privapp-permissions>
</permissions>
""",
            "image/system_ext/etc/permissions/privapp-permissions-google-se.xml": """<permissions>
  <privapp-permissions package="com.unrelated.google.app"><permission name="com.example.permission.UNRELATED" /></privapp-permissions>
  <privapp-permissions package="com.google.android.gsf"><permission name="android.permission.WRITE_GSERVICES" /></privapp-permissions>
</permissions>
""",
            "image/product/etc/permissions/split-permissions-google.xml": """<permissions>
  <split-permission name="com.google.android.gms.permission.ACTIVITY_RECOGNITION" targetSdk="29"><new-permission name="android.permission.ACTIVITY_RECOGNITION" /></split-permission>
</permissions>
""",
            "image/product/etc/sysconfig/google-hiddenapi-package-whitelist.xml": """<config>
  <hidden-api-whitelisted-app package="com.unrelated.google.app" />
  <hidden-api-whitelisted-app package="com.google.android.gsf" />
</config>
""",
            "image/product/etc/sysconfig/google-staged-installer-whitelist.xml": """<config>
  <whitelisted-staged-installer package="com.google.android.GoogleCamera" isModulesInstaller="true" />
  <whitelisted-staged-installer package="com.android.vending" isModulesInstaller="true" />
</config>
""",
            "image/product/etc/sysconfig/google.xml": """<config>
  <allow-in-power-save package="com.google.android.gms" />
  <allow-in-power-save package="com.unrelated.google.app" />
  <allow-implicit-broadcast action="com.google.android.checkin.CHECKIN_COMPLETE" />
  <allow-implicit-broadcast action="com.google.gservices.intent.action.GSERVICES_CHANGED" />
  <allow-implicit-broadcast action="com.google.gservices.intent.action.GSERVICES_OVERRIDE" />
  <allow-implicit-broadcast action="com.google.android.c2dm.intent.RECEIVE" />
  <allow-implicit-broadcast action="com.google.android.onetimeinitializer.ONE_TIME_INITIALIZED" />
  <allow-implicit-broadcast action="com.example.UNRELATED_BROADCAST" />
  <backup-transport-whitelisted-service service="com.google.android.gms/.backup.BackupTransportService" />
  <update-ownership package="com.google.android.gms" installer="com.android.vending" />
  <update-ownership package="com.google.android.verifier" installer="com.android.vending" />
</config>
""",
            "image/product/etc/sysconfig/google_build.xml": """<config>
  <feature name="com.google.android.feature.GOOGLE_BUILD" />
  <feature name="com.google.android.feature.GOOGLE_EXPERIENCE" />
  <feature name="com.google.android.feature.EXCHANGE_6_2" />
</config>
""",
        }
        for relative, text in files.items():
            path = self.bundle / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")

    def stage(self) -> Path:
        output = self.root / "staged"
        result = module.write_staged(self.bundle, self.contract, output, signing_lineage_verified=True)
        self.assertEqual(result["signing_lineage_verified"], True)
        return output

    def test_load_contract_accepts_valid_non_framework_permissions(self) -> None:
        loaded = module.load_contract(self.bundle)
        self.assertIn("com.android.permission.USE_INSTALLER_V2", loaded["privileged_permissions"]["play_store"])
        self.assertIn("com.android.voicemail.permission.READ_VOICEMAIL", loaded["privileged_permissions"]["gms_core"])

    def test_resolves_aosp_framework_apksigner_jar(self) -> None:
        host = self.root / "out/host/linux-x86"
        launcher = host / "bin/apksigner"
        jar = host / "framework/apksigner.jar"
        launcher.parent.mkdir(parents=True)
        jar.parent.mkdir(parents=True)
        launcher.write_text("#!/bin/sh\n", encoding="utf-8")
        jar.write_bytes(b"synthetic AOSP apksigner jar")

        resolved, layout = module.resolve_apksigner_jar(launcher)

        self.assertEqual(resolved, jar.resolve())
        self.assertEqual(layout, "aosp-framework")

    def test_resolver_keeps_pinned_launcher_order(self) -> None:
        launcher = self.root / "sdk/build-tools/36.1.0/apksigner"
        launcher.parent.mkdir(parents=True)
        launcher.write_text("#!/bin/sh\n", encoding="utf-8")
        colocated = launcher.parent / "apksigner.jar"
        sdk_jar = launcher.parent / "lib/apksigner.jar"
        colocated.write_bytes(b"co-located")
        sdk_jar.parent.mkdir()
        sdk_jar.write_bytes(b"sdk")

        resolved, layout = module.resolve_apksigner_jar(launcher)

        self.assertEqual(resolved, colocated.resolve())
        self.assertEqual(layout, "co-located")

        colocated.unlink()
        resolved, layout = module.resolve_apksigner_jar(launcher)
        self.assertEqual(resolved, sdk_jar.resolve())
        self.assertEqual(layout, "sdk-lib")

    def test_explicit_apksigner_jar_is_used_and_missing_is_rejected(self) -> None:
        launcher = self.root / "out/host/linux-x86/bin/apksigner"
        launcher.parent.mkdir(parents=True)
        launcher.write_text("#!/bin/sh\n", encoding="utf-8")
        explicit = self.root / "staged-tools/apksigner.jar"
        explicit.parent.mkdir()
        explicit.write_bytes(b"explicit matching AOSP jar")

        resolved, layout = module.resolve_apksigner_jar(launcher, explicit)

        self.assertEqual(resolved, explicit.resolve())
        self.assertEqual(layout, "explicit")
        with self.assertRaises(module.BundleError):
            module.resolve_apksigner_jar(launcher, self.root / "missing/apksigner.jar")

    def test_stages_filtered_core_xml_and_namespaced_make_include(self) -> None:
        output = self.stage()
        product_privapp = (output / "meomeoplayer-google/product/etc/permissions/privapp-permissions-meomeoplayer-gms-source.xml").read_text()
        self.assertIn("com.android.vending", product_privapp)
        self.assertIn("com.google.android.gms", product_privapp)
        self.assertIn("com.android.permission.USE_INSTALLER_V2", product_privapp)
        self.assertNotIn("com.unrelated.google.app", product_privapp)

        runtime = (output / "meomeoplayer-google/product/etc/sysconfig/meomeoplayer-google.xml").read_text()
        self.assertIn("com.google.android.gms", runtime)
        self.assertIn("com.android.vending", runtime)
        for action in module.GOOGLE_IMPLICIT_BROADCAST_ACTIONS:
            self.assertIn(action, runtime)
        self.assertNotIn("com.example.UNRELATED_BROADCAST", runtime)
        self.assertNotIn("com.google.android.verifier", runtime)
        self.assertNotIn("com.unrelated.google.app", runtime)

        makefile = (output / "gms-copy-files.mk").read_text()
        self.assertIn("MEOMEOPLAYER_GMS_COPY_FILES :=", makefile)
        self.assertIn("PRODUCT_COPY_FILES += $(MEOMEOPLAYER_GMS_COPY_FILES)", makefile)
        self.assertIn("meomeoplayer-google/product/etc/sysconfig/meomeoplayer-google.xml", makefile)
        self.assertIn("meomeoplayer-google/system_ext/etc/permissions/", makefile)
        self.assertNotIn("/etc/sysconfig/google.xml:", makefile)

        generated_permissions = (output / "product-privapp-permissions.xml").read_text()
        self.assertIn("com.android.permission.USE_INSTALLER_V2", generated_permissions)

    def test_preprocessed_imports_preserve_signed_apk_bytes(self) -> None:
        original_digests = {
            role: digest(self.bundle / module.ROLES[role]["apk_name"])
            for role in module.ROLES
        }

        output = self.stage()
        android_bp = (output / "Android.bp").read_text(encoding="utf-8")

        for role, spec in module.ROLES.items():
            apk_name = spec["apk_name"]
            module_name = spec["module"]
            source = self.bundle / apk_name
            staged = output / apk_name
            self.assertEqual(digest(source), original_digests[role])
            self.assertEqual(digest(staged), original_digests[role])

            start = android_bp.index(f'name: "{module_name}"')
            end = android_bp.index("}\n", start) + 1
            stanza = android_bp[start:end]
            self.assertIn("preprocessed: true", stanza)
            self.assertIn("enforce_uses_libs: false", stanza)
            self.assertIn("dex_preopt: { enabled: false }", stanza)

    def test_rejects_doctype_and_source_symlink(self) -> None:
        with self.assertRaises(module.BundleError):
            module.read_fixed_xml(self.bundle, "../outside.xml")

        source = self.bundle / "image/product/etc/sysconfig/google.xml"
        source.write_text("<!DOCTYPE config><config />\n", encoding="utf-8")
        with self.assertRaises(module.BundleError):
            self.stage()

        source.unlink()
        outside = self.root / "outside.xml"
        outside.write_text("<config />\n", encoding="utf-8")
        source.symlink_to(outside)
        with self.assertRaises(module.BundleError):
            self.stage()

    def test_rejects_invalid_permission_name(self) -> None:
        source = self.bundle / "image/product/etc/permissions/privapp-permissions-google-p.xml"
        source.write_text("""<permissions><privapp-permissions package="com.android.vending"><permission name="../escape" /></privapp-permissions></permissions>\n""", encoding="utf-8")
        with self.assertRaises(module.BundleError):
            self.stage()

    def test_rejects_unsupported_config_entry(self) -> None:
        source = self.bundle / "image/product/etc/sysconfig/google.xml"
        source.write_text("<config><unrelated-privilege package=\"com.android.vending\" /></config>\n", encoding="utf-8")
        with self.assertRaises(module.BundleError):
            self.stage()


if __name__ == "__main__":
    unittest.main()
