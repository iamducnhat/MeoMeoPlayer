#!/usr/bin/env python3
"""Focused contract tests for the typed GPU0043 system derivation."""

from __future__ import annotations

import importlib.util
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "derive-gpu0043-candidate-system.py"
SPEC = importlib.util.spec_from_file_location("derive_gpu0043_candidate_system", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class GPU0043DeriveTests(unittest.TestCase):
    REAL_METADATA_FIXTURE = (
        Path(__file__).resolve().parents[2]
        / "Tests"
        / "Fixtures"
        / "GPU0043GuestMetadataHost062"
    )

    def test_scope_marker_binds_the_shared_core_contract(self) -> None:
        backend_sha = "a" * 64
        marker = MODULE.scope_marker(["com.garena.game.kgvn", "com.example.probe"], backend_sha)
        self.assertEqual(marker["schema"], "meomeoplayer.gpu-model-scope.v1")
        self.assertEqual(marker["scope"], "android-package-list")
        self.assertEqual(marker["target_packages_environment"], "MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES")
        self.assertEqual(marker["identity_scope_environment"], "MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE")
        self.assertEqual(marker["renderer_environment"], "MEOMEOPLAYER_GUEST_GPU_RENDERER")
        self.assertEqual(marker["vendor_environment"], "MEOMEOPLAYER_GUEST_GPU_VENDOR")
        self.assertEqual(marker["max_target_packages"], 32)
        self.assertEqual(marker["max_target_package_list_bytes"], 4096)
        self.assertEqual(marker["library"]["sha256"], backend_sha)

    def test_scope_marker_rejects_empty_or_malformed_target_packages(self) -> None:
        with self.assertRaises(MODULE.DeriveError):
            MODULE.scope_marker([], "b" * 64)
        with self.assertRaises(MODULE.DeriveError):
            MODULE.scope_marker(["not a package"], "b" * 64)

    def test_scope_marker_rejects_more_than_core_limit(self) -> None:
        packages = [f"com.example.app{index}" for index in range(MODULE.MAX_TARGET_PACKAGES + 1)]
        with self.assertRaises(MODULE.DeriveError):
            MODULE.scope_marker(packages, "c" * 64)

    def test_changed_path_contract_includes_refreshed_active_and_scope_markers(self) -> None:
        required = {
            MODULE.BACKEND_RELATIVE,
            MODULE.GPU_MODEL_MARKER_RELATIVE,
            MODULE.GPU_MODEL_SCOPE_RELATIVE,
            MODULE.HOST_RELATIVE,
            MODULE.GPU0043_RECEIPT_RELATIVE,
            MODULE.GPU0043_DELTA_RELATIVE,
            "system.json",
        }
        self.assertEqual(len(required), 7)

    def test_scope_marker_rejects_missing_or_wrong_identity_scope_environment(self) -> None:
        marker = MODULE.scope_marker(["com.example.game"], "a" * 64)
        marker.pop("identity_scope_environment")
        with self.assertRaisesRegex(MODULE.DeriveError, "identity_scope_environment"):
            MODULE.validate_scope_marker(marker, "a" * 64)

        marker = MODULE.scope_marker(["com.example.game"], "a" * 64)
        marker["identity_scope_environment"] = "WRONG_SCOPE_ENV"
        with self.assertRaisesRegex(MODULE.DeriveError, "identity_scope_environment"):
            MODULE.validate_scope_marker(marker, "a" * 64)

    def test_preserved_inventory_rejects_arbitrary_new_entry(self) -> None:
        base = [{"path": "stable.txt", "kind": "regular", "size": 1, "sha256": "a" * 64, "target": None}]
        candidate = [*base, {"path": "unreviewed.txt", "kind": "regular", "size": 1, "sha256": "b" * 64, "target": None}]
        with self.assertRaisesRegex(MODULE.DeriveError, "unreviewed inventory"):
            MODULE.require_preserved_inventory(base, candidate)

    def test_manifest_accepts_omitted_regular_target_without_rewriting_bytes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-inventory-optional-target-") as raw:
            root = Path(raw)
            payload = b"payload\n"
            payload_path = root / "payload.txt"
            payload_path.write_bytes(payload)
            manifest = {
                "schema": MODULE.SYSTEM_SCHEMA,
                "files": [{
                    "path": "payload.txt",
                    "kind": "regular",
                    "size": len(payload),
                    "sha256": hashlib.sha256(payload).hexdigest(),
                }],
            }
            manifest_path = root / "system.json"
            manifest_path.write_bytes(json.dumps(manifest, separators=(",", ":")).encode("utf-8"))
            before = manifest_path.read_bytes()

            _, returned_bytes, entries = MODULE.validate_manifest(root)

            self.assertEqual(returned_bytes, before)
            self.assertEqual(entries, manifest["files"])
            self.assertEqual(MODULE.inventory(root)[0]["target"], None)

    def test_manifest_rejects_non_null_regular_target(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-inventory-invalid-target-") as raw:
            root = Path(raw)
            payload = b"payload\n"
            (root / "payload.txt").write_bytes(payload)
            manifest = {
                "schema": MODULE.SYSTEM_SCHEMA,
                "files": [{
                    "path": "payload.txt",
                    "kind": "regular",
                    "size": len(payload),
                    "sha256": hashlib.sha256(payload).hexdigest(),
                    "target": "unexpected-target",
                }],
            }
            (root / "system.json").write_text(json.dumps(manifest), encoding="utf-8")

            with self.assertRaisesRegex(MODULE.DeriveError, "unexpected non-null target"):
                MODULE.validate_manifest(root)

    def test_preserved_inventory_accepts_omitted_and_null_regular_targets_as_equal(self) -> None:
        base = [{"path": "stable.txt", "kind": "regular", "size": 1, "sha256": "a" * 64}]
        candidate = [{**base[0], "target": None}]

        MODULE.require_preserved_inventory(base, candidate)

    def test_preserved_inventory_rejects_non_null_regular_target(self) -> None:
        base = [{"path": "stable.txt", "kind": "regular", "size": 1, "sha256": "a" * 64}]
        candidate = [{**base[0], "target": "unexpected-target"}]

        with self.assertRaisesRegex(MODULE.DeriveError, "unexpected non-null target"):
            MODULE.require_preserved_inventory(base, candidate)

    def test_create_only_output_rejects_symlinked_ancestor(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-symlink-") as raw:
            root = Path(raw)
            real = root / "real"
            real.mkdir()
            link = root / "link"
            link.symlink_to(real, target_is_directory=True)
            with self.assertRaisesRegex(MODULE.DeriveError, "symlinked ancestor"):
                MODULE.write_json(link / "new.json", {"ok": True}, create_only=True)
            self.assertFalse((real / "new.json").exists())

    def test_guest_capability_positive_fixture_is_accepted(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-guest-") as raw:
            root = Path(raw)
            manifest, entries = self._write_guest_capability_fixture(root)
            evidence = MODULE.validate_guest_process_metadata_capability(root, manifest, entries)
            self.assertEqual(evidence["source_revision"], MODULE.GUEST_PROCESS_SOURCE_REVISION)
            self.assertFalse(evidence["runtime_verified"])

    def test_host062_metadata_fixture_with_full_inventories_is_accepted(self) -> None:
        fixture = self.REAL_METADATA_FIXTURE
        manifest = json.loads((fixture / "system.json").read_text(encoding="utf-8"))
        source_rows = MODULE.parse_source_inventory(
            fixture / MODULE.GUEST_SOURCE_INVENTORY_RELATIVE
        )
        artifact_rows = MODULE.parse_artifact_inventory(
            fixture / MODULE.GUEST_ARTIFACT_INVENTORY_RELATIVE
        )
        self.assertGreater(len(source_rows), 4)
        self.assertGreater(len(artifact_rows), 4)
        self.assertIn("overlay", source_rows)

        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-host062-metadata-") as raw:
            root = Path(raw)
            for relative in (
                MODULE.GUEST_PROVENANCE_RELATIVE,
                MODULE.GUEST_SOURCE_INVENTORY_RELATIVE,
                MODULE.GUEST_ARTIFACT_INVENTORY_RELATIVE,
                MODULE.GUEST_PROCESS_RECEIPT_RELATIVE,
            ):
                destination = root / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(fixture / relative, destination)
            (root / MODULE.GUEST_IMAGE_RELATIVE).mkdir(parents=True)

            evidence = MODULE.validate_guest_process_metadata_capability(
                root, manifest, manifest["files"]
            )
            self.assertEqual(
                evidence["receipt_sha256"],
                "2fc42c816623f4fbd8b50456c38b3cf6ba93c3973d356b52c4bcf22dc845fbfd",
            )
            self.assertFalse(evidence["runtime_verified"])

    def test_unrelated_source_record_uses_generic_safe_path_validation(self) -> None:
        self.assertEqual(
            MODULE.require_source_record_path(
                "overlay", "/srv/source/GuestOS/device/meomeo/meomeo_arm64"
            ),
            "/srv/source/GuestOS/device/meomeo/meomeo_arm64",
        )
        with self.assertRaisesRegex(MODULE.DeriveError, "traversal"):
            MODULE.require_source_record_path("overlay", "/srv/source/../unsafe")
        with self.assertRaisesRegex(MODULE.DeriveError, "contains whitespace"):
            MODULE.require_source_record_path("overlay", "/srv/source/unsafe\x01path")

    def test_guest_capability_rejects_wrong_producer_basename(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-wrong-producer-") as raw:
            root = Path(raw)
            manifest, entries = self._write_guest_capability_fixture(root)
            guest_path = root / MODULE.GUEST_PROVENANCE_RELATIVE
            guest = json.loads(guest_path.read_text(encoding="utf-8"))
            guest["input_bindings"]["source_hashes"]["recorded_path"] = "/srv/out/aosp-source.sha256"
            guest_data = json.dumps(guest, sort_keys=True).encode() + b"\n"
            guest_path.write_bytes(guest_data)
            entries[0]["size"] = len(guest_data)
            entries[0]["sha256"] = hashlib.sha256(guest_data).hexdigest()
            manifest["guest_source_provenance"]["sha256"] = entries[0]["sha256"]
            with self.assertRaisesRegex(MODULE.DeriveError, "safe absolute producer path"):
                MODULE.validate_guest_process_metadata_capability(root, manifest, entries)

    def test_guest_capability_rejects_traversal_in_renamed_producer_path(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-producer-traversal-") as raw:
            root = Path(raw)
            manifest, entries = self._write_guest_capability_fixture(root)
            guest_path = root / MODULE.GUEST_PROVENANCE_RELATIVE
            guest = json.loads(guest_path.read_text(encoding="utf-8"))
            guest["input_bindings"]["artifact_hashes"]["recorded_path"] = "/srv/out/../meomeoplayer-artifacts.sha256"
            guest_data = json.dumps(guest, sort_keys=True).encode() + b"\n"
            guest_path.write_bytes(guest_data)
            entries[0]["size"] = len(guest_data)
            entries[0]["sha256"] = hashlib.sha256(guest_data).hexdigest()
            manifest["guest_source_provenance"]["sha256"] = entries[0]["sha256"]
            with self.assertRaisesRegex(MODULE.DeriveError, "safe absolute producer path"):
                MODULE.validate_guest_process_metadata_capability(root, manifest, entries)

    def test_guest_capability_rejects_guest_without_nested_new0010_record(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-old-guest-") as raw:
            root = Path(raw)
            manifest, entries = self._write_guest_capability_fixture(root)
            guest_path = root / MODULE.GUEST_PROVENANCE_RELATIVE
            guest = json.loads(guest_path.read_text(encoding="utf-8"))
            guest["gfxstream_process_metadata_patch"].pop("receipt_path")
            guest_data = json.dumps(guest, sort_keys=True).encode() + b"\n"
            guest_path.write_bytes(guest_data)
            entries[0]["size"] = len(guest_data)
            entries[0]["sha256"] = hashlib.sha256(guest_data).hexdigest()
            manifest["guest_source_provenance"]["sha256"] = entries[0]["sha256"]
            with self.assertRaisesRegex(MODULE.DeriveError, "patch record"):
                MODULE.validate_guest_process_metadata_capability(root, manifest, entries)

    def _write_guest_capability_fixture(self, root: Path) -> tuple[dict, list[dict]]:
        image = root / MODULE.GUEST_IMAGE_RELATIVE
        image.mkdir(parents=True)

        receipt = {
            "schema": MODULE.GUEST_PROCESS_SCHEMA,
            "status": "applied",
            "patch": {
                "path": "/srv/source/new0010-gfxstream-process-metadata.patch",
                "sha256": MODULE.GUEST_PROCESS_PATCH_SHA256,
            },
            "source_project": MODULE.GUEST_PROCESS_SOURCE_PROJECT,
            "source_revision": MODULE.GUEST_PROCESS_SOURCE_REVISION,
            "expected_source_revision": MODULE.GUEST_PROCESS_SOURCE_REVISION,
            "source_revision_match": True,
            "changed_files": [{
                "path": MODULE.GUEST_PROCESS_SOURCE_FILE,
                "before_sha256": MODULE.GUEST_PROCESS_SOURCE_BEFORE_SHA256,
                "after_sha256": MODULE.GUEST_PROCESS_SOURCE_AFTER_SHA256,
            }],
            "metadata": MODULE.GUEST_PROCESS_RECEIPT_METADATA,
            "verification": {
                "source_sha256": MODULE.GUEST_PROCESS_SOURCE_AFTER_SHA256,
                "structural_checks": "passed",
                "runtime_verified": False,
            },
        }
        receipt_data = json.dumps(receipt, sort_keys=True).encode() + b"\n"
        receipt_path = root / MODULE.GUEST_PROCESS_RECEIPT_RELATIVE
        receipt_path.parent.mkdir(parents=True)
        receipt_path.write_bytes(receipt_data)
        receipt_sha = hashlib.sha256(receipt_data).hexdigest()

        source_data = (
            f"overlay {'a' * 64}  /srv/source/GuestOS/device/meomeo/meomeo_arm64\n"
            f"gfxstream-process-metadata-patch {MODULE.GUEST_PROCESS_PATCH_SHA256}  /srv/source/GuestOS/patches/new0010-gfxstream-process-metadata.patch\n"
            f"gfxstream-process-metadata-patch-script {MODULE.GUEST_PROCESS_PATCH_SCRIPT_SHA256}  /srv/source/GuestOS/patches/apply-gfxstream-process-metadata-patch.py\n"
            f"gfxstream-process-metadata-report {receipt_sha}  /srv/source/.meomeoplayer-gfxstream-process-metadata-patch.json\n"
            f"gfxstream-process-metadata-report-export {receipt_sha}  /srv/out/{MODULE.GUEST_PROCESS_RECEIPT_BASENAME}\n"
        ).encode()
        source_path = root / MODULE.GUEST_SOURCE_INVENTORY_RELATIVE
        source_path.parent.mkdir(parents=True, exist_ok=True)
        source_path.write_bytes(source_data)
        source_sha = hashlib.sha256(source_data).hexdigest()
        artifact_data = f"{receipt_sha}  {MODULE.GUEST_PROCESS_RECEIPT_BASENAME}\n".encode()
        artifact_path = root / MODULE.GUEST_ARTIFACT_INVENTORY_RELATIVE
        artifact_path.write_bytes(artifact_data)
        artifact_sha = hashlib.sha256(artifact_data).hexdigest()

        guest = {
            "schema": MODULE.GUEST_PROVENANCE_SCHEMA,
            "product": MODULE.GUEST_PRODUCT,
            "product_id": MODULE.GUEST_PRODUCT_ID,
            "variant": MODULE.GUEST_VARIANT,
            "abi": MODULE.GUEST_ABI,
            "api_level": MODULE.GUEST_API_LEVEL,
            "source_tag": MODULE.GUEST_SOURCE_TAG,
            "source_hashes_path": MODULE.GUEST_SOURCE_INVENTORY_RELATIVE,
            "source_hashes_sha256": source_sha,
            "artifact_hashes_path": MODULE.GUEST_ARTIFACT_INVENTORY_RELATIVE,
            "artifact_hashes_sha256": artifact_sha,
            "gfxstream_process_metadata_patch": {
                "receipt_path": MODULE.GUEST_PROCESS_RECEIPT_RELATIVE,
                "receipt_sha256": receipt_sha,
                "source_hashes": {
                    "gfxstream-process-metadata-patch": MODULE.GUEST_PROCESS_PATCH_SHA256,
                    "gfxstream-process-metadata-patch-script": MODULE.GUEST_PROCESS_PATCH_SCRIPT_SHA256,
                    "gfxstream-process-metadata-report": receipt_sha,
                    "gfxstream-process-metadata-report-export": receipt_sha,
                },
            },
            "input_bindings": {
                "source_hashes": {
                    "effective_path": MODULE.GUEST_SOURCE_INVENTORY_RELATIVE,
                    "recorded_path": "/srv/out/meomeoplayer-source.sha256",
                    "sha256": source_sha,
                },
                "artifact_hashes": {
                    "effective_path": MODULE.GUEST_ARTIFACT_INVENTORY_RELATIVE,
                    "recorded_path": "/srv/out/meomeoplayer-artifacts.sha256",
                    "sha256": artifact_sha,
                },
                "gfxstream_process_metadata_report_export": {
                    "effective_path": MODULE.GUEST_PROCESS_RECEIPT_RELATIVE,
                    "recorded_path": f"/srv/out/{MODULE.GUEST_PROCESS_RECEIPT_BASENAME}",
                    "sha256": receipt_sha,
                },
            },
        }
        guest_data = json.dumps(guest, sort_keys=True).encode() + b"\n"
        guest_path = root / MODULE.GUEST_PROVENANCE_RELATIVE
        guest_path.parent.mkdir(parents=True, exist_ok=True)
        guest_path.write_bytes(guest_data)

        def entry(path: Path) -> dict:
            data = path.read_bytes()
            return {
                "path": path.relative_to(root).as_posix(),
                "kind": "regular",
                "size": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
                "target": None,
            }

        entries = [entry(guest_path), entry(source_path), entry(artifact_path), entry(receipt_path)]
        manifest = {
            "schema": MODULE.SYSTEM_SCHEMA,
            "guest_source_provenance": {
                "path": MODULE.GUEST_PROVENANCE_RELATIVE,
                "sha256": hashlib.sha256(guest_data).hexdigest(),
            },
        }
        return manifest, entries


if __name__ == "__main__":
    unittest.main()
