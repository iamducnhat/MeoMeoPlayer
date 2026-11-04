#!/usr/bin/env python3
"""Pure validation tests for the package-derivation helper.

These tests intentionally stop before APFS cloning, code signing, QEMU, ADB,
or gRPC.  The real package lifecycle remains an explicit macOS validation
command after the remote guest export has been independently verified.
"""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "full-guest-shutdown-regression.py"


def load_helper():
    spec = importlib.util.spec_from_file_location("full_guest_shutdown_regression_test", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class FullGuestShutdownRegressionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.helper = load_helper()

    def make_source(self) -> Path:
        root = Path(self.temp.name) / "source.meomeosystem"
        for relative, payload in {
            "_codesign/entitlements.xml": b"<plist/>\n",
            "emulator/emulator": b"engine",
            "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless": b"qemu",
            "emulator/lib64/libgfxstream_backend.dylib": b"angle-backend",
            "emulator/lib64/meomeo-angle-metal.json": b'{"backend":"angle-metal"}\n',
            "provenance/guest/managed-guest-provenance.json": json.dumps({
                "schema": "meomeoplayer.managed-android-guest-provenance.v1",
                "root_service": "meomeorootd",
                "root_client": "su",
                "google_bundle_status": "PREBAKED_IN_GUEST",
                "google_bundle_sha256": "a" * 64,
                "play_store": False,
                "play_integrity": False,
            }).encode() + b"\n",
            "provenance/host/managed-host-provenance.json": json.dumps({
                "schema": "meomeoplayer.managed-android-host-provenance.v1",
                "derived_host_layer": {"release_id": "synthetic-angle2"},
            }).encode() + b"\n",
        }.items():
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(payload)
        (root / "provenance/host/angle-metal-delta-provenance.json").write_text(
            json.dumps({
                "schema": "meomeoplayer.angle-metal-host-delta-provenance.v1",
                "backend_delta": {
                    "derived_sha256": self.helper.sha256(root / "emulator/lib64/libgfxstream_backend.dylib"),
                },
                "angle_metal_marker": {
                    "sha256": self.helper.sha256(root / "emulator/lib64/meomeo-angle-metal.json"),
                },
            }) + "\n",
            encoding="utf-8",
        )
        guest_path = root / "provenance/guest/managed-guest-provenance.json"
        host_path = root / "provenance/host/managed-host-provenance.json"
        manifest = {
            "schema": "meomeoplayer.managed-android-system.v1",
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "release_id": "synthetic-angle2",
            "files": self.helper.inventory(root),
            "guest_source_provenance": {
                "path": "provenance/guest/managed-guest-provenance.json",
                "sha256": self.helper.sha256(guest_path),
            },
            "host_source_provenance": {
                "path": "provenance/host/managed-host-provenance.json",
                "sha256": self.helper.sha256(host_path),
            },
        }
        (root / "system.json").write_text(json.dumps(manifest) + "\n", encoding="utf-8")
        return root

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-native-package-test-")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_source_validation_binds_guest_and_angle_gates(self) -> None:
        source = self.make_source()
        metadata = self.helper.validate_source_package(source)
        self.assertTrue(metadata["angle_provenance_present"])
        self.assertEqual(metadata["guest_gates"]["root_service"], "meomeorootd")
        self.assertEqual(metadata["guest_gates"]["google_bundle_status"], "PREBAKED_IN_GUEST")
        self.assertGreater(metadata["file_count"], 0)

    def test_source_inventory_mismatch_is_rejected_before_clone(self) -> None:
        source = self.make_source()
        (source / "emulator/emulator").write_bytes(b"mutated")
        with self.assertRaisesRegex(RuntimeError, "inventory"):
            self.helper.validate_source_package(source)

    def make_native_fix_provenance(
        self,
        schema: str = "meomeoplayer.android-engine.netsim-callback-fix.v1",
    ) -> tuple[Path, Path]:
        artifact = Path(self.temp.name) / "qemu-system-aarch64-headless"
        artifact.write_bytes(b"new-netsim-callback-fix")
        provenance = Path(self.temp.name) / "netsim-callback-fix-provenance.json"
        provenance.write_text(
            json.dumps({
                "schema": schema,
                "recorded_at_utc": "2026-10-17T00:00:00Z",
                "scope": {
                    "artifact_only": True,
                    "production_artifact_installed": False,
                    "production_runtime_started": False,
                    "guest_images_modified": False,
                    "guest_userdata_modified": False,
                },
                "artifact": {
                    "path": str(artifact),
                    "bytes": artifact.stat().st_size,
                    "sha256": self.helper.sha256(artifact),
                },
            }) + "\n",
            encoding="utf-8",
        )
        return provenance, artifact

    def test_native_fix_provenance_binds_exact_artifact(self) -> None:
        provenance, artifact = self.make_native_fix_provenance()
        result = self.helper.validate_native_fix_provenance(provenance, artifact)
        self.assertEqual(result["schema"], "meomeoplayer.android-engine.netsim-callback-fix.v1")
        self.assertEqual(result["artifact_sha256"], self.helper.sha256(artifact))
        self.assertEqual(result["artifact_bytes"], artifact.stat().st_size)
        self.assertEqual(result["validation_status"], "passed")

    def test_native_fix_provenance_accepts_v2_record(self) -> None:
        provenance, artifact = self.make_native_fix_provenance(
            "meomeoplayer.android-engine.netsim-callback-fix.v2"
        )
        result = self.helper.validate_native_fix_provenance(provenance, artifact)
        self.assertEqual(result["schema"], "meomeoplayer.android-engine.netsim-callback-fix.v2")
        self.assertEqual(result["artifact_sha256"], self.helper.sha256(artifact))
        self.assertEqual(result["artifact_bytes"], artifact.stat().st_size)
        self.assertEqual(result["validation_status"], "passed")

    def test_native_fix_provenance_accepts_v2_repo_relative_artifact_path(self) -> None:
        provenance, artifact = self.make_native_fix_provenance(
            "meomeoplayer.android-engine.netsim-callback-fix.v2"
        )
        metadata_dir = Path(self.temp.name) / "metadata"
        metadata_dir.mkdir()
        relocated_provenance = metadata_dir / provenance.name
        relocated_provenance.write_text(provenance.read_text(encoding="utf-8"), encoding="utf-8")
        record = json.loads(relocated_provenance.read_text(encoding="utf-8"))
        record["artifact"]["path"] = "relative-qemu"
        relocated_provenance.write_text(json.dumps(record) + "\n", encoding="utf-8")
        with mock.patch.object(self.helper, "ROOT", Path(self.temp.name)):
            artifact.rename(Path(self.temp.name) / "relative-qemu")
            result = self.helper.validate_native_fix_provenance(
                relocated_provenance,
                Path(self.temp.name) / "relative-qemu",
            )
        self.assertEqual(result["schema"], "meomeoplayer.android-engine.netsim-callback-fix.v2")
        self.assertEqual(result["validation_status"], "passed")

    def test_native_fix_provenance_rejects_mismatched_artifact(self) -> None:
        provenance, artifact = self.make_native_fix_provenance()
        other = Path(self.temp.name) / "other-qemu"
        other.write_bytes(b"different-artifact")
        with self.assertRaisesRegex(RuntimeError, "artifact path does not match"):
            self.helper.validate_native_fix_provenance(provenance, other)

    def test_native_fix_provenance_rejects_legacy_record(self) -> None:
        provenance, artifact = self.make_native_fix_provenance()
        record = json.loads(provenance.read_text(encoding="utf-8"))
        record["schema"] = "meomeoplayer.android-engine-native-shutdown-fix.v1"
        provenance.write_text(json.dumps(record) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(RuntimeError, "schema"):
            self.helper.validate_native_fix_provenance(provenance, artifact)

    def test_clone_destination_symlink_is_rejected(self) -> None:
        source = self.make_source()
        destination = Path(self.temp.name) / "destination"
        destination_target = Path(self.temp.name) / "destination-target"
        destination_target.mkdir()
        destination.symlink_to(destination_target, target_is_directory=True)
        with self.assertRaisesRegex(RuntimeError, "symlink"):
            self.helper.clone_package_to(source, destination)

    def test_prepare_only_requires_explicit_output_path(self) -> None:
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--prepare-only"],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("requires --output-system", result.stderr)

    def test_private_ports_must_be_distinct(self) -> None:
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--prepare-only", "--output-system", "/tmp/meomeo-test-output",
             "--console", "5100", "--grpc", "5100"],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("distinct private ports", result.stderr)

    def test_play_store_gate_accepts_managed_apk_path(self) -> None:
        self.assertTrue(
            self.helper.play_store_evidence_valid(
                0,
                "package:/product/priv-app/MeoMeoPlayStore/MeoMeoPlayStore.apk\n",
            )
        )

    def test_play_store_gate_accepts_standard_apk_path(self) -> None:
        self.assertTrue(
            self.helper.play_store_evidence_valid(
                0,
                "package:/product/priv-app/com.android.vending/com.android.vending.apk\n",
            )
        )

    def test_play_store_gate_rejects_missing_or_unrelated_package(self) -> None:
        self.assertFalse(self.helper.play_store_evidence_valid(1, "package:/product/priv-app/MeoMeoPlayStore/MeoMeoPlayStore.apk\n"))
        self.assertFalse(self.helper.play_store_evidence_valid(0, "package:/product/priv-app/OtherStore/OtherStore.apk\n"))
        self.assertFalse(self.helper.play_store_evidence_valid(0, "package:/product/priv-app/com.android.vending/OtherStore.apk\n"))

    def test_diagnostic_classifier_separates_engine_and_host_system_reports(self) -> None:
        self.assertTrue(
            self.helper.diagnostic_report_is_engine_related(
                "/tmp/qemu-system-aarch64-headless-2026-10-17.ips"
            )
        )
        self.assertFalse(
            self.helper.diagnostic_report_is_engine_related(
                "/tmp/com.apple.Virtualization.EventTap-2026-10-17.ips"
            )
        )

    def make_avd_template(self) -> Path:
        avd = Path(self.temp.name) / "source-avd"
        avd.mkdir()
        (avd / "config.ini").write_text(
            "\n".join([
                "AvdId=orbit_source",
                "avd.name=orbit_source",
                "avd.id=orbit_source",
                "avd.ini.displayname=Source template",
                "image.sysdir.1=system-images/android-35/google_apis/arm64-v8a/",
                "disk.dataPartition.size=16G",
                "target=android-35",
            ]) + "\n",
            encoding="utf-8",
        )
        (avd / "hardware-qemu.ini").write_text(
            "\n".join([
                "kernel.path=/old/source/system-images/kernel-ranchu",
                "disk.ramdisk.path=/old/source/system-images/ramdisk.img",
                "disk.systemPartition.initPath=/old/source/system.img",
                "disk.vendorPartition.initPath=/old/source/vendor.img",
                "disk.dataPartition.path=/old/source/userdata-qemu.img",
                "disk.cachePartition.path=/old/source/cache.img",
                "disk.encryptionKeyPartition.path=/old/source/encryptionkey.img",
                "android.sdk.root=/old/source-sdk",
                "android.avd.home=/old/source-avd-home",
                "userdata.useQcow2=true",
            ]) + "\n",
            encoding="utf-8",
        )
        # These files model the state that a normal AVD clone would carry.
        # Fresh preparation must leave all of them behind.
        for relative, payload in {
            "userdata-qemu.img": b"source-userdata",
            "userdata-qemu.img.qcow2": b"source-overlay",
            "cache.img": b"source-cache",
            "encryptionkey.img": b"source-key",
            "hardware-qemu.ini.lock": b"lock",
        }.items():
            (avd / relative).write_bytes(payload)
        (avd / "snapshots").mkdir()
        (avd / "snapshots/obsolete.snapshot").write_bytes(b"snapshot")
        return avd

    def make_candidate_image_package(self) -> Path:
        package = Path(self.temp.name) / "candidate-system"
        image_root = package / "system-images/android-36/meomeo/arm64-v8a"
        image_root.mkdir(parents=True)
        for name in ("userdata.img", "kernel-ranchu", "ramdisk.img", "system.img", "vendor.img"):
            (image_root / name).write_bytes(name.encode("ascii"))
        return package

    def test_fresh_avd_copies_only_templates_and_rewrites_all_paths(self) -> None:
        source = self.make_avd_template()
        package = self.make_candidate_image_package()
        destination = Path(self.temp.name) / "fresh-home" / "meomeo_fresh.avd"
        avd_home = destination.parent
        template_before = self.helper.avd_template_snapshot(source)
        source_userdata_before = (source / "userdata-qemu.img").read_bytes()

        details = self.helper.prepare_fresh_avd(
            source,
            destination,
            avd_name="meomeo_fresh",
            avd_home=avd_home,
            package=package,
            display_name="Fresh test AVD",
        )

        self.assertEqual(details["copied_files"], ["config.ini", "hardware-qemu.ini"])
        self.assertFalse(details["userdata_copied"])
        self.assertFalse(details["snapshots_copied"])
        self.assertFalse(details["locks_copied"])
        self.assertEqual(details["data_partition_size"], "8g")
        self.assertEqual(
            sorted(path.relative_to(destination).as_posix() for path in destination.rglob("*") if path.is_file()),
            ["config.ini", "hardware-qemu.ini"],
        )
        self.assertEqual(template_before, self.helper.avd_template_snapshot(source))
        self.assertEqual(source_userdata_before, (source / "userdata-qemu.img").read_bytes())
        self.assertFalse((destination / "userdata-qemu.img").exists())
        self.assertFalse((destination / "userdata-qemu.img.qcow2").exists())
        self.assertFalse((destination / "snapshots").exists())

        config_text = "\n".join((destination / relative).read_text(encoding="utf-8") for relative in self.helper.AVD_TEMPLATE_FILES)
        self.assertNotIn(str(source), config_text)
        self.assertIn(str(destination), config_text)
        self.assertIn(str(package), config_text)
        self.assertIn(
            "image.sysdir.1=system-images/android-36/meomeo/arm64-v8a/",
            (destination / "config.ini").read_text(encoding="utf-8"),
        )
        self.assertIn("disk.dataPartition.size=8g", config_text)
        self.assertEqual(details["candidate_userdata_seed"], str(package / "system-images/android-36/meomeo/arm64-v8a/userdata.img"))

    def test_clone_gate_rejects_live_source_even_before_disk_inspection(self) -> None:
        source = Path(self.temp.name) / "source-avd"
        source.mkdir()
        with mock.patch.object(
            self.helper,
            "_live_avd_processes",
            return_value=["999 emulator -avd source-avd -no-window"],
        ):
            with self.assertRaisesRegex(RuntimeError, "source AVD is live"):
                self.helper.validate_clone_avd_source(source, Path(self.temp.name) / "qemu-img")

    def test_clone_gate_rejects_qcow2_backing_outside_source(self) -> None:
        source = Path(self.temp.name) / "source-avd"
        source.mkdir()
        qcow = source / "userdata-qemu.img.qcow2"
        qcow.write_bytes(b"synthetic qcow2")
        outside = Path(self.temp.name) / "outside.img"
        outside.write_bytes(b"outside")
        fake_qemu_img = Path(self.temp.name) / "qemu-img"
        fake_qemu_img.write_text(
            "#!/usr/bin/env python3\n"
            "import json\n"
            f"print(json.dumps([{{'filename': {str(outside)!r}, 'format': 'qcow2'}}]))\n",
            encoding="utf-8",
        )
        fake_qemu_img.chmod(fake_qemu_img.stat().st_mode | 0o111)
        with mock.patch.object(self.helper, "_live_avd_processes", return_value=[]):
            with self.assertRaisesRegex(RuntimeError, "escapes the source AVD"):
                self.helper.validate_clone_avd_source(source, fake_qemu_img)


if __name__ == "__main__":
    unittest.main()
