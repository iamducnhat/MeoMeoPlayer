#!/usr/bin/env python3
"""Pure checks for the disposable managed-guest upgrade harness.

The tests use small synthetic packages.  They never call QEMU, ADB, an
installer, or a production runtime path.
"""

from __future__ import annotations

import importlib.util
import copy
import contextlib
import io
import json
from pathlib import Path
import shutil
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "validate-managed-guest-upgrade-clone.py"


def load_helper():
    spec = importlib.util.spec_from_file_location("managed_guest_upgrade_clone_test", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ManagedGuestUpgradeCloneTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.helper = load_helper()

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-guest-upgrade-test-")
        self.root = Path(self.temp.name)
        self.gms = self.root / "gms"
        self.gms.mkdir()
        for name, data in {
            "Phonesky.apk": b"phonesky",
            "GmsCore.apk": b"gms-core",
            "Gsf.apk": b"gsf",
            "permissions.xml": b"<permissions/>\n",
        }.items():
            (self.gms / name).write_bytes(data)
        (self.gms / "bundle.json").write_text(json.dumps({
            "schema": 1,
            "distribution": "operator-provided",
            "packages": {
                "play_store": {"package": "com.android.vending", "apk": "Phonesky.apk", "sha256": self.helper.sha256(self.gms / "Phonesky.apk"), "signer_cert_sha256": "1" * 64},
                "gms_core": {"package": "com.google.android.gms", "apk": "GmsCore.apk", "sha256": self.helper.sha256(self.gms / "GmsCore.apk"), "signer_cert_sha256": "2" * 64},
                "gsf": {"package": "com.google.android.gsf", "apk": "Gsf.apk", "sha256": self.helper.sha256(self.gms / "Gsf.apk"), "signer_cert_sha256": "3" * 64},
            },
        }) + "\n", encoding="utf-8")
        self.gms_info = self.helper.validate_gms_bundle(self.gms)
        self.protocol = self.root / "root-source"
        for relative, data in {
            "protocol/meomeo_root_protocol.h": b"constexpr uint8_t kProtocolVersion = 1; constexpr auto kMagic = \"MMRP\";\n",
            "rootd/meomeorootd.cpp": b"rootd-v1",
            "su/meomeo-su.cpp": b"su-v1",
            "root-shell/meomeo-root-shell.cpp": b"shell-v1",
        }.items():
            path = self.protocol / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)

        self.base = self.make_package("base", system=b"base-system", vendor=b"base-vendor", userdata=b"base-userdata")
        self.candidate = self.make_package("candidate", system=b"candidate-system", vendor=b"candidate-vendor", userdata=b"candidate-userdata")
        self.host = self.root / "host"
        shutil.copytree(self.base, self.host)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def make_package(self, name: str, *, system: bytes, vendor: bytes, userdata: bytes) -> Path:
        package = self.root / name
        image_root = package / self.helper.IMAGE_ROOT
        image_root.mkdir(parents=True)
        for filename, data in {
            "kernel-ranchu": b"same-kernel",
            "ramdisk.img": b"same-ramdisk",
            "system.img": system,
            "vendor.img": vendor,
            "userdata.img": userdata,
        }.items():
            (image_root / filename).write_bytes(data)
        (package / "emulator").mkdir()
        (package / "emulator/emulator").write_bytes(b"emulator")
        (package / "emulator/qemu/darwin-aarch64").mkdir(parents=True)
        (package / "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless").write_bytes(b"qemu")
        (package / "platform-tools").mkdir()
        (package / "platform-tools/adb").write_bytes(b"adb")
        guest = {
            "schema": "meomeoplayer.managed-android-guest-provenance.v1",
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "source_tag": "android-16.0.0_r4",
            "manifest_commit": "a" * 40,
            "goldfish_commit": "b" * 40,
            "root_service": "meomeorootd",
            "root_client": "su",
            "root_route": "meomeorootd broker with su client",
            "google_bundle_status": "PREBAKED_IN_GUEST",
            "google_bundle_sha256": self.gms_info["source_sha256"],
            "images": {},
        }
        for image_name, relative in self.helper.IMAGE_REL.items():
            path = package / relative
            guest["images"][image_name] = {
                "format": "aosp-emulator-export",
                "package_path": relative,
                "sha256": self.helper.sha256(path),
            }
        guest_path = package / self.helper.GUEST_PROVENANCE_REL
        guest_path.parent.mkdir(parents=True, exist_ok=True)
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")
        host_path = package / self.helper.HOST_PROVENANCE_REL
        host_path.parent.mkdir(parents=True, exist_ok=True)
        host_path.write_text(json.dumps({
            "schema": "meomeoplayer.managed-android-host-provenance.v1",
            "product": "MeoMeoPlayer",
            "engine_path": "emulator/emulator",
            "target": "darwin_aarch64",
        }, sort_keys=True) + "\n", encoding="utf-8")
        manifest = {
            "schema": self.helper.MANAGED_SYSTEM_SCHEMA,
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "release_id": name,
            "guest_source_provenance": {"path": self.helper.GUEST_PROVENANCE_REL, "sha256": self.helper.sha256(guest_path)},
            "host_source_provenance": {"path": self.helper.HOST_PROVENANCE_REL, "sha256": self.helper.sha256(host_path)},
            "files": self.helper.inventory(package),
        }
        (package / "system.json").write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")
        return package

    def refresh_package_manifest(self, package: Path) -> None:
        manifest_path = package / "system.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        guest_path = package / self.helper.GUEST_PROVENANCE_REL
        host_path = package / self.helper.HOST_PROVENANCE_REL
        manifest["guest_source_provenance"] = {
            "path": self.helper.GUEST_PROVENANCE_REL,
            "sha256": self.helper.sha256(guest_path),
        }
        manifest["host_source_provenance"] = {
            "path": self.helper.HOST_PROVENANCE_REL,
            "sha256": self.helper.sha256(host_path),
        }
        manifest["files"] = self.helper.inventory(package)
        manifest_path.write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")

    def convert_to_aosp_only(self, package: Path) -> None:
        image_root = package / self.helper.IMAGE_ROOT
        for name in sorted(self.helper.AOSP_REQUIRED_IMAGE_NAMES):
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

        guest_path = package / self.helper.GUEST_PROVENANCE_REL
        guest = json.loads(guest_path.read_text(encoding="utf-8"))
        guest.update(
            {
                "google_bundle_status": self.helper.AOSP_ONLY_GOOGLE_BUNDLE_STATUS,
                "google_bundle_sha256": None,
                "distribution_mode": self.helper.AOSP_ONLY_DISTRIBUTION_MODE,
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
        for _path_key, hash_key, relative in (
            ("raw_build_provenance_path", "raw_build_provenance_sha256", "provenance/guest/aosp-build-provenance.txt"),
            ("source_hashes_path", "source_hashes_sha256", "provenance/guest/aosp-source.sha256"),
            ("artifact_hashes_path", "artifact_hashes_sha256", "provenance/guest/aosp-artifacts.sha256"),
            ("emulator_inputs_path", "emulator_inputs_sha256", "provenance/guest/aosp-emulator-inputs.sha256"),
        ):
            guest[hash_key] = self.helper.sha256(package / relative)

        image_root_relative = self.helper.IMAGE_ROOT.as_posix() + "/"
        guest_image_files = [
            {
                "path": row["path"],
                "sha256": row["sha256"],
            }
            for row in self.helper.inventory(package)
            if row["path"].startswith(image_root_relative)
            and row["path"] != image_root_relative + "source.properties"
            and row["kind"] == "regular"
        ]
        audit = {
            "schema": self.helper.AOSP_ONLY_AUDIT_SCHEMA,
            "status": "PASSED",
            "distribution_mode": self.helper.AOSP_ONLY_DISTRIBUTION_MODE,
            "google_bundle_status": self.helper.AOSP_ONLY_GOOGLE_BUNDLE_STATUS,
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
        audit_path = package / self.helper.AOSP_ONLY_AUDIT_REL
        audit_path.parent.mkdir(parents=True, exist_ok=True)
        audit_path.write_text(json.dumps(audit, sort_keys=True) + "\n", encoding="utf-8")
        guest["distribution_audit_path"] = self.helper.AOSP_ONLY_AUDIT_REL
        guest["distribution_audit_sha256"] = self.helper.sha256(audit_path)
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_package_manifest(package)

    def validate_packages(self):
        base = self.helper.validate_package(self.base, "base")
        candidate = self.helper.validate_package(self.candidate, "candidate")
        host = self.helper.validate_package(self.host, "host")
        protocol = self.helper.read_protocol_contract(self.protocol)
        return base, candidate, host, protocol

    def rewrite_manifest_files(self, package: Path, files: list[dict]) -> None:
        manifest_path = package / "system.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["files"] = files
        manifest_path.write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")

    def test_package_inventory_accepts_omitted_and_null_regular_targets(self) -> None:
        manifest_path = self.candidate / "system.json"
        omitted_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        omitted_result = self.helper.validate_package(self.candidate, "candidate")

        null_manifest = copy.deepcopy(omitted_manifest)
        for row in null_manifest["files"]:
            if row["kind"] == "regular":
                row["target"] = None
        self.rewrite_manifest_files(self.candidate, null_manifest["files"])
        before_validation = manifest_path.read_bytes()
        null_result = self.helper.validate_package(self.candidate, "candidate")

        self.assertEqual(null_result["inventory"], omitted_result["inventory"])
        self.assertEqual(null_result["guest_provenance_sha256"], omitted_result["guest_provenance_sha256"])
        self.assertEqual(manifest_path.read_bytes(), before_validation)
        self.assertTrue(
            all("target" not in row for row in null_result["inventory"] if row["kind"] == "regular")
        )

    def test_package_inventory_rejects_non_null_regular_target(self) -> None:
        manifest = json.loads((self.candidate / "system.json").read_text(encoding="utf-8"))
        regular = next(row for row in manifest["files"] if row["kind"] == "regular")
        regular["target"] = "unexpected-target"
        self.rewrite_manifest_files(self.candidate, manifest["files"])

        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "unexpected non-null target"):
            self.helper.validate_package(self.candidate, "candidate")

    def test_package_inventory_rejects_missing_or_null_symlink_target(self) -> None:
        symlink = self.candidate / "emulator" / "libhelper"
        symlink.symlink_to("emulator")
        manifest = json.loads((self.candidate / "system.json").read_text(encoding="utf-8"))
        manifest["files"] = self.helper.inventory(self.candidate)
        symlink_row = next(row for row in manifest["files"] if row["path"] == "emulator/libhelper")
        original_target = symlink_row["target"]

        for invalid_target in ("missing", "null"):
            with self.subTest(invalid_target=invalid_target):
                candidate_files = copy.deepcopy(manifest["files"])
                candidate_row = next(row for row in candidate_files if row["path"] == "emulator/libhelper")
                if invalid_target == "missing":
                    candidate_row.pop("target")
                else:
                    candidate_row["target"] = None
                self.rewrite_manifest_files(self.candidate, candidate_files)
                with self.assertRaisesRegex(self.helper.UpgradeValidationError, "symlink entry has an invalid target"):
                    self.helper.validate_package(self.candidate, "candidate")

        symlink_row["target"] = original_target

    def test_package_inventory_rejects_real_regular_hash_mismatch(self) -> None:
        manifest = json.loads((self.candidate / "system.json").read_text(encoding="utf-8"))
        regular = next(row for row in manifest["files"] if row["kind"] == "regular")
        regular["sha256"] = "0" * 64
        self.rewrite_manifest_files(self.candidate, manifest["files"])

        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "package inventory does not match"):
            self.helper.validate_package(self.candidate, "candidate")

    def make_runtime_baseline(self) -> dict:
        packages = {}
        for index, package in enumerate(self.helper.RUNTIME_BASELINE_REQUIRED_PACKAGES, start=1):
            path = f"/data/app/{package}/base.apk"
            packages[package] = {
                "version_code": str(100 + index),
                "paths": [path],
                "apk_sha256": {path: str(index) * 64},
                "base_certificate_sha256": chr(ord("a") + index - 1) * 64,
                "base_v3_verified": True,
            }
        return {
            "schema": self.helper.RUNTIME_BASELINE_SCHEMA,
            "boot_id": "0123456789abcdef0123456789abcdef",
            "serial": "emulator-5554",
            "packages": packages,
        }

    def make_full_guest_proof(
        self,
        candidate: dict,
        *,
        requested_seconds: float = 900.0,
        target_seconds: float = 900.0,
        elapsed_seconds: float = 900.5,
        frames: int = 60,
        nonzero_rgb_frames: int = 60,
        rpc_errors: int = 0,
        soak_completed: bool = True,
    ) -> dict:
        """Build the actual full-guest HardwareSoak report shape."""

        return {
            "schema": self.helper.FULL_GUEST_PROOF_SCHEMA,
            "duration_requested_seconds": requested_seconds,
            "errors": [],
            "managed_package": {
                "package": str(self.candidate),
                "manifest_sha256": candidate["manifest_sha256"],
                "installed": False,
            },
            "guest_assertions": {"boot_completed": True, "uid0": True},
            "counters": {
                "frames": frames,
                "nonzero_frames": frames,
                "nonzero_rgb_frames": nonzero_rgb_frames,
                "rpc_errors": rpc_errors,
                "adb_errors": 0,
            },
            "soak": {
                "elapsed_seconds": elapsed_seconds,
                "target_seconds": target_seconds,
                "frames": frames,
                "nonzero_frames": frames,
                "nonzero_rgb_frames": nonzero_rgb_frames,
                "rpc_errors": rpc_errors,
                "completed": soak_completed,
            },
            "shutdown": {"engine_exit_code": 0, "clean_exit_zero": True},
            "cleanup": {
                "completed_at": "2026-10-17T22:30:00+0700",
                "engine_exit_code": 0,
                "canonical_mutated": False,
                "owned_avd_mutated": False,
            },
            "canonical_immutability_check": {
                "canonical_manifest_unchanged": True,
                "canonical_qemu_unchanged": True,
            },
        }

    def make_native_lifecycle_proof(
        self,
        candidate: dict,
        *,
        requested_seconds: float = 900.0,
        workload_seconds: float = 900.5,
        progress_seconds: float = 900.25,
    ) -> dict:
        """Build the final report shape emitted by ManagedAndroidGuestLifecycleTests."""

        fingerprint = self.helper.native_candidate_fingerprint(candidate)
        frame_arrival = {
            "measurement": "DisplayFrameStore.$image presentation callbacks",
            "published_frame_count": 1800,
            "sequence_start": 200,
            "sequence_end": 2000,
            "sequence_delta": 1800,
            "sequence_gap_count": 0,
            "interval_sample_count": 1800,
            "interval_sample_window": 32768,
            "first_arrival_uptime": 1000.0,
            "last_arrival_uptime": 1900.0,
        }
        canonical = {
            "root": fingerprint["root"],
            "manifest_sha256": fingerprint["manifest_sha256"],
            "engine_sha256": fingerprint["engine_sha256"],
            "adb_sha256": fingerprint["adb_sha256"],
            "image_sha256": fingerprint["image_sha256"],
            "inventory_count": fingerprint["inventory_count"],
            "image_digests": fingerprint["image_digests"].copy(),
        }
        return {
            "schema": self.helper.NATIVE_LIFECYCLE_PROOF_SCHEMA,
            "status": "passed",
            "stage": "complete",
            "package_path": fingerprint["root"],
            "duration_requested_seconds": requested_seconds,
            "elapsed_seconds": 901.0,
            "managed_system": {
                "release_id": fingerprint["release_id"],
                "manifest_sha256": fingerprint["manifest_sha256"],
                "engine_sha256": fingerprint["engine_sha256"],
                "engine_path": fingerprint["engine_path"],
                "adb_path": fingerprint["adb_path"],
                "image_path": fingerprint["image_path"],
                "adb_sha256": fingerprint["adb_sha256"],
                "image_sha256": fingerprint["image_sha256"],
                "inventory_count": fingerprint["inventory_count"],
                "image_digests": fingerprint["image_digests"].copy(),
            },
            "canonical_before": canonical,
            "canonical_after": copy.deepcopy(canonical),
            "claims": {
                "managed_package_verified": True,
                "canonical_package_unchanged": True,
                "boot_fence_verified": True,
                "root_uid_zero": True,
                "display_mmap_verified": True,
                "frame_sequence_progressed": True,
                "angle_metal_hardware_verified": True,
                "no_software_renderer_observed": True,
                "runtime_exit_status_zero": True,
                "netsim_process_gone": True,
                "netsim_ini_removed": True,
                "netsim_forced": False,
            },
            "configuration": {
                "graphics": "host",
                "display_width": 1600,
                "display_height": 900,
            },
            "display": {
                "transport": "mmap",
                "uses_shared_memory": True,
                "width": 1600,
                "height": 900,
                "frame_sequence": 2000,
                "last_frame_arrival_uptime": 1900.0,
                "fps": 30.0,
            },
            "graphics_declaration": {
                "schema": "meomeoplayer.angle-metal-loader.v1",
                "backend": "angle-metal",
                "environment": {
                    "ANGLE_DEFAULT_PLATFORM": "metal",
                    "ANDROID_EGL_ON_EGL": "1",
                },
            },
            "renderer_proof": {
                "hardware_evidence": True,
                "angle_evidence": True,
                "metal_evidence": True,
                "software_markers": [],
            },
            "root": {"adb_uid": 0, "is_root": True},
            "progress": {
                "status": "running",
                "elapsed_seconds": progress_seconds,
                "requested_duration_seconds": requested_seconds,
                "frame_arrival": copy.deepcopy(frame_arrival),
                "online_games": False,
            },
            "workload": {
                "duration_seconds": workload_seconds,
                "requested_duration_seconds": requested_seconds,
                "frame_arrival": copy.deepcopy(frame_arrival),
                "contexts": [
                    {"name": "home", "elapsed_seconds": 1.0, "frame_sequence": 220},
                    {"name": "settings", "elapsed_seconds": 10.0, "frame_sequence": 500},
                ],
                "online_games": False,
                "transport": "native DisplayBridge MMAP",
            },
            "cleanup": {
                "runtime_stopped": True,
                "runtime_exit_status": 0,
                "runtime_reset": True,
                "runtime_removed": True,
                "runtime_log_preserved": True,
                "errors": [],
                "netsim_cleanup": {
                    "observed": True,
                    "pid": 1234,
                    "ini_path": str(self.root / "privatevalidationwork/netsim.ini"),
                    "process_gone": True,
                    "ini_removed": True,
                    "forced": False,
                },
            },
            "diagnostics_after_stop": {
                "new_engine_reports": [],
                "new_runtime_artifacts": [],
                "new_macos_reports": [],
            },
        }

    def make_native_companion_receipt(self, candidate: dict) -> dict:
        """Build a raw 120-second fullguest receipt bound through source."""

        fingerprint = self.helper.native_candidate_fingerprint(candidate)
        source = {
            "system": fingerprint["root"],
            "manifest": str(self.candidate / "system.json"),
            "manifest_sha256": fingerprint["manifest_sha256"],
            "file_count": fingerprint["inventory_count"],
            "qemu": fingerprint["qemu_path"],
            "qemu_sha256": fingerprint["qemu_sha256"],
            "read_only": True,
            "guest_entries_unchanged": True,
            "engine": fingerprint["engine_path"],
            "engine_sha256": fingerprint["engine_sha256"],
            "images": {
                name: {"package": {"sha256": digest}}
                for name, digest in fingerprint["image_digests"].items()
            },
        }
        document = self.make_full_guest_proof(
            candidate,
            requested_seconds=120.0,
            target_seconds=120.0,
            elapsed_seconds=120.5,
        )
        document["source"] = source
        document["managed_package"] = {
            "package": str(self.root / "raw-fullguest-clone"),
            "manifest_sha256": "c" * 64,
            "installed": False,
            "source_qemu_sha256": fingerprint["qemu_sha256"],
            # Deliberately different from the candidate QEMU hash: this is a
            # disposable clone/header identity and must not be compared.
            "qemu_sha256": "d" * 64,
        }
        document["guest_assertions"].update({
            "uid0": True,
            "play_store_present": True,
            "play_store_paths": "package:/product/priv-app/MeoMeoPlayStore/MeoMeoPlayStore.apk",
            "default_home_component": "dev.meomeoplayer.home/.MainActivity",
            "default_home_exit": 0,
            "id": "uid=0(root) gid=0(root) context=u:r:su:s0",
        })
        document["shutdown"].update({
            "engine_related_diagnostic_reports": [],
            "new_diagnostic_reports": [],
            "no_engine_related_ips": True,
            "no_new_ips": True,
        })
        return document

    def test_runtime_baseline_requires_google_package_entries(self) -> None:
        document = self.make_runtime_baseline()
        document["packages"].pop("com.google.android.gsf")
        path = self.root / "runtime-baseline.json"
        path.write_text(json.dumps(document) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "missing required package"):
            self.helper.validate_runtime_baseline(path)

    def test_runtime_baseline_accepts_single_platform_apk_without_base_suffix(self) -> None:
        document = self.make_runtime_baseline()
        package = "com.google.android.gsf"
        path_value = "/system_ext/priv-app/MeoMeoGsf/MeoMeoGsf.apk"
        document["packages"][package]["paths"] = [path_value]
        document["packages"][package]["apk_sha256"] = {path_value: "3" * 64}
        path = self.root / "runtime-baseline.json"
        path.write_text(json.dumps(document) + "\n", encoding="utf-8")
        baseline = self.helper.validate_runtime_baseline(path)
        self.assertEqual(baseline["packages"][package]["base_path"], path_value)

    def test_runtime_baseline_matches_version_paths_hashes_and_active_signer(self) -> None:
        path = self.root / "runtime-baseline.json"
        path.write_text(json.dumps(self.make_runtime_baseline()) + "\n", encoding="utf-8")
        baseline = self.helper.validate_runtime_baseline(path)
        package = "com.google.android.gms"
        expected = baseline["packages"][package]
        runtime = copy.deepcopy(expected)
        runtime["apk_receipts"] = {}
        self.assertTrue(self.helper.compare_runtime_package_to_baseline(package, runtime, baseline)["passed"])

        for field, bad_value, message in (
            ("apk_sha256", {expected["paths"][0]: "f" * 64}, "APK hashes"),
            ("base_certificate_sha256", "f" * 64, "base certificate"),
            ("version_code", "999", "version_code"),
        ):
            tampered = copy.deepcopy(runtime)
            tampered[field] = bad_value
            with self.subTest(field=field):
                with self.assertRaisesRegex(self.helper.UpgradeValidationError, message):
                    self.helper.compare_runtime_package_to_baseline(package, tampered, baseline)

    def test_apksigner_v3_parser_accepts_current_verbose_label(self) -> None:
        current = """Verifies
Verified using v1 scheme (JAR signing): false
Verified using v2 scheme (APK Signature Scheme v2): false
Verified using v3 scheme (APK Signature Scheme v3): true
Verified using v3.1 scheme (APK Signature Scheme v3.1): false
"""
        self.assertTrue(self.helper.parse_v3_verification(current))
        self.assertFalse(self.helper.parse_v3_verification(current.replace("v3): true", "v3): false")))
        self.assertFalse(self.helper.parse_v3_verification("Verified using v3.1 scheme (APK Signature Scheme v3.1): true\n"))

    def test_runtime_baseline_is_required_by_boot_gate_but_not_bundled_pure_gate(self) -> None:
        expected = {package: "f" * 64 for package in self.helper.CORE_PACKAGES}
        evidence = {
            "boot_completed": "1",
            "boot_id_valid": True,
            "id": "uid=0(root) gid=0(root) context=u:r:su:s0",
            "root_status": {"daemon": "meomeorootd"},
            "root_process": {"present": True},
            "selinux": "Enforcing",
            "home": {"paths": "package:/system/priv-app/Home.apk", "resolved": "dev.meomeoplayer.home/.MainActivity"},
            "root_ui": {"paths": "package:/system/priv-app/Root.apk"},
            "store": {"paths": "package:/product/priv-app/Store.apk"},
            "signers": expected.copy(),
            "source_userdata_not_copied": True,
        }
        self.assertTrue(self.helper.evaluate_runtime_evidence(evidence, {"signers": expected})["passed"])
        self.assertFalse(self.helper.evaluate_runtime_evidence(evidence, {"signers": expected, "baseline_runtime_required": True})["passed"])

    def test_boot_gate_requires_full_state_hash_before_any_clone_work(self) -> None:
        output = self.root / "must-not-be-created"
        args = [
            "--base-system", str(self.root / "missing-base"),
            "--candidate-system", str(self.root / "missing-candidate"),
            "--host-system", str(self.root / "missing-host"),
            "--instance", str(self.root / "missing-instance"),
            "--output", str(output),
            "--gms-bundle", str(self.root / "missing-gms"),
            "--platform-cert-sha256", "f" * 64,
        ]
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            result = self.helper.main(args)
        self.assertEqual(result, 2)
        self.assertIn("--hash-large-state is required", stderr.getvalue())
        self.assertFalse(output.exists())

    def test_offline_pair_binds_family_kernel_ramdisk_and_gms(self) -> None:
        base, candidate, host, protocol = self.validate_packages()
        result = self.helper.validate_offline_pair(base, candidate, host, self.gms_info, protocol)
        self.assertEqual(result["family"]["api_level"], 36)
        self.assertEqual(result["kernel_sha256"], base["image_hashes"]["kernel"])
        self.assertTrue(result["userdata"]["candidate_copy_forbidden"])
        self.assertEqual(result["userdata"]["policy"], "candidate-present-but-never-copied")
        self.assertEqual(result["protected_host_guest_source"], "base")

    def test_offline_pair_accepts_exact_candidate_as_host_guest(self) -> None:
        base, candidate, _, protocol = self.validate_packages()
        result = self.helper.validate_offline_pair(base, candidate, candidate, self.gms_info, protocol)
        self.assertTrue(result["protected_host_guest_match"])
        self.assertEqual(result["protected_host_guest_source"], "candidate")

    def test_offline_pair_rejects_unrelated_host_guest_tree(self) -> None:
        base, candidate, _, protocol = self.validate_packages()
        unrelated = self.make_package(
            "unrelated-host",
            system=b"unrelated-system",
            vendor=b"unrelated-vendor",
            userdata=b"unrelated-userdata",
        )
        unrelated_info = self.helper.validate_package(unrelated, "unrelated host")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "canonical base or exact candidate"):
            self.helper.validate_offline_pair(base, candidate, unrelated_info, self.gms_info, protocol)

    def test_aosp_only_package_and_upgrade_pair_accept_bound_audit(self) -> None:
        for package in (self.base, self.candidate, self.host):
            self.convert_to_aosp_only(package)
        base, candidate, host, protocol = self.validate_packages()

        self.assertEqual(base["distribution_mode"], self.helper.AOSP_ONLY_DISTRIBUTION_MODE)
        self.assertEqual(candidate["distribution_mode"], self.helper.AOSP_ONLY_DISTRIBUTION_MODE)
        self.assertTrue(candidate["aosp_audit_sha256"])
        result = self.helper.validate_offline_pair(base, candidate, host, None, protocol)

        self.assertEqual(result["distribution"]["mode"], self.helper.AOSP_ONLY_DISTRIBUTION_MODE)
        self.assertIsNone(result["gms"])
        self.assertEqual(result["protected_host_guest_source"], "base")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "forbids a Google bundle input"):
            self.helper.validate_offline_pair(base, candidate, host, self.gms_info, protocol)

    def test_aosp_only_upgrade_rejects_mixed_distribution_modes(self) -> None:
        self.convert_to_aosp_only(self.candidate)
        base = self.helper.validate_package(self.base, "base")
        candidate = self.helper.validate_package(self.candidate, "candidate")
        host = self.helper.validate_package(self.host, "host")
        protocol = self.helper.read_protocol_contract(self.protocol)

        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "one distribution mode"):
            self.helper.validate_offline_pair(base, candidate, host, None, protocol)

    def test_aosp_only_rejects_missing_audit_and_engineering_status(self) -> None:
        self.convert_to_aosp_only(self.candidate)
        audit_path = self.candidate / self.helper.AOSP_ONLY_AUDIT_REL
        audit_path.unlink()
        self.refresh_package_manifest(self.candidate)
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "audit is missing"):
            self.helper.validate_package(self.candidate, "candidate")

        self.convert_to_aosp_only(self.candidate)
        guest_path = self.candidate / self.helper.GUEST_PROVENANCE_REL
        guest = json.loads(guest_path.read_text(encoding="utf-8"))
        guest["google_bundle_status"] = "NOT_PROVIDED"
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_package_manifest(self.candidate)
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "valid prebaked Google bundle or explicit AOSP-only"):
            self.helper.validate_package(self.candidate, "candidate")

    def test_aosp_only_rejects_tampered_google_evidence_and_image_inventory(self) -> None:
        self.convert_to_aosp_only(self.candidate)
        guest_path = self.candidate / self.helper.GUEST_PROVENANCE_REL
        guest = json.loads(guest_path.read_text(encoding="utf-8"))
        guest["google_bundle_sha256"] = "0" * 64
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_package_manifest(self.candidate)
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "google_bundle_sha256 to null"):
            self.helper.validate_package(self.candidate, "candidate")

        self.convert_to_aosp_only(self.candidate)
        audit_path = self.candidate / self.helper.AOSP_ONLY_AUDIT_REL
        audit = json.loads(audit_path.read_text(encoding="utf-8"))
        audit["google_package_names"] = ["com.google.android.gms"]
        audit_path.write_text(json.dumps(audit, sort_keys=True) + "\n", encoding="utf-8")
        guest_path = self.candidate / self.helper.GUEST_PROVENANCE_REL
        guest = json.loads(guest_path.read_text(encoding="utf-8"))
        guest["distribution_audit_sha256"] = self.helper.sha256(audit_path)
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_package_manifest(self.candidate)
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "google_package_names"):
            self.helper.validate_package(self.candidate, "candidate")

        self.convert_to_aosp_only(self.candidate)
        image = self.candidate / self.helper.IMAGE_ROOT / "kernel_cmdline.txt"
        image.write_bytes(b"tampered-image")
        self.refresh_package_manifest(self.candidate)
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "guest_image_files hash"):
            self.helper.validate_package(self.candidate, "candidate")

    def test_aosp_only_cli_preflight_does_not_require_or_accept_google_bundle(self) -> None:
        for package in (self.base, self.candidate, self.host):
            self.convert_to_aosp_only(package)
        output = self.root / "aosp-preflight-report.json"
        result = self.helper.main([
            "--base-system", str(self.base),
            "--candidate-system", str(self.candidate),
            "--host-system", str(self.host),
            "--instance", str(self.root / "unused-instance"),
            "--output", str(output),
            "--root-protocol", str(self.protocol),
            "--platform-cert-sha256", "f" * 64,
            "--preflight-only",
        ])
        self.assertEqual(result, 0)
        report = json.loads(output.read_text(encoding="utf-8"))
        self.assertEqual(report["status"], "preflight_passed")
        self.assertEqual(
            report["offline"]["distribution"]["mode"],
            self.helper.AOSP_ONLY_DISTRIBUTION_MODE,
        )
        self.assertIsNone(report["offline"]["gms"])

    def test_tree_identity_digest_is_path_independent_for_separate_backup(self) -> None:
        canonical = self.root / "canonical-instance"
        backup = self.root / "apfs-backup"
        (canonical / "avd-home" / "D53.avd").mkdir(parents=True)
        (canonical / "avd-home" / "D53.avd" / "config.ini").write_text("path=/canonical\n", encoding="utf-8")
        (canonical / "user-home").mkdir()
        (canonical / "user-home" / "state.json").write_text("{\"state\":true}\n", encoding="utf-8")
        shutil.copytree(canonical, backup)
        canonical_tree = self.helper.tree_identity(canonical, include_content=True)
        backup_tree = self.helper.tree_identity(backup, include_content=True)
        self.assertNotEqual(canonical_tree["root"], backup_tree["root"])
        self.assertEqual(canonical_tree["entries_sha256"], backup_tree["entries_sha256"])

    def test_full_content_clone_receipt_matches_protected_package_receipt(self) -> None:
        clone = self.root / "package-clone"
        shutil.copytree(self.host, clone)
        protected = self.helper.tree_identity(self.host, include_content=True)
        cloned = self.helper.tree_identity(clone, include_content=True)
        self.assertEqual(protected["content_hash_mode"], "all")
        self.assertEqual(cloned["content_hash_mode"], "all")
        self.assertEqual(protected["entries_sha256"], cloned["entries_sha256"])

    def test_full_validator_receipt_covers_primary_and_auxiliary_chain_files(self) -> None:
        instance = self.root / "d53-instance"
        avd = instance / "avd-home" / "orbit_d53.avd"
        avd.mkdir(parents=True)
        file_names = (
            "userdata-qemu.img.qcow2",
            "userdata-qemu.img",
            "cache.img.qcow2",
            "cache.img",
            "encryptionkey.img.qcow2",
            "encryptionkey.img",
        )
        for name in file_names:
            (avd / name).write_bytes((name + "\n").encode("utf-8"))

        def chain(image: str, backing: str | None, image_format: str = "qcow2") -> dict:
            entry = {
                "relative_path": image,
                "format": image_format,
                "backing_filename": backing,
                "backing_filename_is_absolute": False,
                "backing_path": str(avd / backing) if backing else None,
                "backing_relative_path": backing,
                "backing_external": False,
                "backing_format": image_format if backing else None,
            }
            rows = [entry]
            if backing:
                rows.append({
                    "relative_path": backing,
                    "format": image_format,
                    "backing_filename": None,
                    "backing_filename_is_absolute": False,
                    "backing_path": None,
                    "backing_relative_path": None,
                    "backing_external": False,
                    "backing_format": None,
                })
            return {"relative_image": image, "chain": rows}

        primary = {
            "avd": str(avd),
            "images": [
                {
                    **chain("userdata-qemu.img.qcow2", "userdata-qemu.img"),
                    "image": str(avd / "userdata-qemu.img.qcow2"),
                }
            ],
        }
        auxiliary = {
            "avd": str(avd),
            "categories": {
                "cache": [{
                    "images": [
                        {
                            **chain("cache.img.qcow2", "cache.img"),
                            "image": str(avd / "cache.img.qcow2"),
                        }
                    ]
                }],
                "encryption": [{
                    "images": [
                        {
                            **chain("encryptionkey.img.qcow2", "encryptionkey.img"),
                            "image": str(avd / "encryptionkey.img.qcow2"),
                        }
                    ]
                }],
            },
            "images": [],
        }
        # The production receipt stores category values as lists of normalized
        # image objects, not wrapper receipts.  Match that shape explicitly.
        auxiliary["categories"] = {
            "cache": [{
                "relative_image": "cache.img.qcow2",
                "chain": auxiliary["categories"]["cache"][0]["images"][0]["chain"],
            }],
            "encryption": [{
                "relative_image": "encryptionkey.img.qcow2",
                "chain": auxiliary["categories"]["encryption"][0]["images"][0]["chain"],
            }],
        }
        receipt = self.helper.complete_backing_file_receipts(instance, primary, auxiliary)

        self.assertEqual(
            {row["relative_path"] for row in receipt["files"]},
            set(file_names),
        )
        self.assertEqual(
            {row["relative_path"] for row in receipt["primary_files"]},
            {"userdata-qemu.img.qcow2", "userdata-qemu.img"},
        )
        self.assertEqual(
            {row["role"] for row in receipt["auxiliary_files"]},
            {"auxiliary_cache", "auxiliary_encryption"},
        )
        for row in receipt["files"]:
            self.assertEqual(row["sha256"], self.helper.sha256(avd / row["relative_path"]))
            self.assertIn("chain_image", row)
            self.assertIn("backing_relative_path", row)
        self.assertEqual(receipt["content_hash_mode"], "all")
        self.assertRegex(receipt["file_set_sha256"], r"^[0-9a-f]{64}$")

        # This is the complete JSON shape handed to native adoption.  Parsing
        # the serialized object catches accidental non-JSON receipt values and
        # verifies the legacy field still carries the exact flattened set.
        report = {
            "schema": self.helper.SCHEMA,
            "status": "passed",
            "source_userdata_receipt_before": receipt,
            "source_backing_chain_before": primary,
            "source_auxiliary_backing_chain_before": auxiliary,
        }
        reparsed = json.loads(json.dumps(report, sort_keys=True))
        self.assertEqual(
            {row["relative_path"] for row in reparsed["source_userdata_receipt_before"]["files"]},
            {
                path
                for image in primary["images"] + [
                    image
                    for category in auxiliary["categories"].values()
                    for image in category
                ]
                for entry in image["chain"]
                for path in [entry["relative_path"]]
            },
        )

    def test_kernel_change_is_rejected_before_clone(self) -> None:
        (self.candidate / self.helper.IMAGE_REL["kernel"]).write_bytes(b"changed-kernel")
        # Rebuild the candidate guest provenance and inventory after the mutation.
        guest_path = self.candidate / self.helper.GUEST_PROVENANCE_REL
        guest = json.loads(guest_path.read_text())
        guest["images"]["kernel"]["sha256"] = self.helper.sha256(self.candidate / self.helper.IMAGE_REL["kernel"])
        guest_path.write_text(json.dumps(guest, sort_keys=True) + "\n")
        manifest_path = self.candidate / "system.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["guest_source_provenance"]["sha256"] = self.helper.sha256(guest_path)
        manifest["files"] = self.helper.inventory(self.candidate)
        manifest_path.write_text(json.dumps(manifest, sort_keys=True) + "\n")
        base, candidate, host, protocol = self.validate_packages()
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "protected kernel"):
            self.helper.validate_offline_pair(base, candidate, host, self.gms_info, protocol)

    def test_stage_skips_candidate_userdata_and_replaces_guest_images(self) -> None:
        base, candidate, host, protocol = self.validate_packages()
        staged = self.root / "staged"
        shutil.copytree(self.host, staged)
        # Exercise the pure replacement operation with a synthetic copy.  The
        # real CLI reaches this function only after cp -cR APFS clones pass.
        original_system = (staged / self.helper.IMAGE_REL["system"]).read_bytes()
        receipt = self.helper.stage_candidate_guest(self.host, self.candidate, staged, base, candidate)
        self.assertEqual((staged / self.helper.IMAGE_REL["system"]).read_bytes(), b"candidate-system")
        self.assertNotEqual((staged / self.helper.IMAGE_REL["system"]).read_bytes(), original_system)
        self.assertEqual((staged / self.helper.IMAGE_REL["userdata"]).read_bytes(), b"base-userdata")
        self.assertEqual(receipt["skipped_candidate_paths"], [self.helper.IMAGE_REL["userdata"]])
        self.assertTrue(receipt["candidate_userdata_copy_forbidden"])

    def test_fresh_boot_receipt_is_bound_to_exact_candidate_manifest(self) -> None:
        base, candidate, host, protocol = self.validate_packages()
        proof = self.root / "fresh.json"
        proof.write_text(json.dumps(self.make_full_guest_proof(candidate)) + "\n")
        result = self.helper.validate_fresh_boot_proof(proof, candidate)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["schema"], self.helper.FULL_GUEST_PROOF_SCHEMA)
        proof.write_text(json.dumps({
            **self.make_full_guest_proof(candidate),
            "managed_package": {
                "package": str(self.candidate),
                "manifest_sha256": candidate["manifest_sha256"],
                "installed": True,
            },
        }) + "\n")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "installed=false"):
            self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_interrupted_boot_only_proof_is_rejected(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        proof = self.root / "full-guest.json"
        document = self.make_full_guest_proof(candidate)
        document.pop("soak")
        proof.write_text(json.dumps(document) + "\n")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "no soak receipt"):
            self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_fresh_boot_proof_rejects_requested_900_elapsed_150(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        proof = self.root / "short-soak.json"
        proof.write_text(json.dumps(self.make_full_guest_proof(candidate, elapsed_seconds=150.0)) + "\n")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "elapsed_seconds"):
            self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_full_guest_900_second_completed_proof_is_accepted(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        proof = self.root / "complete-soak.json"
        proof.write_text(json.dumps(self.make_full_guest_proof(candidate)) + "\n")
        result = self.helper.validate_fresh_boot_proof(proof, candidate)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["shape"], "full-guest-shutdown-regression")
        self.assertGreaterEqual(result["soak"]["elapsed_seconds"], 900.0)
        self.assertGreater(result["soak"]["nonzero_rgb_frames"], 0)

    def test_native_lifecycle_900_second_final_receipt_is_accepted(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        proof = self.root / "native-lifecycle.json"
        proof.write_text(json.dumps(self.make_native_lifecycle_proof(candidate)) + "\n")
        result = self.helper.validate_fresh_boot_proof(proof, candidate)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["shape"], self.helper.NATIVE_LIFECYCLE_PROOF_SHAPE)
        self.assertEqual(result["managed_package"]["canonical_unchanged"], True)
        self.assertEqual(result["cleanup"]["runtime_exit_status"], 0)

    def test_native_lifecycle_iosurface_final_receipt_is_accepted(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        document = self.make_native_lifecycle_proof(candidate)
        document["claims"].pop("display_mmap_verified")
        document["claims"]["display_iosurface_verified"] = True
        document["configuration"]["transport"] = "iosurface"
        document["display"].update({
            "transport": "iosurface",
            "uses_shared_memory": False,
            "uses_iosurface": True,
        })
        document["workload"].update({
            "transport": "native DisplayBridge IOSurface",
            "pixel_probe": {
                "mode": "bounded IOSurface diagnostic readback",
                "sample_limit": 3,
                "sample_count": 3,
                "nonzero_sample_count": 3,
                "samples": [
                    {"sequence": 2001, "nonzero_bytes": 12},
                    {"sequence": 2002, "nonzero_bytes": 18},
                    {"sequence": 2003, "nonzero_bytes": 16},
                ],
            },
        })
        proof = self.root / "native-lifecycle-iosurface.json"
        proof.write_text(json.dumps(document) + "\n")
        result = self.helper.validate_fresh_boot_proof(proof, candidate)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["shape"], self.helper.NATIVE_LIFECYCLE_PROOF_SHAPE)

    def test_native_lifecycle_progress_report_is_rejected_until_final_complete(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        proof = self.root / "native-progress.json"
        document = self.make_native_lifecycle_proof(candidate)
        document["status"] = "starting"
        document["stage"] = "home_settings_workload"
        proof.write_text(json.dumps(document) + "\n")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "final passed/complete"):
            self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_native_lifecycle_requires_actual_900_second_workload(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        proof = self.root / "native-short-workload.json"
        document = self.make_native_lifecycle_proof(candidate, workload_seconds=899.9)
        proof.write_text(json.dumps(document) + "\n")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "actual workload"):
            self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_native_lifecycle_binds_manifest_engine_and_image_inventory(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        for field in ("engine_sha256", "image_sha256"):
            document = self.make_native_lifecycle_proof(candidate)
            target = document["managed_system"] if field == "engine_sha256" else document["canonical_before"]
            target[field] = "0" * 64
            proof = self.root / f"native-mismatch-{field}.json"
            proof.write_text(json.dumps(document) + "\n")
            with self.subTest(field=field):
                with self.assertRaisesRegex(self.helper.UpgradeValidationError, "candidate package"):
                    self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_native_lifecycle_rejects_canonical_change_hardware_or_frame_failure(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        mutations = (
            ("canonical", lambda document: document["canonical_after"].update({"image_sha256": "0" * 64}), "candidate package"),
            ("hardware", lambda document: document["renderer_proof"].update({"software_markers": ["swiftshader"]}), "software renderer"),
            ("mmap", lambda document: document["display"].update({"transport": "pipe"}), "MMAP"),
            ("frames", lambda document: document["workload"]["frame_arrival"].update({"sequence_delta": 0}), "sequence"),
        )
        for name, mutate, message in mutations:
            document = self.make_native_lifecycle_proof(candidate)
            mutate(document)
            proof = self.root / f"native-reject-{name}.json"
            proof.write_text(json.dumps(document) + "\n")
            with self.subTest(name=name):
                with self.assertRaisesRegex(self.helper.UpgradeValidationError, message):
                    self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_native_lifecycle_requires_clean_exit_no_engine_crash_and_netsim_cleanup(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        mutations = (
            ("exit", lambda document: document["cleanup"].update({"runtime_exit_status": 1}), "exit status"),
            ("engine-crash", lambda document: document["diagnostics_after_stop"].update({"new_engine_reports": ["qemu.ips"]}), "diagnostics"),
            ("netsim", lambda document: document["cleanup"]["netsim_cleanup"].update({"process_gone": False}), "netsim cleanup"),
        )
        for name, mutate, message in mutations:
            document = self.make_native_lifecycle_proof(candidate)
            mutate(document)
            proof = self.root / f"native-cleanup-reject-{name}.json"
            proof.write_text(json.dumps(document) + "\n")
            with self.subTest(name=name):
                with self.assertRaisesRegex(self.helper.UpgradeValidationError, message):
                    self.helper.validate_fresh_boot_proof(proof, candidate)

    def test_native_companion_binds_source_candidate_and_asserts_store_home_root(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        proof = self.root / "native-companion.json"
        proof.write_text(json.dumps(self.make_native_companion_receipt(candidate)) + "\n")
        result = self.helper.validate_fresh_boot_companion_receipt(proof, candidate)
        self.assertTrue(result["companion_store_home_root_asserted"])
        self.assertEqual(result["candidate_source_bound"]["manifest_sha256"], candidate["manifest_sha256"])

    def test_native_companion_rejects_source_qemu_mismatch_but_allows_raw_clone_hash_difference(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        document = self.make_native_companion_receipt(candidate)
        document["source"]["qemu_sha256"] = "0" * 64
        proof = self.root / "native-companion-qemu-mismatch.json"
        proof.write_text(json.dumps(document) + "\n")
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "source QEMU"):
            self.helper.validate_fresh_boot_companion_receipt(proof, candidate)

        accepted = self.make_native_companion_receipt(candidate)
        accepted["managed_package"]["qemu_sha256"] = "e" * 64
        accepted_path = self.root / "native-companion-raw-clone-hash.json"
        accepted_path.write_text(json.dumps(accepted) + "\n")
        self.assertTrue(self.helper.validate_fresh_boot_companion_receipt(accepted_path, candidate)["status"] == "passed")

    def test_companion_receipt_is_rejected_for_original_fullguest_primary_path(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        primary = self.root / "full-primary.json"
        companion = self.root / "full-companion.json"
        primary.write_text(json.dumps(self.make_full_guest_proof(candidate)) + "\n")
        companion.write_text(json.dumps(self.make_native_companion_receipt(candidate)) + "\n")
        self.assertEqual(self.helper.validate_fresh_boot_proof(primary, candidate)["shape"], "full-guest-shutdown-regression")
        # The CLI enforces the native-only companion relationship.  Calling the
        # companion validator directly still validates the raw receipt itself.
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            result = self.helper.main([
                "--base-system", str(self.base),
                "--candidate-system", str(self.candidate),
                "--host-system", str(self.host),
                "--instance", str(self.root / "instance"),
                "--output", str(self.root / "preflight-output"),
                "--gms-bundle", str(self.gms),
                "--fresh-boot-proof", str(primary),
                "--fresh-boot-companion-receipt", str(companion),
                "--platform-cert-sha256", "f" * 64,
                "--preflight-only",
            ])
        self.assertEqual(result, 2)
        self.assertIn("native lifecycle", stderr.getvalue())

    def test_native_primary_and_companion_are_accepted_by_cli_preflight(self) -> None:
        _, candidate, _, _ = self.validate_packages()
        primary = self.root / "native-primary.json"
        companion = self.root / "native-companion-cli.json"
        primary.write_text(json.dumps(self.make_native_lifecycle_proof(candidate)) + "\n")
        companion.write_text(json.dumps(self.make_native_companion_receipt(candidate)) + "\n")
        output = self.root / "native-preflight-report.json"
        result = self.helper.main([
            "--base-system", str(self.base),
            "--candidate-system", str(self.candidate),
            "--host-system", str(self.host),
            "--instance", str(self.root / "unused-instance"),
            "--output", str(output),
            "--gms-bundle", str(self.gms),
            "--fresh-boot-proof", str(primary),
            "--fresh-boot-companion-receipt", str(companion),
            "--root-protocol", str(self.protocol),
            "--platform-cert-sha256", "f" * 64,
            "--preflight-only",
        ])
        self.assertEqual(result, 0)
        report = json.loads(output.read_text(encoding="utf-8"))
        self.assertEqual(report["status"], "preflight_passed")
        self.assertEqual(
            report["offline"]["fresh_boot_proof"]["shape"],
            self.helper.NATIVE_LIFECYCLE_PROOF_SHAPE,
        )
        self.assertTrue(report["offline"]["fresh_boot_companion_receipt"]["companion_store_home_root_asserted"])

    def test_userdata_qcow_chain_accepts_relative_qcow2_backing(self) -> None:
        avd = self.root / "avd"
        avd.mkdir()
        overlay = avd / "userdata-qemu.img.qcow2"
        backing = avd / "userdata-qemu.img"
        overlay.write_bytes(b"overlay")
        backing.write_bytes(b"base")
        raw = [
            {
                "filename": str(overlay),
                "format": "qcow2",
                "backing-filename": "userdata-qemu.img",
                "full-backing-filename": str(backing),
                "backing-filename-format": "qcow2",
            },
            {"filename": str(backing), "format": "qcow2"},
        ]
        result = self.helper.normalize_backing_chain(raw, overlay, avd)
        self.assertEqual(result["chain_length"], 2)
        self.assertFalse(result["chain"][0]["backing_filename_is_absolute"])
        self.assertEqual(result["chain"][0]["backing_format"], "qcow2")
        self.assertEqual(overlay.read_bytes(), b"overlay")
        self.assertEqual(backing.read_bytes(), b"base")

    def test_userdata_qcow_chain_rejects_external_backing(self) -> None:
        avd = self.root / "avd"
        external = self.root / "external"
        avd.mkdir()
        external.mkdir()
        overlay = avd / "userdata-qemu.img.qcow2"
        backing = external / "userdata-qemu.img"
        overlay.write_bytes(b"overlay")
        backing.write_bytes(b"base")
        raw = [{
            "filename": str(overlay),
            "format": "qcow2",
            "backing-filename": str(backing),
            "full-backing-filename": str(backing),
            "backing-filename-format": "qcow2",
        }]
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "external"):
            self.helper.normalize_backing_chain(raw, overlay, avd)

    def test_runtime_gate_requires_all_core_signers(self) -> None:
        expected = {package: "f" * 64 for package in self.helper.CORE_PACKAGES}
        evidence = {
            "boot_completed": "1",
            "boot_id_valid": True,
            "id": "uid=0(root) gid=0(root) context=u:r:su:s0",
            "root_status": {"daemon": "meomeorootd"},
            "root_process": {"present": True},
            "selinux": "Enforcing",
            "home": {"paths": "package:/system/priv-app/Home.apk", "resolved": "dev.meomeoplayer.home/.MainActivity"},
            "root_ui": {"paths": "package:/system/priv-app/Root.apk"},
            "store": {"paths": "package:/product/priv-app/Store.apk"},
            "signers": expected.copy(),
            "source_userdata_not_copied": True,
        }
        self.assertTrue(self.helper.evaluate_runtime_evidence(evidence, {"signers": expected})["passed"])
        evidence["signers"]["dev.meomeoplayer.root"] = "0" * 64
        self.assertFalse(self.helper.evaluate_runtime_evidence(evidence, {"signers": expected})["passed"])

    def test_private_ports_reject_duplicates(self) -> None:
        with self.assertRaisesRegex(self.helper.UpgradeValidationError, "distinct"):
            self.helper.assert_private_ports((5554, 5554, 5038))

    def test_rebase_format_flag_follows_qemu_img_usage(self) -> None:
        self.assertEqual(
            self.helper.choose_rebase_format_flag(
                "Usage: qemu-img rebase [-b backing_file [-F backing_fmt]] filename\n"
            ),
            "-F",
        )
        self.assertEqual(
            self.helper.choose_rebase_format_flag(
                "Usage: qemu-img rebase [-b BACKING_FILE [-B BACKING_FMT]] filename\n"
                "  --backing-format BACKING_FMT\n"
            ),
            "--backing-format",
        )


if __name__ == "__main__":
    unittest.main()
