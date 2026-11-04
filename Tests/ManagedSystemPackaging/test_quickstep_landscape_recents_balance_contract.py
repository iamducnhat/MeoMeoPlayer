#!/usr/bin/env python3
"""Focused managed-package checks for the bounded Recents balance receipt."""

from __future__ import annotations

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
        "package_meomeo_landscape_recents_balance_contract", SCRIPT
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class QuickstepLandscapeRecentsBalanceContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.module = load_packager()
        self.temp = tempfile.TemporaryDirectory(
            prefix="meomeo-landscape-recents-balance-contract-"
        )
        self.root = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _receipt_payload(self) -> dict[str, object]:
        return {
            "schema": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_SCHEMA,
            "status": "already_applied",
            "aosp_tag": self.module.AOSP_TAG,
            "source_relative": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE,
            "source_before_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "source_after_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "source_preimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PREIMAGE_SHA256,
            "source_postimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "source_files": {
                "recents_view": {
                    "relative": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE,
                    "before_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
                    "after_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
                    "preimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PREIMAGE_SHA256,
                    "postimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
                },
                "task_view": {
                    "relative": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE,
                    "before_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
                    "after_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
                    "preimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PREIMAGE_SHA256,
                    "postimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
                },
                "clear_all_button": {
                    "relative": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE,
                    "before_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
                    "after_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
                    "preimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
                    "postimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
                },
            },
            "patch_relative": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RELATIVE,
            "patch_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256,
            "policy": dict(self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_POLICY),
            "lineage": {
                "migration_required": True,
                "predecessor_patch_relative": "GuestOS/navigation/quickstep-landscape-recents-balance-v2.patch",
                "predecessor_patch_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256,
                "predecessor_source_postimage_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256,
            },
            "runtime_claim": False,
            "build_claim": False,
        }

    def _validation_inputs(self) -> tuple[Path, dict[str, str], dict[str, str], dict[str, str]]:
        receipt = self.root / self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME
        receipt.write_text(
            json.dumps(self._receipt_payload(), sort_keys=True) + "\n",
            encoding="utf-8",
        )
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        report_sha = receipt_sha
        records = {
            "quickstep-landscape-recents-balance-patch-script": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256,
            "quickstep-landscape-recents-balance-patch": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256,
            "quickstep-landscape-recents-balance-provenance": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256,
            "quickstep-landscape-recents-balance-patch-report": report_sha,
            "quickstep-landscape-recents-balance-patch-report-export": receipt_sha,
            "quickstep-landscape-recents-balance-source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "quickstep-landscape-recents-balance-task-view-source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
            "quickstep-landscape-recents-balance-clear-all-source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
        }
        artifacts = {
            self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME: receipt_sha
        }
        fields = {
            "quickstep_landscape_recents_balance_patch_script_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256,
            "quickstep_landscape_recents_balance_patch_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256,
            "quickstep_landscape_recents_balance_provenance_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256,
            "quickstep_landscape_recents_balance_patch_status": "already_applied",
            "quickstep_landscape_recents_balance_source_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_source_before_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_source_after_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_task_view_source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE,
            "quickstep_landscape_recents_balance_task_view_source_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_task_view_source_before_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_task_view_source_after_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_clear_all_source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE,
            "quickstep_landscape_recents_balance_clear_all_source_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_clear_all_source_before_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_clear_all_source_after_sha256": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
            "quickstep_landscape_recents_balance_patch_report_sha256": report_sha,
            "quickstep_landscape_recents_balance_patch_report_export_sha256": receipt_sha,
            "quickstep_landscape_recents_balance_runtime_verified": "false",
        }
        return receipt, records, artifacts, fields

    def test_helper_and_build_script_pin_the_actual_recents_source_contract(self) -> None:
        helper = REPO / self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_RELATIVE
        patch = REPO / self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RELATIVE
        provenance = REPO / self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_RELATIVE
        self.assertEqual(
            hashlib.sha256(helper.read_bytes()).hexdigest(),
            self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256,
        )
        self.assertEqual(
            hashlib.sha256(patch.read_bytes()).hexdigest(),
            self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256,
        )
        self.assertEqual(
            hashlib.sha256(provenance.read_bytes()).hexdigest(),
            self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256,
        )
        builder = (REPO / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        self.assertIn(
            f'QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE="{self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE}"',
            builder,
        )
        self.assertIn(
            "QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT",
            builder,
        )

    def test_build_reentry_reverses_balance_before_modern_and_reapplies_after(self) -> None:
        builder = (REPO / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        prepare = builder.index("--prepare-for-modern")
        modern = builder.index(
            'python3 "$QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT"'
        )
        reapply = builder.index(
            'log "applying the pinned Quickstep landscape Recents balance source patch"'
        )
        self.assertLess(prepare, modern)
        self.assertLess(modern, reapply)
        self.assertIn(
            '--existing-report "$QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT"',
            builder,
        )
        self.assertIn(
            'QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_MODERN_PREP_REPORT',
            builder,
        )

    def test_packager_accepts_repeat_receipt_and_binds_actual_source_role(self) -> None:
        receipt, records, artifacts, fields = self._validation_inputs()
        validated = self.module.validate_quickstep_landscape_recents_balance_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(validated["status"], "already_applied")
        records["quickstep-landscape-recents-balance-source"] = "a" * 64
        with self.assertRaisesRegex(
            self.module.PackagingError,
            "landscape Recents balance source",
        ):
            self.module.validate_quickstep_landscape_recents_balance_patch_receipt(
                receipt, records, artifacts, fields
            )

    def test_packager_requires_matching_balance_diagnostics_lineage_and_boundary(self) -> None:
        m = self.module
        current_balance = {
            "schema": m.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_SCHEMA,
            "source_after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
            "source_files": {
                "recents_view": {
                    "after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
                }
            },
        }
        current_diagnostics = {
            "patch_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256,
            "source_before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256,
            "source_files": {
                "recents_view": {
                    "before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256,
                }
            },
        }
        self.assertIsNone(
            m.validate_quickstep_landscape_recents_layer_parity(
                current_balance, current_diagnostics
            )
        )

        legacy_balance = {
            "schema": "meomeoplayer.quickstep-landscape-recents-balance.v2",
            "source_after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256,
            "source_files": {
                "recents_view": {
                    "after_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256,
                }
            },
        }
        legacy_diagnostics = {
            "patch_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256,
            "source_before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_PREIMAGE_SHA256,
            "source_files": {
                "recents_view": {
                    "before_sha256": m.QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_PREIMAGE_SHA256,
                }
            },
        }
        self.assertIsNone(
            m.validate_quickstep_landscape_recents_layer_parity(
                legacy_balance, legacy_diagnostics
            )
        )

        with self.assertRaisesRegex(m.PackagingError, "lineage family mismatch"):
            m.validate_quickstep_landscape_recents_layer_parity(
                current_balance, legacy_diagnostics
            )
        with self.assertRaisesRegex(m.PackagingError, "lineage family mismatch"):
            m.validate_quickstep_landscape_recents_layer_parity(
                legacy_balance, current_diagnostics
            )

        broken_boundary = dict(current_diagnostics)
        broken_boundary["source_before_sha256"] = "0" * 64
        broken_boundary["source_files"] = {
            "recents_view": {"before_sha256": "0" * 64}
        }
        with self.assertRaisesRegex(m.PackagingError, "diagnostics preimage changed"):
            m.validate_quickstep_landscape_recents_layer_parity(
                current_balance, broken_boundary
            )

    def test_packager_accepts_the_archived_v2_predecessor_tuple(self) -> None:
        receipt, records, artifacts, fields = self._validation_inputs()
        payload = self._receipt_payload()
        old_preimage = self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_PREIMAGE_SHA256
        old_postimage = self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256
        payload["schema"] = "meomeoplayer.quickstep-landscape-recents-balance.v2"
        payload.pop("lineage")
        payload["patch_sha256"] = self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256
        payload["source_before_sha256"] = old_postimage
        payload["source_after_sha256"] = old_postimage
        payload["source_preimage_sha256"] = old_preimage
        payload["source_postimage_sha256"] = old_postimage
        payload["source_files"]["recents_view"].update(
            before_sha256=old_postimage,
            after_sha256=old_postimage,
            preimage_sha256=old_preimage,
            postimage_sha256=old_postimage,
        )
        receipt.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = hashlib.sha256(receipt.read_bytes()).hexdigest()
        for role, digest in {
            "quickstep-landscape-recents-balance-patch-script": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SCRIPT_SHA256,
            "quickstep-landscape-recents-balance-patch": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256,
            "quickstep-landscape-recents-balance-provenance": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PROVENANCE_SHA256,
            "quickstep-landscape-recents-balance-source": old_postimage,
        }.items():
            records[role] = digest
        records["quickstep-landscape-recents-balance-patch-report"] = receipt_sha
        records["quickstep-landscape-recents-balance-patch-report-export"] = receipt_sha
        artifacts[self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME] = receipt_sha
        fields.update(
            quickstep_landscape_recents_balance_patch_script_sha256=self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SCRIPT_SHA256,
            quickstep_landscape_recents_balance_patch_sha256=self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256,
            quickstep_landscape_recents_balance_provenance_sha256=self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PROVENANCE_SHA256,
            quickstep_landscape_recents_balance_source_sha256=old_postimage,
            quickstep_landscape_recents_balance_source_before_sha256=old_postimage,
            quickstep_landscape_recents_balance_source_after_sha256=old_postimage,
            quickstep_landscape_recents_balance_patch_report_sha256=receipt_sha,
            quickstep_landscape_recents_balance_patch_report_export_sha256=receipt_sha,
        )
        validated = self.module.validate_quickstep_landscape_recents_balance_patch_receipt(
            receipt, records, artifacts, fields
        )
        self.assertEqual(validated["schema"], "meomeoplayer.quickstep-landscape-recents-balance.v2")

    def test_source_inventory_requires_all_balance_roles_when_current_group_is_present(self) -> None:
        inventory = self.root / "aosp-source.sha256"
        rows = [
            f"{role} {'a' * 64}  {suffix}\n"
            for role, suffix in {
                **self.module.GUEST_SOURCE_TREE_PATHS,
                **self.module.GUEST_SOURCE_FILE_PATHS,
            }.items()
        ]
        balance_paths = {
            "quickstep-landscape-recents-balance-patch-script": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_RELATIVE,
            "quickstep-landscape-recents-balance-patch": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RELATIVE,
            "quickstep-landscape-recents-balance-provenance": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_RELATIVE,
            "quickstep-landscape-recents-balance-patch-report": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_RELATIVE,
            "quickstep-landscape-recents-balance-patch-report-export": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_EXPORT_RELATIVE,
            "quickstep-landscape-recents-balance-source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE,
            "quickstep-landscape-recents-balance-task-view-source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE,
            "quickstep-landscape-recents-balance-clear-all-source": self.module.QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE,
        }
        for role, suffix in balance_paths.items():
            rows.append(f"{role} {'b' * 64}  /srv/meomeoplayer/aosp/{suffix}\n")
        inventory.write_text("".join(rows), encoding="utf-8")
        parsed = self.module.parse_guest_source_inventory(inventory)
        self.assertEqual(
            parsed["quickstep-landscape-recents-balance-source"], "b" * 64
        )
        for missing_role in (
            "quickstep-landscape-recents-balance-source",
            "quickstep-landscape-recents-balance-task-view-source",
            "quickstep-landscape-recents-balance-clear-all-source",
        ):
            inventory.write_text(
                "".join(
                    line
                    for line in rows
                    if not line.startswith(missing_role + " ")
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(
                self.module.PackagingError,
                "landscape Recents balance records must be complete",
            ):
                self.module.parse_guest_source_inventory(inventory)


if __name__ == "__main__":
    unittest.main()
