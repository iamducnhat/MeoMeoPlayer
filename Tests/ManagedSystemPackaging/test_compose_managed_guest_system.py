#!/usr/bin/env python3
"""Tests for the create-only host/guest managed-system composer."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "compose-managed-guest-system.py"


def load_composer():
    spec = importlib.util.spec_from_file_location("compose_managed_guest_system_test", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ComposeManagedGuestSystemTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.composer = load_composer()

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-compose-test-")
        self.root = Path(self.temp.name)
        self.host = self.make_package("host", "host", prefix="host")
        self.guest = self.make_package("guest", "guest", prefix="guest")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def make_package(
        self,
        directory: str,
        release_id: str,
        *,
        prefix: str,
        source_tag: str = "android-16.0.0_r4",
        accepted: bool = False,
    ) -> Path:
        package = self.root / directory
        image_root = package / self.composer._validator.IMAGE_ROOT
        image_root.mkdir(parents=True)
        for role, relative in self.composer._validator.IMAGE_REL.items():
            (package / relative).write_bytes(f"{prefix}-{role}".encode())
        (package / "emulator/emulator").parent.mkdir(parents=True)
        (package / "emulator/emulator").write_bytes(f"{prefix}-engine".encode())
        (package / "platform-tools/adb").parent.mkdir(parents=True)
        (package / "platform-tools/adb").write_bytes(f"{prefix}-adb".encode())

        guest_path = package / self.composer.GUEST_PROVENANCE_REL
        guest_path.parent.mkdir(parents=True, exist_ok=True)
        guest = {
            "schema": "meomeoplayer.managed-android-guest-provenance.v1",
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "source_tag": source_tag,
            "manifest_commit": "a" * 40,
            "goldfish_commit": "b" * 40,
            "root_service": "meomeorootd",
            "root_client": "su",
            "root_route": "meomeorootd broker with su client",
            "google_bundle_status": "PREBAKED_IN_GUEST",
            "google_bundle_sha256": "c" * 64,
            "images": {},
        }
        for role, relative in self.composer._validator.IMAGE_REL.items():
            path = package / relative
            guest["images"][role] = {
                "format": "aosp-emulator-export",
                "package_path": relative,
                "sha256": self.composer._validator.sha256(path),
            }
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")

        host_path = package / self.composer.HOST_PROVENANCE_REL
        host_path.parent.mkdir(parents=True, exist_ok=True)
        host = {
            "schema": "meomeoplayer.managed-android-host-provenance.v1",
            "product": "MeoMeoPlayer",
            "engine_path": "emulator/emulator",
            "target": "darwin_aarch64",
            "derived_iosurface_transport_layer": {
                "schema": "meomeoplayer.managed-android-host-iosurface-reference.v1",
                "production_rollout_accepted": accepted,
                "backend_sha256": "d" * 64,
            },
        }
        host_path.write_text(json.dumps(host, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest(package, release_id)
        return package

    def refresh_manifest(self, package: Path, release_id: str | None = None) -> None:
        path = package / "system.json"
        if path.exists():
            manifest = json.loads(path.read_text(encoding="utf-8"))
        else:
            manifest = {
                "schema": self.composer.MANAGED_SYSTEM_SCHEMA,
                "product": "MeoMeoPlayer",
                "product_id": "meomeo_arm64",
                "variant": "userdebug",
                "abi": "arm64-v8a",
                "api_level": 36,
                "release_id": release_id or package.name,
                "guest_source_provenance": {"path": self.composer.GUEST_PROVENANCE_REL},
                "host_source_provenance": {"path": self.composer.HOST_PROVENANCE_REL},
            }
        if release_id is not None:
            manifest["release_id"] = release_id
        guest = package / self.composer.GUEST_PROVENANCE_REL
        host = package / self.composer.HOST_PROVENANCE_REL
        manifest["guest_source_provenance"] = {
            "path": self.composer.GUEST_PROVENANCE_REL,
            "sha256": self.composer._validator.sha256(guest),
        }
        manifest["host_source_provenance"] = {
            "path": self.composer.HOST_PROVENANCE_REL,
            "sha256": self.composer._validator.sha256(host),
        }
        manifest["files"] = self.composer._validator.inventory(package)
        path.write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")

    def convert_to_aosp_only(self, package: Path) -> None:
        image_root = package / self.composer._validator.IMAGE_ROOT
        for name in sorted(self.composer._validator.AOSP_REQUIRED_IMAGE_NAMES):
            path = image_root / name
            if not path.exists():
                path.write_bytes(("aosp-" + name).encode("utf-8"))

        input_files = {
            "provenance/guest/aosp-build-provenance.txt": b"status=BUILT_NOT_BOOT_VERIFIED\ndistribution_mode=AOSP_ONLY\n",
            "provenance/guest/aosp-source.sha256": b"source-record  aosp\n",
            "provenance/guest/aosp-artifacts.sha256": b"artifact-record  aosp\n",
            "provenance/guest/aosp-emulator-inputs.sha256": b"emulator-record  aosp\n",
        }
        for relative, data in input_files.items():
            path = package / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)

        guest_path = package / self.composer.GUEST_PROVENANCE_REL
        guest = json.loads(guest_path.read_text(encoding="utf-8"))
        guest.update(
            {
                "google_bundle_status": self.composer._validator.AOSP_ONLY_GOOGLE_BUNDLE_STATUS,
                "google_bundle_sha256": None,
                "distribution_mode": self.composer._validator.AOSP_ONLY_DISTRIBUTION_MODE,
                "development_without_google": False,
                "play_store": False,
                "play_integrity": False,
                "raw_build_provenance_path": "provenance/guest/aosp-build-provenance.txt",
                "source_hashes_path": "provenance/guest/aosp-source.sha256",
                "artifact_hashes_path": "provenance/guest/aosp-artifacts.sha256",
                "emulator_inputs_path": "provenance/guest/aosp-emulator-inputs.sha256",
                "root_route": "meomeorootd broker with su client; runtime root validation pending",
            }
        )
        for hash_key, relative in (
            ("raw_build_provenance_sha256", "provenance/guest/aosp-build-provenance.txt"),
            ("source_hashes_sha256", "provenance/guest/aosp-source.sha256"),
            ("artifact_hashes_sha256", "provenance/guest/aosp-artifacts.sha256"),
            ("emulator_inputs_sha256", "provenance/guest/aosp-emulator-inputs.sha256"),
        ):
            guest[hash_key] = self.composer._validator.sha256(package / relative)

        image_root_relative = self.composer._validator.IMAGE_ROOT.as_posix() + "/"
        guest_image_files = [
            {"path": row["path"], "sha256": row["sha256"]}
            for row in self.composer._validator.inventory(package)
            if row["path"].startswith(image_root_relative)
            and row["path"] != image_root_relative + "source.properties"
            and row["kind"] == "regular"
        ]
        audit = {
            "schema": self.composer._validator.AOSP_ONLY_AUDIT_SCHEMA,
            "status": "PASSED",
            "distribution_mode": self.composer._validator.AOSP_ONLY_DISTRIBUTION_MODE,
            "google_bundle_status": self.composer._validator.AOSP_ONLY_GOOGLE_BUNDLE_STATUS,
            "google_bundle_sha256": None,
            "clean_source_checkout": True,
            "no_google_apks": True,
            "no_google_userdata": True,
            "no_userdata_accounts": True,
            "google_apk_count": 0,
            "userdata_account_count": 0,
            "google_package_names": [],
            "source_revision": "fixture-aosp-revision",
            "source_tree_sha256": "1" * 64,
            "raw_build_provenance_sha256": guest["raw_build_provenance_sha256"],
            "source_hashes_sha256": guest["source_hashes_sha256"],
            "artifact_hashes_sha256": guest["artifact_hashes_sha256"],
            "emulator_inputs_sha256": guest["emulator_inputs_sha256"],
            "guest_image_files": guest_image_files,
        }
        audit_path = package / self.composer._validator.AOSP_ONLY_AUDIT_REL
        audit_path.parent.mkdir(parents=True, exist_ok=True)
        audit_path.write_text(json.dumps(audit, sort_keys=True) + "\n", encoding="utf-8")
        guest["distribution_audit_path"] = self.composer._validator.AOSP_ONLY_AUDIT_REL
        guest["distribution_audit_sha256"] = self.composer._validator.sha256(audit_path)
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest(package)

    def compose(self, output: Path | None = None) -> dict:
        output = output or (self.root / "output")
        return self.composer.compose(self.host, self.guest, output, "composed-release")

    def test_composes_fresh_guest_and_preserves_every_host_byte(self) -> None:
        old_guest_only = self.host / "provenance/guest/old-host-receipt.txt"
        old_guest_only.write_bytes(b"old host guest-only record")
        self.refresh_manifest(self.host)
        host_before = self.composer._validator.validate_package(self.host, "host")
        guest_before = self.composer._validator.validate_package(self.guest, "guest")

        result = self.compose()
        output = Path(result["package"])
        self.assertTrue(output.is_dir())
        self.assertFalse((output / "provenance/guest/old-host-receipt.txt").exists())
        for role, relative in self.composer._validator.IMAGE_REL.items():
            self.assertEqual((output / relative).read_bytes(), (self.guest / relative).read_bytes(), role)
        self.assertEqual(
            (output / "system-images/android-36/meomeo/arm64-v8a/userdata.img").read_bytes(),
            (self.guest / "system-images/android-36/meomeo/arm64-v8a/userdata.img").read_bytes(),
        )

        output_entries = {row["path"]: row for row in self.composer._validator.inventory(output)}
        host_entries = {row["path"]: row for row in host_before["inventory"]}
        for path, row in host_entries.items():
            if not any(path.startswith(prefix) for prefix in self.composer.GUEST_PREFIXES):
                self.assertEqual(output_entries[path], row, path)
        self.assertEqual((output / "emulator/emulator").read_bytes(), b"host-engine")
        self.assertEqual((output / "platform-tools/adb").read_bytes(), b"host-adb")
        self.assertEqual(
            (output / self.composer.HOST_PROVENANCE_REL).read_bytes(),
            (self.host / self.composer.HOST_PROVENANCE_REL).read_bytes(),
        )
        self.assertEqual(
            (output / self.composer.GUEST_PROVENANCE_REL).read_bytes(),
            (self.guest / self.composer.GUEST_PROVENANCE_REL).read_bytes(),
        )
        composition = json.loads((output / self.composer.COMPOSITION_REL).read_text(encoding="utf-8"))
        self.assertEqual(composition["replacement"]["userdata"]["source"], "guest_system")
        self.assertFalse(composition["replacement"]["kernel_ramdisk_match_required"])
        self.assertTrue(composition["sources_before_after_unchanged"])
        self.assertIn("system.json", composition["changed_paths"])
        self.assertEqual(composition["host_preservation"]["derived_iosurface_transport_layer_production_rollout_accepted"], False)
        self.assertEqual(guest_before["image_hashes"]["userdata"], composition["replacement"]["userdata"]["sha256"])

    def test_kernel_and_ramdisk_mismatch_is_recorded_and_allowed(self) -> None:
        result = self.compose()
        output = Path(result["package"])
        composition = json.loads((output / self.composer.COMPOSITION_REL).read_text(encoding="utf-8"))
        self.assertNotEqual(composition["replacement"]["new_guest_image_roles"]["kernel"], composition["replacement"]["previous_host_image_roles"]["kernel"])
        self.assertNotEqual(composition["replacement"]["new_guest_image_roles"]["ramdisk"], composition["replacement"]["previous_host_image_roles"]["ramdisk"])

    def test_composes_aosp_only_guest_and_replaces_complete_guest_prefix(self) -> None:
        self.convert_to_aosp_only(self.guest)
        old_guest_only = self.host / "provenance/guest/old-host-receipt.txt"
        old_guest_only.write_bytes(b"old host guest-only record")
        self.refresh_manifest(self.host)

        result = self.compose(self.root / "aosp-output")
        output = Path(result["package"])
        verified = self.composer._validator.validate_package(output, "AOSP composed output")
        self.assertEqual(verified["distribution_mode"], self.composer._validator.AOSP_ONLY_DISTRIBUTION_MODE)
        self.assertFalse((output / "provenance/guest/old-host-receipt.txt").exists())
        composition = json.loads((output / self.composer.COMPOSITION_REL).read_text(encoding="utf-8"))
        self.assertEqual(
            composition["guest_distribution"]["mode"],
            self.composer._validator.AOSP_ONLY_DISTRIBUTION_MODE,
        )
        self.assertEqual(
            composition["guest_distribution"]["google_bundle_status"],
            self.composer._validator.AOSP_ONLY_GOOGLE_BUNDLE_STATUS,
        )
        self.assertEqual(
            composition["guest_distribution"]["audit_path"],
            self.composer._validator.AOSP_ONLY_AUDIT_REL,
        )
        self.assertEqual(
            composition["guest_distribution"]["audit_sha256"],
            verified["aosp_audit_sha256"],
        )
        for path, row in {
            item["path"]: item
            for item in self.composer._validator.inventory(self.host)
            if not any(item["path"].startswith(prefix) for prefix in self.composer.GUEST_PREFIXES)
        }.items():
            output_rows = {item["path"]: item for item in self.composer._validator.inventory(output)}
            self.assertEqual(output_rows[path], row, path)

    def test_composer_rejects_tampered_aosp_audit_before_publish(self) -> None:
        self.convert_to_aosp_only(self.guest)
        audit_path = self.guest / self.composer._validator.AOSP_ONLY_AUDIT_REL
        audit = json.loads(audit_path.read_text(encoding="utf-8"))
        audit["google_package_names"] = ["com.google.android.gms"]
        audit_path.write_text(json.dumps(audit, sort_keys=True) + "\n", encoding="utf-8")
        guest_path = self.guest / self.composer.GUEST_PROVENANCE_REL
        guest = json.loads(guest_path.read_text(encoding="utf-8"))
        guest["distribution_audit_sha256"] = self.composer._validator.sha256(audit_path)
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest(self.guest)

        output = self.root / "tampered-aosp-output"
        with self.assertRaisesRegex(self.composer.CompositionError, "google_package_names"):
            self.compose(output)
        self.assertFalse(output.exists())

    def test_preserves_historical_iosurface_ancestor_and_current_gpu0041_provenance(self) -> None:
        """Composition must not rewrite host provenance when backend generations differ.

        The historical IOSurface layer describes the 5b330f0b backend, while
        the current GPU0041 candidate is bound to ec156299.  That relationship
        is reviewed by the native promotion contract, not by this guest
        composer.  The composer therefore carries both records byte-for-byte
        and does not mark the candidate as production accepted.
        """

        historical_backend_sha = "5b330f0b17bdcc0b1043f3d5ada5ad3975fd13198603be212d7f1927acb8a8bc"
        current_backend_sha = "ec156299faf5315b758bdb2effbf3012f20496ef662f9e274d5255213ea83437"
        current_receipt_sha = "4dbc88cdb0fedee71d5f83b695fada45f05fbdad5238facb534495b324930e3f"
        current_delta_sha = "bd631ac8e772a6ca0d9c917ad1acf49919ded23f3663ac3bc79f3547d10e17c8"

        host_path = self.host / self.composer.HOST_PROVENANCE_REL
        host = json.loads(host_path.read_text(encoding="utf-8"))
        host["derived_iosurface_transport_layer"].update(
            {
                "release_id": "historical-iosurface-transport-new0016",
                "derived_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_sha256": historical_backend_sha,
                "delta_provenance_path": "provenance/host/iosurface-transport-delta-provenance.json",
                "production_rollout_accepted": False,
            }
        )
        host["derived_gpu_model_0041_layer"] = {
            "schema": "meomeoplayer.gpu-model-candidate-reference.v1",
            "backend_sha256": current_backend_sha,
            "receipt_path": "provenance/host/new0041-gpu-model-candidate-receipt.json",
            "receipt_sha256": current_receipt_sha,
            "delta_path": "provenance/host/new0041-gpu-model-candidate-delta.json",
            "delta_sha256": current_delta_sha,
            "runtime_verified": False,
            "production_rollout_accepted": False,
        }
        host["current_backend_revision"] = {
            "sha256": current_backend_sha,
            "receipt_path": "provenance/host/new0041-gpu-model-candidate-receipt.json",
            "status": "guest_unverified",
        }
        host_path.write_text(json.dumps(host, sort_keys=True) + "\n", encoding="utf-8")

        provenance_files = {
            "provenance/host/iosurface-transport-delta-provenance.json": {
                "schema": "meomeoplayer.iosurface-transport-host-delta-provenance.v1",
                "release_id": "historical-iosurface-transport-new0016",
                "backend_delta": {
                    "path": "emulator/lib64/libgfxstream_backend.dylib",
                    "derived_sha256": historical_backend_sha,
                },
            },
            "provenance/host/new0041-gpu-model-candidate-receipt.json": {
                "schema": "meomeoplayer.gpu-model-linked-candidate.v1",
                "backend_sha256": current_backend_sha,
                "runtime_verified": False,
            },
            "provenance/host/new0041-gpu-model-candidate-delta.json": {
                "schema": "meomeoplayer.gpu-model-candidate-delta.v1",
                "source_backend_sha256": "87a74fb27e2b3ca74360e68ebbd03285dfc7861b9fbcf7b32f5c7b7d4044785b",
                "backend_sha256": current_backend_sha,
                "release_qualified": False,
            },
        }
        provenance_bytes: dict[str, bytes] = {}
        for relative, value in provenance_files.items():
            path = self.host / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            encoded = (json.dumps(value, sort_keys=True) + "\n").encode()
            path.write_bytes(encoded)
            provenance_bytes[relative] = encoded
        self.refresh_manifest(self.host)
        host_before = self.composer._validator.validate_package(self.host, "host")
        host_provenance_before = host_path.read_bytes()

        result = self.compose(self.root / "gpu0041-lineage-output")
        output = Path(result["package"])
        output_host_path = output / self.composer.HOST_PROVENANCE_REL

        self.assertTrue(result["host_bytes_preserved"])
        self.assertFalse(result["production_rollout_accepted"])
        self.assertEqual(output_host_path.read_bytes(), host_provenance_before)
        for relative, expected in provenance_bytes.items():
            self.assertEqual((output / relative).read_bytes(), expected, relative)

        output_host = json.loads(output_host_path.read_text(encoding="utf-8"))
        self.assertEqual(
            output_host["derived_iosurface_transport_layer"]["derived_backend_sha256"],
            historical_backend_sha,
        )
        self.assertEqual(
            output_host["derived_gpu_model_0041_layer"]["backend_sha256"],
            current_backend_sha,
        )
        self.assertFalse(output_host["derived_gpu_model_0041_layer"]["production_rollout_accepted"])
        self.assertEqual(output_host["current_backend_revision"]["sha256"], current_backend_sha)

        output_entries = {row["path"]: row for row in self.composer._validator.inventory(output)}
        host_entries = {row["path"]: row for row in host_before["inventory"]}
        for path, row in host_entries.items():
            if not any(path.startswith(prefix) for prefix in self.composer.GUEST_PREFIXES):
                self.assertEqual(output_entries[path], row, path)

    def test_unchanged_kernel_is_not_listed_as_changed(self) -> None:
        kernel = self.composer._validator.IMAGE_REL["kernel"]
        (self.guest / kernel).write_bytes((self.host / kernel).read_bytes())
        provenance_path = self.guest / self.composer.GUEST_PROVENANCE_REL
        provenance = json.loads(provenance_path.read_text(encoding="utf-8"))
        provenance["images"]["kernel"]["sha256"] = self.composer._validator.sha256(self.guest / kernel)
        provenance_path.write_text(json.dumps(provenance, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest(self.guest)
        result = self.compose()
        composition = json.loads((Path(result["package"]) / self.composer.COMPOSITION_REL).read_text(encoding="utf-8"))
        self.assertNotIn(kernel, composition["changed_paths"])
        self.assertIn(kernel, composition["replacement"]["copied_guest_paths"])

    def test_family_mismatch_is_rejected_before_publish(self) -> None:
        provenance = self.guest / self.composer.GUEST_PROVENANCE_REL
        value = json.loads(provenance.read_text(encoding="utf-8"))
        value["source_tag"] = "android-16.0.0_r5"
        provenance.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest(self.guest)
        output = self.root / "family-mismatch-output"
        with self.assertRaisesRegex(self.composer.CompositionError, "source_tag"):
            self.compose(output)
        self.assertFalse(output.exists())

    def test_tampered_guest_is_rejected_by_inventory(self) -> None:
        path = self.guest / self.composer._validator.IMAGE_REL["system"]
        with path.open("ab") as stream:
            stream.write(b"tampered")
        output = self.root / "tampered-output"
        with self.assertRaises(self.composer.CompositionError):
            self.compose(output)
        self.assertFalse(output.exists())

    def test_symlink_escape_is_rejected(self) -> None:
        link = self.guest / "system-images/android-36/meomeo/arm64-v8a/escape"
        link.symlink_to("/etc/passwd")
        output = self.root / "symlink-output"
        with self.assertRaisesRegex(self.composer.CompositionError, "symlink"):
            self.compose(output)
        self.assertFalse(output.exists())

    def test_host_accepted_iosurface_layer_is_rejected_without_rewrite(self) -> None:
        provenance = self.host / self.composer.HOST_PROVENANCE_REL
        value = json.loads(provenance.read_text(encoding="utf-8"))
        value["derived_iosurface_transport_layer"]["production_rollout_accepted"] = True
        provenance.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest(self.host)
        output = self.root / "accepted-host-output"
        with self.assertRaisesRegex(self.composer.CompositionError, "production_rollout_accepted"):
            self.compose(output)
        self.assertFalse(output.exists())
        self.assertTrue(json.loads(provenance.read_text(encoding="utf-8"))["derived_iosurface_transport_layer"]["production_rollout_accepted"])

    def test_output_overlap_is_rejected(self) -> None:
        output = self.host / "nested-output"
        with self.assertRaisesRegex(self.composer.CompositionError, "host system"):
            self.compose(output)
        self.assertFalse(output.exists())

    def test_output_symlink_alias_to_documents_is_rejected(self) -> None:
        documents = self.root / "Documents"
        documents.mkdir()
        alias = self.root / "documents-alias"
        alias.symlink_to(documents, target_is_directory=True)
        with self.assertRaisesRegex(self.composer.CompositionError, "Documents"):
            self.compose(alias / "output")

    def test_output_symlink_alias_to_input_is_rejected(self) -> None:
        alias = self.root / "host-alias"
        alias.symlink_to(self.host, target_is_directory=True)
        with self.assertRaisesRegex(self.composer.CompositionError, "host system"):
            self.compose(alias / "output")

    def test_existing_output_is_rejected(self) -> None:
        output = self.root / "existing-output"
        output.mkdir()
        (output / "marker").write_bytes(b"protected")
        with self.assertRaisesRegex(self.composer.CompositionError, "already exists"):
            self.compose(output)
        self.assertEqual((output / "marker").read_bytes(), b"protected")

    def test_atomic_failure_removes_private_staging(self) -> None:
        output = self.root / "atomic-output"
        with mock.patch.object(self.composer, "_clone_host_tree", side_effect=RuntimeError("injected copy failure")):
            with self.assertRaises(RuntimeError):
                self.compose(output)
        self.assertFalse(output.exists())
        self.assertEqual(list(self.root.glob(".atomic-output.compose-*")), [])

    def test_large_image_copy_preserves_metadata_and_isolates_guest_writes(self) -> None:
        source = self.root / "source-userdata.img"
        original = (b"immutable-android-userdata\x00" * 100_000)
        source.write_bytes(original)
        source.chmod(0o640)
        os.utime(source, ns=(1_700_000_000_000_000_000, 1_700_000_000_000_000_000))
        destination = self.root / "composed" / "userdata.img"

        self.composer._copy_entry(source, destination, self.root)

        self.assertEqual(destination.read_bytes(), original)
        self.assertEqual(destination.stat().st_mode & 0o777, 0o640)
        self.assertEqual(destination.stat().st_mtime_ns, source.stat().st_mtime_ns)
        self.assertNotEqual(destination.stat().st_ino, source.stat().st_ino)
        with destination.open("r+b") as stream:
            stream.seek(1_048_576)
            stream.write(b"guest-modified")
        self.assertEqual(source.read_bytes(), original)
        self.assertNotEqual(destination.read_bytes(), original)

    @unittest.skipUnless(sys.platform == "darwin", "clonefile(2) is Darwin-only")
    def test_required_clone_is_actual_clonefile_and_write_isolated(self) -> None:
        source = self.root / "required-clone-source.img"
        original = b"required-clone-input\x00" * 100_000
        self.assertGreaterEqual(len(original), self.composer.CLONE_THRESHOLD_BYTES)
        source.write_bytes(original)
        source.chmod(0o640)
        destination = self.root / "required-clone" / "userdata.img"
        report = self.composer._packager.new_copy_strategy_report(
            self.composer.COPY_MODE_REQUIRED_CLONE
        )

        self.composer._copy_entry(
            source,
            destination,
            self.root,
            self.composer.COPY_MODE_REQUIRED_CLONE,
            report,
        )

        self.assertEqual(destination.read_bytes(), original)
        self.assertNotEqual(destination.stat().st_ino, source.stat().st_ino)
        self.assertEqual(destination.stat().st_mode & 0o777, 0o640)
        with destination.open("r+b") as stream:
            stream.seek(4096)
            stream.write(b"changed-only-in-composed-clone")
        self.assertEqual(source.read_bytes(), original)
        self.assertEqual(report["regular_files"]["clonefile"], 1)
        self.assertEqual(report["regular_files"]["byte_copy"], 0)

    @unittest.skipUnless(sys.platform == "darwin", "clonefile(2) is Darwin-only")
    def test_required_clone_refuses_unsupported_clone_without_byte_copy_fallback(self) -> None:
        source = self.root / "required-clone-source.img"
        source.write_bytes(b"required-clone-input\x00" * 100_000)
        destination = self.root / "required-clone" / "userdata.img"
        report = self.composer._packager.new_copy_strategy_report(
            self.composer.COPY_MODE_REQUIRED_CLONE
        )

        with mock.patch.object(
            self.composer._packager,
            "invoke_clonefile",
            side_effect=self.composer._packager.PackagingError(
                "synthetic clonefile(2) failed: errno=95 (Operation not supported); "
                "required-clone does not fall back to byte-copy"
            ),
        ):
            with self.assertRaisesRegex(
                self.composer.CompositionError,
                "does not fall back to byte-copy",
            ):
                self.composer._copy_entry(
                    source,
                    destination,
                    self.root,
                    self.composer.COPY_MODE_REQUIRED_CLONE,
                    report,
                )

        self.assertFalse(destination.exists())
        self.assertEqual(report["regular_files"]["clonefile"], 0)
        self.assertEqual(report["regular_files"]["byte_copy"], 0)

    @unittest.skipUnless(sys.platform == "darwin", "clonefile(2) is Darwin-only")
    def test_required_clone_composition_records_strict_strategy(self) -> None:
        large = b"large-composition-input\x00" * 100_000
        host_engine = self.host / "emulator/emulator"
        host_engine.write_bytes(large)
        self.refresh_manifest(self.host)
        guest_system = self.guest / self.composer._validator.IMAGE_REL["system"]
        guest_system.write_bytes(large)
        guest_provenance = self.guest / self.composer.GUEST_PROVENANCE_REL
        guest_value = json.loads(guest_provenance.read_text(encoding="utf-8"))
        guest_value["images"]["system"]["sha256"] = self.composer._validator.sha256(guest_system)
        guest_provenance.write_text(json.dumps(guest_value, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest(self.guest)

        result = self.composer.compose(
            self.host,
            self.guest,
            self.root / "required-clone-composition",
            "required-clone-release",
            self.composer.COPY_MODE_REQUIRED_CLONE,
        )
        output = Path(result["package"])
        strategy = result["copy_strategy"]
        self.assertEqual(result["host_clone_method"], "clonefile(2)")
        self.assertEqual(strategy["requested"], "required-clone")
        self.assertEqual(strategy["actual"]["large_regular_files"], "clonefile(2)")
        self.assertGreaterEqual(strategy["regular_files"]["clonefile"], 2)
        composition = json.loads(
            (output / self.composer.COMPOSITION_REL).read_text(encoding="utf-8")
        )
        self.assertEqual(composition["copy_strategy"], strategy)
        self.assertNotEqual((output / "emulator/emulator").stat().st_ino, host_engine.stat().st_ino)
        with (output / "emulator/emulator").open("r+b") as stream:
            stream.seek(4096)
            stream.write(b"output-only-change")
        self.assertEqual(host_engine.read_bytes(), large)

    def test_source_change_during_copy_is_rejected_and_not_published(self) -> None:
        output = self.root / "source-change-output"
        original = self.composer._replace_guest_prefixes

        def mutate_after_copy(staging: Path, guest: Path, *copy_args) -> None:
            original(staging, guest, *copy_args)
            with (guest / self.composer._validator.IMAGE_REL["vendor"]).open("ab") as stream:
                stream.write(b"changed while composing")

        with mock.patch.object(self.composer, "_replace_guest_prefixes", side_effect=mutate_after_copy):
            with self.assertRaisesRegex(self.composer.CompositionError, "source changed"):
                self.compose(output)
        self.assertFalse(output.exists())
        self.assertEqual(list(self.root.glob(".source-change-output.compose-*")), [])


if __name__ == "__main__":
    unittest.main()
