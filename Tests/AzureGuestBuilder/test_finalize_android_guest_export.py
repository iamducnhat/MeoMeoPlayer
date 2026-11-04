#!/usr/bin/env python3
"""Focused offline tests for the incremental guest finalization boundary."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import tarfile
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "finalize-android-guest-export.py"
SPEC = importlib.util.spec_from_file_location("finalize_android_guest_export", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class FinalizeAndroidGuestExportTests(unittest.TestCase):
    def _selected_fixture(self, root: Path) -> Path:
        for relative in MODULE.SELECTED_FILES:
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(relative.encode("utf-8"))
        return root

    def _write_battery_group(self, root: Path, *, include_receipt: bool = True) -> None:
        receipt = root / MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME
        receipt_sha = "f" * 64
        if include_receipt:
            receipt.write_text(
                json.dumps(
                    {"schema": MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA}
                )
                + "\n",
                encoding="utf-8",
            )
            receipt_sha = digest(receipt)
        source_lines = []
        for role, suffix in MODULE.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PATHS.items():
            value = receipt_sha if role.endswith("report-export") else "a" * 64
            source_lines.append(f"{role} {value}  /srv/source/{suffix}\n")
        (root / "meomeoplayer-source.sha256").write_text("".join(source_lines), encoding="utf-8")
        (root / "meomeoplayer-artifacts.sha256").write_text(
            f"{receipt_sha}  /srv/out/{MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME}\n",
            encoding="utf-8",
        )

    def _write_scroll_group(self, root: Path, *, include_receipt: bool = True) -> None:
        receipt = root / MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME
        receipt_sha = "f" * 64
        if include_receipt:
            receipt.write_text(
                json.dumps(
                    {"schema": MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA}
                )
                + "\n",
                encoding="utf-8",
            )
            receipt_sha = digest(receipt)
        source_lines = []
        for role, suffix in MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PATHS.items():
            value = receipt_sha if role.endswith("report-export") else "a" * 64
            source_lines.append(f"{role} {value}  /srv/source/{suffix}\n")
        (root / "meomeoplayer-source.sha256").write_text("".join(source_lines), encoding="utf-8")
        (root / "meomeoplayer-artifacts.sha256").write_text(
            f"{receipt_sha}  /srv/out/{MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME}\n",
            encoding="utf-8",
        )

    def _write_gfxstream_process_group(self, root: Path) -> None:
        receipt_value = {
            "schema": MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_SCHEMA,
            "status": "applied",
            "patch": {
                "path": "/srv/source/new0010-gfxstream-process-metadata.patch",
                "sha256": MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SHA256,
            },
            "source_project": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_PROJECT,
            "source_revision": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION,
            "expected_source_revision": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION,
            "source_revision_match": True,
            "changed_files": [
                {
                    "path": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_FILE,
                    "before_sha256": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_BEFORE_SHA256,
                    "after_sha256": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
                }
            ],
            "metadata": dict(MODULE.GFXSTREAM_PROCESS_METADATA_RECEIPT_METADATA),
            "verification": {
                "source_sha256": MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
                "structural_checks": "passed",
                "runtime_verified": False,
            },
        }
        receipt = root / MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(receipt_value, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        source_lines = []
        for role, suffix in MODULE.GFXSTREAM_PROCESS_METADATA_SOURCE_PATHS.items():
            if role == "gfxstream-process-metadata-patch":
                value = MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SHA256
            elif role == "gfxstream-process-metadata-patch-script":
                value = MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256
            else:
                value = receipt_sha
            source_lines.append(f"{role} {value}  /srv/source/{suffix}\n")
        (root / "meomeoplayer-source.sha256").write_text("".join(source_lines), encoding="utf-8")
        (root / "meomeoplayer-artifacts.sha256").write_text(
            f"{receipt_sha}  /srv/out/{MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME}\n",
            encoding="utf-8",
        )

    def _write_renderengine_context_priority_group(self, root: Path) -> None:
        receipt_value = {
            "schema": MODULE.RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_SCHEMA,
            "status": "applied",
            "patch": {
                "path": "/srv/source/new0011-renderengine-context-priority-cache.patch",
                "sha256": MODULE.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256,
            },
            "source_project": MODULE.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PROJECT,
            "source_revision": MODULE.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION,
            "expected_source_revision": MODULE.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION,
            "source_revision_match": True,
            "changed_files": list(MODULE.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES),
            "design": dict(MODULE.RENDERENGINE_CONTEXT_PRIORITY_DESIGN),
            "verification": {
                "source_sha256": {
                    item["path"]: item["after_sha256"]
                    for item in MODULE.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES
                },
                "structural_checks": "passed",
                "runtime_verified": False,
            },
        }
        receipt = root / MODULE.RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME
        receipt.write_text(json.dumps(receipt_value, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        source_lines = []
        for role, suffix in MODULE.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PATHS.items():
            if role == "renderengine-context-priority-patch":
                value = MODULE.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256
            elif role == "renderengine-context-priority-patch-script":
                value = MODULE.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256
            elif role == "renderengine-context-priority-provenance":
                value = MODULE.RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256
            else:
                value = receipt_sha
            source_lines.append(f"{role} {value}  /srv/source/{suffix}\n")
        (root / "meomeoplayer-source.sha256").write_text("".join(source_lines), encoding="utf-8")
        (root / "meomeoplayer-artifacts.sha256").write_text(
            f"{receipt_sha}  /srv/out/{MODULE.RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME}\n",
            encoding="utf-8",
        )

    def _write_all_optional_groups(self, root: Path) -> None:
        permission_receipt = {
            "schema": MODULE.PERMISSION_DIALOG_PATCH_RECEIPT_SCHEMA,
            "module_revision": MODULE.PERMISSION_DIALOG_MODULE_REVISION,
            "source": {
                "path": MODULE.PERMISSION_DIALOG_SOURCE_PATHS["permission-dialog-styles"],
                "original_sha256": MODULE.PERMISSION_DIALOG_STYLES_BASE_SHA256,
                "patched_sha256": MODULE.PERMISSION_DIALOG_STYLES_PATCHED_SHA256,
            },
        }
        groups = (
            (
                MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
                MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA,
                MODULE.SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PATHS,
                {"schema": MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA},
            ),
            (
                MODULE.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
                MODULE.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_SCHEMA,
                MODULE.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PATHS,
                {"schema": MODULE.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_SCHEMA},
            ),
            (
                MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
                MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA,
                MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PATHS,
                {"schema": MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA},
            ),
            (
                MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
                MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA,
                MODULE.SYSTEMUI_VOLUME_PANEL_SOURCE_PATHS,
                {"schema": MODULE.SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA},
            ),
            (
                MODULE.PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
                MODULE.PERMISSION_DIALOG_PATCH_RECEIPT_SCHEMA,
                MODULE.PERMISSION_DIALOG_SOURCE_PATHS,
                permission_receipt,
            ),
        )
        source_lines: list[str] = []
        artifact_lines: list[str] = []
        for receipt_name, _schema, source_paths, receipt_value in groups:
            receipt = root / receipt_name
            receipt.write_text(json.dumps(receipt_value) + "\n", encoding="utf-8")
            receipt_sha = digest(receipt)
            for role, suffix in source_paths.items():
                if role.endswith("report-export") or (
                    receipt_name == MODULE.PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME
                    and role == "permission-dialog-patch-report"
                ):
                    value = receipt_sha
                elif role == "permission-dialog-styles":
                    value = MODULE.PERMISSION_DIALOG_STYLES_PATCHED_SHA256
                else:
                    value = "a" * 64
                source_lines.append(f"{role} {value}  /srv/source/{suffix}\n")
            artifact_lines.append(f"{receipt_sha}  /srv/out/{receipt_name}\n")
        (root / "meomeoplayer-source.sha256").write_text("".join(source_lines), encoding="utf-8")
        (root / "meomeoplayer-artifacts.sha256").write_text("".join(artifact_lines), encoding="utf-8")

    def test_selected_contract_is_explicit_and_contains_expected_files(self) -> None:
        self.assertEqual(len(MODULE.SELECTED_FILES), 33)
        self.assertIn("emulator/arm64-v8a/system.img", MODULE.SELECTED_FILES)
        self.assertIn("meomeoplayer-emulator-inputs.sha256", MODULE.SELECTED_FILES)
        self.assertNotIn("system.img", MODULE.SELECTED_FILES)
        self.assertNotIn(MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME, MODULE.SELECTED_FILES)

    def test_legacy_export_without_battery_group_remains_33_files(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-legacy-inventory-") as directory:
            root = self._selected_fixture(Path(directory))
            inventory = MODULE.selected_inventory(root)
            self.assertEqual(len(inventory["payload"]["files"]), 33)
            self.assertFalse(inventory["statusbar_battery"]["present"])
            self.assertFalse(inventory["compact_notification_scroll"]["present"])

    def test_complete_battery_group_adds_receipt_to_selected_export(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-battery-inventory-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_battery_group(root)
            inventory = MODULE.selected_inventory(root, require_statusbar_battery=True)
            self.assertEqual(len(inventory["payload"]["files"]), 34)
            self.assertTrue(inventory["statusbar_battery"]["present"])
            receipt_path = root / MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME
            self.assertIn(
                {"path": MODULE.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
                 "size": receipt_path.stat().st_size,
                 "sha256": digest(receipt_path)},
                inventory["payload"]["files"],
            )

    def test_battery_group_rejects_missing_exported_receipt(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-battery-missing-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_battery_group(root, include_receipt=False)
            with self.assertRaisesRegex(MODULE.FinalizationError, "exported receipt"):
                MODULE.selected_inventory(root, require_statusbar_battery=True)

    def test_current_battery_contract_rejects_legacy_absence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-battery-required-") as directory:
            root = self._selected_fixture(Path(directory))
            with self.assertRaisesRegex(MODULE.FinalizationError, "requires the complete"):
                MODULE.selected_inventory(root, require_statusbar_battery=True)

    def test_complete_scroll_group_adds_receipt_to_selected_export(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-scroll-inventory-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_scroll_group(root)
            # A current product that records the complete group must carry the
            # receipt even when the caller keeps legacy-compatible optional
            # flags.  The explicit require flag is tested separately below.
            inventory = MODULE.selected_inventory(root)
            self.assertEqual(len(inventory["payload"]["files"]), 34)
            self.assertTrue(inventory["compact_notification_scroll"]["present"])
            receipt_path = root / MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME
            self.assertIn(
                {
                    "path": MODULE.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
                    "size": receipt_path.stat().st_size,
                    "sha256": digest(receipt_path),
                },
                inventory["payload"]["files"],
            )

    def test_all_optional_groups_are_counted_once(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-all-optional-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_all_optional_groups(root)
            inventory = MODULE.selected_inventory(
                root,
                require_statusbar_battery=True,
                require_compact_notification_width=True,
                require_compact_notification_scroll=True,
                require_volume_panel=True,
            )
            selected_paths = MODULE.selected_file_paths(
                statusbar_battery=inventory["statusbar_battery"],
                compact_notification_width=inventory["compact_notification_width"],
                compact_notification_scroll=inventory["compact_notification_scroll"],
                volume_panel=inventory["volume_panel"],
                permission_dialog=inventory["permission_dialog"],
            )
            self.assertEqual(len(selected_paths), 38)
            self.assertEqual(len(set(selected_paths)), 38)
            self.assertEqual(MODULE.selected_file_count(inventory), 38)
            self.assertEqual(len(inventory["payload"]["files"]), 38)
            self.assertTrue(inventory["permission_dialog"]["present"])

    def test_scroll_group_rejects_missing_exported_receipt(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-scroll-missing-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_scroll_group(root, include_receipt=False)
            with self.assertRaisesRegex(MODULE.FinalizationError, "exported receipt"):
                MODULE.selected_inventory(root, require_compact_notification_scroll=True)

    def test_current_scroll_contract_rejects_legacy_absence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-scroll-required-") as directory:
            root = self._selected_fixture(Path(directory))
            with self.assertRaisesRegex(MODULE.FinalizationError, "requires the complete"):
                MODULE.selected_inventory(root, require_compact_notification_scroll=True)

    def test_complete_gfxstream_process_group_adds_receipt_and_requires_exact_report(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-gfxstream-process-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_gfxstream_process_group(root)
            inventory = MODULE.selected_inventory(
                root, require_gfxstream_process_metadata=True
            )
            self.assertEqual(len(inventory["payload"]["files"]), 34)
            self.assertTrue(inventory["gfxstream_process_metadata"]["present"])
            self.assertIn(
                MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
                MODULE.selected_file_paths(
                    statusbar_battery=inventory["statusbar_battery"],
                    compact_notification_width=inventory["compact_notification_width"],
                    compact_notification_scroll=inventory["compact_notification_scroll"],
                    volume_panel=inventory["volume_panel"],
                    permission_dialog=inventory["permission_dialog"],
                    gfxstream_process_metadata=inventory["gfxstream_process_metadata"],
                ),
            )

    def test_complete_renderengine_context_priority_group_adds_receipt_and_is_strict(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-renderengine-cache-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_renderengine_context_priority_group(root)
            inventory = MODULE.selected_inventory(
                root, require_renderengine_context_priority=True
            )
            self.assertEqual(len(inventory["payload"]["files"]), 34)
            self.assertTrue(inventory["renderengine_context_priority"]["present"])
            self.assertIn(
                MODULE.RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
                MODULE.selected_file_paths(
                    statusbar_battery=inventory["statusbar_battery"],
                    compact_notification_width=inventory["compact_notification_width"],
                    compact_notification_scroll=inventory["compact_notification_scroll"],
                    volume_panel=inventory["volume_panel"],
                    permission_dialog=inventory["permission_dialog"],
                    renderengine_context_priority=inventory["renderengine_context_priority"],
                ),
            )

            self._write_renderengine_context_priority_group(root)
            source = root / "meomeoplayer-source.sha256"
            source.write_text(
                source.read_text(encoding="utf-8").replace(
                    MODULE.RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256,
                    "a" * 64,
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(MODULE.FinalizationError, "provenance hash"):
                MODULE.selected_inventory(root)

    def test_renderengine_context_priority_required_rejects_legacy_absence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-renderengine-cache-required-") as directory:
            root = self._selected_fixture(Path(directory))
            with self.assertRaisesRegex(MODULE.FinalizationError, "requires the complete"):
                MODULE.selected_inventory(root, require_renderengine_context_priority=True)

    def test_gfxstream_process_group_required_rejects_legacy_absence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-gfxstream-process-required-") as directory:
            root = self._selected_fixture(Path(directory))
            with self.assertRaisesRegex(MODULE.FinalizationError, "requires the complete"):
                MODULE.selected_inventory(root, require_gfxstream_process_metadata=True)

    def test_gfxstream_process_group_rejects_tampered_helper_or_report(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-gfxstream-process-tampered-") as directory:
            root = self._selected_fixture(Path(directory))
            self._write_gfxstream_process_group(root)
            source = root / "meomeoplayer-source.sha256"
            source.write_text(
                source.read_text(encoding="utf-8").replace(
                    MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256,
                    "a" * 64,
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(MODULE.FinalizationError, "helper source hash"):
                MODULE.selected_inventory(root)

            self._write_gfxstream_process_group(root)
            receipt = root / MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME
            value = json.loads(receipt.read_text(encoding="utf-8"))
            value["metadata"]["vulkan_device_name_override"] = True
            receipt.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
            receipt_sha = digest(receipt)
            source_text = source.read_text(encoding="utf-8")
            source.write_text(
                source_text.replace(
                    next(
                        line.split()[1]
                        for line in source_text.splitlines()
                        if line.startswith("gfxstream-process-metadata-report ")
                    ),
                    receipt_sha,
                ).replace(
                    next(
                        line.split()[1]
                        for line in source_text.splitlines()
                        if line.startswith("gfxstream-process-metadata-report-export ")
                    ),
                    receipt_sha,
                ),
                encoding="utf-8",
            )
            (root / "meomeoplayer-artifacts.sha256").write_text(
                f"{receipt_sha}  /srv/out/{MODULE.GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME}\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(MODULE.FinalizationError, "metadata"):
                MODULE.selected_inventory(root)

    def test_delta_archive_extracts_only_expected_regular_files(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-archive-") as directory:
            root = Path(directory)
            archive = root / "delta.tar"
            first = root / "GuestTools/MeoMeoHome/AndroidManifest.xml"
            second = root / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"
            first.parent.mkdir(parents=True)
            second.parent.mkdir(parents=True)
            first.write_text("manifest-after\n", encoding="utf-8")
            second.write_text("main-after\n", encoding="utf-8")
            with tarfile.open(archive, "w") as stream:
                stream.add(first, arcname=f"home0920/{first.relative_to(root).as_posix()}")
                stream.add(second, arcname=f"home0920/{second.relative_to(root).as_posix()}")
            destination = root / "extracted"
            extracted = MODULE.extract_delta_archive(archive, destination)
            self.assertEqual(set(extracted), set(MODULE.SOURCE_DELTA_MAP.values()))
            self.assertEqual((destination / "GuestTools/MeoMeoHome/AndroidManifest.xml").read_text(encoding="utf-8"), "manifest-after\n")

    def test_delta_archive_rejects_unexpected_member_before_writes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-archive-") as directory:
            root = Path(directory)
            archive = root / "delta.tar"
            extra = root / "unexpected.txt"
            extra.write_text("must not be accepted\n", encoding="utf-8")
            with tarfile.open(archive, "w") as stream:
                stream.add(extra, arcname="unexpected.txt")
            with self.assertRaises(MODULE.FinalizationError):
                MODULE.extract_delta_archive(archive, root / "extracted")

    def test_apply_delta_requires_expected_before_hash_and_writes_after_hash(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-apply-") as directory:
            root = Path(directory)
            source_root = root / "source"
            target = source_root / "GuestTools/MeoMeoHome/AndroidManifest.xml"
            target.parent.mkdir(parents=True)
            target.write_text("before\n", encoding="utf-8")
            member = root / "member.xml"
            member.write_text("after\n", encoding="utf-8")
            record = {
                "path": "device/meomeo/meomeo_arm64/MeoMeoHome/AndroidManifest.xml",
                "before_sha256": digest(target),
                "after_sha256": digest(member),
                "mode": "0600",
            }
            applied = MODULE.apply_delta(source_root, [record], {"GuestTools/MeoMeoHome/AndroidManifest.xml": member})
            self.assertEqual(applied[0]["after_sha256"], digest(target))
            self.assertEqual(target.read_text(encoding="utf-8"), "after\n")
            record["before_sha256"] = "0" * 64
            with self.assertRaises(MODULE.FinalizationError):
                MODULE.apply_delta(source_root, [record], {"GuestTools/MeoMeoHome/AndroidManifest.xml": member})

    def test_inventory_digest_is_stable_for_selected_file_order(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-finalize-inventory-") as directory:
            root = Path(directory)
            (root / "emulator/arm64-v8a").mkdir(parents=True)
            for relative in MODULE.SELECTED_FILES:
                path = root / relative
                if relative.startswith("data/") and relative != "data/empty_data_disk":
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(relative.encode("utf-8"))
            # The complete contract needs the data directory's explicit
            # children.  Use a smaller direct fixture for the stable digest
            # assertion instead of weakening the production inventory.
            for relative in list(MODULE.SELECTED_FILES):
                path = root / relative
                if path.exists() or path.is_symlink():
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"fixture")
            inventory = MODULE.selected_inventory(root)
            self.assertEqual(len(inventory["payload"]["files"]), 33)
            reordered = dict(inventory["payload"])
            reordered["files"] = sorted(reordered["files"], key=lambda value: value["path"])
            self.assertEqual(inventory["inventory_sha256"], MODULE.canonical_digest(reordered))


if __name__ == "__main__":
    unittest.main()
