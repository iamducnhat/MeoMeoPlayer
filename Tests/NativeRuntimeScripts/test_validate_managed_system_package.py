#!/usr/bin/env python3
"""Focused contract tests for the app's embedded AOSP package validator."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "validate-managed-system-package.py"
SPEC = importlib.util.spec_from_file_location("managed_system_validator", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class ManagedSystemPackageValidatorTests(unittest.TestCase):
    def make_package(self) -> Path:
        self.temp = tempfile.TemporaryDirectory()
        package = Path(self.temp.name) / "MeoMeoAndroid.meomeosystem"
        image_root = package / "system-images/android-36/meomeo/arm64-v8a"
        image_root.mkdir(parents=True)
        for name in MODULE.REQUIRED_IMAGE_BASENAMES:
            (image_root / name).write_bytes((name + "\n").encode("utf-8"))
        (package / "emulator/emulator").parent.mkdir(parents=True)
        (package / "emulator/emulator").write_bytes(b"signed-mach-o-placeholder")
        (package / "platform-tools/adb").parent.mkdir(parents=True)
        (package / "platform-tools/adb").write_bytes(b"adb")

        audit_images = []
        for name in sorted(MODULE.REQUIRED_IMAGE_BASENAMES):
            path = image_root / name
            relative = f"{MODULE.IMAGE_ROOT}{name}"
            audit_images.append({"path": relative, "sha256": digest(path.read_bytes())})
        audit = {
            "schema": MODULE.AOSP_AUDIT_SCHEMA,
            "status": "PASSED",
            "distribution_mode": MODULE.AOSP_MODE,
            "google_bundle_status": MODULE.AOSP_GOOGLE_STATUS,
            "google_bundle_sha256": None,
            "clean_source_checkout": True,
            "no_google_apks": True,
            "no_google_userdata": True,
            "no_userdata_accounts": True,
            "google_apk_count": 0,
            "userdata_account_count": 0,
            "google_package_names": [],
            "guest_image_files": audit_images,
        }
        audit_path = package / "provenance/guest/aosp-only-distribution-audit.json"
        audit_path.parent.mkdir(parents=True)
        audit_path.write_text(json.dumps(audit, sort_keys=True) + "\n", encoding="utf-8")

        guest = {
            "schema": MODULE.GUEST_SCHEMA,
            "product": MODULE.PRODUCT,
            "distribution_mode": MODULE.AOSP_MODE,
            "google_bundle_status": MODULE.AOSP_GOOGLE_STATUS,
            "google_bundle_sha256": None,
            "development_without_google": False,
            "play_store": False,
            "distribution_audit_path": "provenance/guest/aosp-only-distribution-audit.json",
        }
        host = {"schema": MODULE.HOST_SCHEMA, "product": MODULE.PRODUCT}
        (package / "provenance/guest/managed-guest-provenance.json").write_text(
            json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8"
        )
        (package / "provenance/host/managed-host-provenance.json").parent.mkdir(parents=True)
        (package / "provenance/host/managed-host-provenance.json").write_text(
            json.dumps(host, sort_keys=True) + "\n", encoding="utf-8"
        )

        files = []
        for path in sorted(p for p in package.rglob("*") if p.is_file()):
            relative = path.relative_to(package).as_posix()
            files.append({"path": relative, "kind": "regular", "size": path.stat().st_size, "sha256": digest(path.read_bytes())})
        manifest = {
            "schema": MODULE.SYSTEM_SCHEMA,
            "release_id": "test-aosp-only",
            "display_name": "MeoMeo Android",
            "package_id": MODULE.PACKAGE_ID,
            "product": MODULE.PRODUCT,
            "product_id": MODULE.PRODUCT_ID,
            "variant": "userdebug",
            "abi": MODULE.ABI,
            "api_level": MODULE.API_LEVEL,
            "files": files,
            "guest_source_provenance": {
                "path": "provenance/guest/managed-guest-provenance.json",
                "sha256": digest((package / "provenance/guest/managed-guest-provenance.json").read_bytes()),
            },
            "host_source_provenance": {
                "path": "provenance/host/managed-host-provenance.json",
                "sha256": digest((package / "provenance/host/managed-host-provenance.json").read_bytes()),
            },
        }
        (package / "system.json").write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")
        return package

    def tearDown(self) -> None:
        if hasattr(self, "temp"):
            self.temp.cleanup()

    def test_valid_package_and_self_compare(self) -> None:
        package = self.make_package()
        result = MODULE.validate_package(package)
        self.assertEqual(result["status"], "validated")
        compared = MODULE.compare_packages(str(package), str(package))
        self.assertEqual(compared["status"], "byte-identical")

    def test_inventory_mutation_is_rejected(self) -> None:
        package = self.make_package()
        (package / "emulator/emulator").write_bytes(b"changed")
        with self.assertRaises(MODULE.ValidationError):
            MODULE.validate_package(package)

    def test_google_marker_in_image_path_is_rejected(self) -> None:
        package = self.make_package()
        forbidden = package / "system-images/android-36/meomeo/arm64-v8a/google-services.apk"
        forbidden.write_bytes(b"google")
        with self.assertRaises(MODULE.ValidationError):
            MODULE.validate_package(package)


if __name__ == "__main__":
    unittest.main()
