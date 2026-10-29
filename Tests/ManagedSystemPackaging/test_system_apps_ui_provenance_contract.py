#!/usr/bin/env python3
"""Focused tests for the native stock-app UI patch receipt contract.

The helper emits both shared MeoMeoUI hashes and app-local wrapper hashes.
These tests keep the two provenance layers independently bound at the package
boundary and exercise the rejection paths for an altered or unreviewed
wrapper.
"""

from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "package-meomeo-system.py"


def load_packager():
    spec = importlib.util.spec_from_file_location(
        "package_meomeo_system_ui_contract", SCRIPT
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SystemAppsUIProvenanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-system-apps-ui-")
        self.root = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _payload(self) -> dict[str, object]:
        module = self.module
        shared_sources = {
            f"src/dev/meomeoplayer/ui/{name}": digest
            for name, digest in module.SYSTEM_APPS_UI_PATCH_SHARED_UI_SHA256.items()
        }
        wrapper_paths = {
            "DeskClock": "src/com/android/deskclock/MeoMeoAlarmActionDrawable.java",
            "DocumentsUI": "src/com/android/documentsui/MeoMeoBottomSheetDrawable.java",
        }
        projects: dict[str, object] = {}
        for app, revision in module.SYSTEM_APPS_UI_PATCH_PROJECT_REVISIONS.items():
            project = f"/srv/meomeoplayer/aosp-android-16/packages/apps/{app}"
            patch_name = {
                "DeskClock": "deskclock-meomeoui.patch",
                "DocumentsUI": "documentsui-meomeoui.patch",
            }[app]
            patch_sha = {
                "DeskClock": module.SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256,
                "DocumentsUI": module.SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256,
            }[app]
            projects[app] = {
                "project": project,
                "revision": revision,
                "patch": f"/srv/meomeoplayer/source/GuestOS/apps/patches/{patch_name}",
                "patch_sha256": patch_sha,
                "android_bp_sha256": "a" * 64,
                "android_bp_state": "patched" if app == "DeskClock" else "base",
                "source_state": "applied",
                "status_lines": [],
                "source_hashes": {
                    **shared_sources,
                    wrapper_paths[app]: module.SYSTEM_APPS_UI_PATCH_APP_WRAPPER_SHA256[app],
                },
            }
        return {
            "schema": module.SYSTEM_APPS_UI_PATCH_RECEIPT_SCHEMA,
            "mode": "apply",
            "aosp_root": "/srv/meomeoplayer/aosp-android-16",
            "shared_ui_root": "/srv/meomeoplayer/source/GuestOS/apps/meomeoui",
            "shared_ui_sha256": dict(module.SYSTEM_APPS_UI_PATCH_SHARED_UI_SHA256),
            "app_wrapper_sha256": dict(module.SYSTEM_APPS_UI_PATCH_APP_WRAPPER_SHA256),
            "phosphor_assets": dict(module.SYSTEM_APPS_UI_PATCH_ASSET_SHA256),
            "projects": projects,
            "source_only": True,
            "runtime_verified": False,
        }

    def _validation_inputs(
        self, payload: dict[str, object]
    ) -> tuple[Path, dict[str, str], dict[str, str], dict[str, str]]:
        module = self.module
        receipt = self.root / module.SYSTEM_APPS_UI_PATCH_REPORT_FILENAME
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        records = {
            "system-apps-ui-patches-script": module.SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256,
            "system-apps-ui-patches-provenance": module.SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256,
            "system-apps-ui-patches-deskclock": module.SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256,
            "system-apps-ui-patches-documentsui": module.SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256,
            "system-apps-ui-patches-report": receipt_sha,
            "system-apps-ui-patches-report-export": receipt_sha,
        }
        artifacts = {
            module.SYSTEM_APPS_UI_PATCH_REPORT_FILENAME: receipt_sha,
        }
        guest_fields = {
            "system_apps_ui_patches_script_sha256": module.SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256,
            "system_apps_ui_patches_provenance_sha256": module.SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256,
            "system_apps_ui_patches_deskclock_sha256": module.SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256,
            "system_apps_ui_patches_documentsui_sha256": module.SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256,
            "system_apps_ui_patches_report_sha256": receipt_sha,
            "system_apps_ui_patches_report_export_sha256": receipt_sha,
        }
        return receipt, records, artifacts, guest_fields

    def test_accepts_helper_receipt_with_app_wrapper_hashes(self) -> None:
        receipt, records, artifacts, guest_fields = self._validation_inputs(self._payload())
        validated = self.module.validate_system_apps_ui_patch_receipt(
            receipt, records, artifacts, guest_fields
        )
        self.assertEqual(
            validated["app_wrapper_sha256"],
            self.module.SYSTEM_APPS_UI_PATCH_APP_WRAPPER_SHA256,
        )

    def test_rejects_wrapper_digest_tamper_and_unexpected_field(self) -> None:
        cases = (
            ("digest", lambda payload: payload["app_wrapper_sha256"].update({"DeskClock": "f" * 64}), "app-wrapper hashes"),
            ("field", lambda payload: payload.update({"unreviewed": True}), "unexpected fields"),
        )
        for name, mutate, message in cases:
            with self.subTest(name=name):
                payload = copy.deepcopy(self._payload())
                mutate(payload)
                receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
                with self.assertRaisesRegex(self.module.PackagingError, message):
                    self.module.validate_system_apps_ui_patch_receipt(
                        receipt, records, artifacts, guest_fields
                    )

    def test_rejects_app_local_wrapper_source_digest_tamper(self) -> None:
        payload = copy.deepcopy(self._payload())
        projects = payload["projects"]
        projects["DocumentsUI"]["source_hashes"][
            "src/com/android/documentsui/MeoMeoBottomSheetDrawable.java"
        ] = "f" * 64
        receipt, records, artifacts, guest_fields = self._validation_inputs(payload)
        with self.assertRaisesRegex(self.module.PackagingError, "source hashes are not pinned"):
            self.module.validate_system_apps_ui_patch_receipt(
                receipt, records, artifacts, guest_fields
            )


if __name__ == "__main__":
    unittest.main()
