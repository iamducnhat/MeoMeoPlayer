#!/usr/bin/env python3
"""Focused tests for the managed-system package boundary.

These tests use tiny synthetic inputs. They exercise provenance and file-tree
handling only; they never boot a guest, install an APK, or assert Play Store
or Play Integrity behavior.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile
import xml.etree.ElementTree as ET


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "package-meomeo-system.py"
ANDROID_XMLNS = "http://schemas.android.com/apk/res/android"


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class ManagedSystemPackagingTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-managed-system-test-")
        self.root = Path(self.temp.name)
        self.host = self.root / "host-archive"
        self.host.mkdir(mode=0o700)
        emulator = self.host / "emulator"
        emulator.mkdir(mode=0o755)
        engine = emulator / "emulator"
        engine.write_bytes(b"\xcf\xfa\xed\xfe" + b"synthetic-macho")
        engine.chmod(0o755)
        (emulator / "libhelper").write_bytes(b"helper")
        os.symlink("libhelper", emulator / "libalias")

        self.host_source = self.root / "host-source-provenance.json"
        self.host_source.write_text(
            json.dumps({
                "schema": "meomeoplayer.android-engine-source-provenance.v1",
                "product": "MeoMeoPlayer",
                "component": "aosp-android-emulator-host-engine",
            }) + "\n",
            encoding="utf-8",
        )
        self.host_pinned = self.root / "host-pinned-manifest.xml"
        self.host_pinned.write_text("<manifest revision=\"pinned\"/>\n", encoding="utf-8")
        self.host_zip = self.root / "host-engine.zip"
        with zipfile.ZipFile(self.host_zip, "w") as archive:
            archive.writestr("emulator/emulator", b"synthetic archive")
        self.host_build = self.root / "host-build-provenance.json"
        self.host_build.write_text(
            json.dumps({
                "schema": "meomeoplayer.android-engine-build-provenance.v1",
                "product": "MeoMeoPlayer",
                "component": "aosp-android-emulator-host-engine",
                "source_provenance": {"path": str(self.host_source), "sha256": digest(self.host_source)},
                "pinned_manifest": {"path": str(self.host_pinned), "sha256": digest(self.host_pinned)},
                "artifact": {"path": str(self.host_zip), "sha256": digest(self.host_zip), "bytes": self.host_zip.stat().st_size},
            }) + "\n",
            encoding="utf-8",
        )
        self.receipt = self.root / "android-engine-receipt.json"
        self.receipt.write_text(
            json.dumps({
                "schema": "meomeoplayer.android-engine-receipt.v1",
                "product": "MeoMeoPlayer",
                "component": "aosp-android-emulator-host-engine",
                "archive_root": str(self.host),
                "engine_path": str(engine),
                "engine_relative_path": "emulator/emulator",
                "engine_sha256": digest(engine),
                "zip_sha256": digest(self.host_zip),
                "archive_sha256": digest(self.host_zip),
                "source_provenance_path": str(self.host_source),
                "source_provenance_sha256": digest(self.host_source),
                "pinned_manifest_path": str(self.host_pinned),
                "pinned_manifest_sha256": digest(self.host_pinned),
                "build_provenance_path": str(self.host_build),
                "build_provenance_schema": "meomeoplayer.android-engine-build-provenance.v1",
                "target": "darwin_aarch64",
                "configuration": "release",
                "sdk_binary_copy": False,
                "custom_guest_built": False,
                "game_compatibility": False,
                "play_store": False,
                "play_integrity": False,
            }) + "\n",
            encoding="utf-8",
        )

        self.product = self.root / "product-out"
        self.product.mkdir()
        for name, data in {
            "kernel-ranchu": b"kernel",
            "ramdisk-qemu.img": b"ramdisk composite",
            "system-qemu.img": b"system composite",
            "vendor-qemu.img": b"vendor composite",
            "userdata.img": b"userdata",
            "VerifiedBootParams.textproto": b"verified boot params",
            "advancedFeatures.ini": b"[features]\n",
            "encryptionkey.img": b"encryption key",
            "kernel_cmdline.txt": b"console=ttyS0",
            "NOTICE.txt": b"synthetic notice",
        }.items():
            (self.product / name).write_bytes(data)
        (self.product / "system").mkdir()
        (self.product / "system" / "build.prop").write_text("ro.product.name=meomeo\n", encoding="utf-8")
        (self.product / "data").mkdir()
        (self.product / "data" / "seed.bin").write_bytes(b"synthetic userdata seed")
        self.safety_center_config = b"patched Safety Center config\n"
        self.safety_center_strings = b"patched Safety Center strings\n"
        self.safety_center_script = b"synthetic patch-guest-safety-center.py\n"
        self.safety_center_report = b"synthetic raw Safety Center report\n"
        self.safety_center_receipt = self.product / "meomeoplayer-safety-center-patch.json"
        self.safety_center_receipt.write_text(
            json.dumps(
                {
                    "schema": "meomeoplayer-guest-safety-center-patch.v1",
                    "status": "applied",
                    "aosp_tag": "android-16.0.0_r4",
                    "upstream_ref": "refs/tags/android-16.0.0_r4",
                    "source": [
                        {
                            "path": "packages/modules/Permission/SafetyCenter/Resources/res/raw-v36/safety_center_config.xml",
                            "original_sha256": "1" * 64,
                            "patched_sha256": hashlib.sha256(self.safety_center_config).hexdigest(),
                            "state": "applied",
                            "observed_before_sha256": "1" * 64,
                        },
                        {
                            "path": "packages/modules/Permission/SafetyCenter/Resources/res/values-v36/strings.xml",
                            "original_sha256": "2" * 64,
                            "patched_sha256": hashlib.sha256(self.safety_center_strings).hexdigest(),
                            "state": "applied",
                            "observed_before_sha256": "2" * 64,
                        },
                    ],
                    "registrations": {
                        "dynamic_source": "AdvancedProtection",
                        "issue_only_source": "AdvancedProtectionIssueSource",
                        "package": "com.google.android.gms",
                        "resource_package": "com.android.safetycenter.resources",
                        "initial_display_state": "hidden",
                        "issue_group_type": "hidden",
                    },
                },
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        safety_hashes = {
            "safety-center-patch-script": hashlib.sha256(self.safety_center_script).hexdigest(),
            "safety-center-patch-report": hashlib.sha256(self.safety_center_report).hexdigest(),
            "safety-center-patch-report-export": digest(self.safety_center_receipt),
            "safety-center-config": hashlib.sha256(self.safety_center_config).hexdigest(),
            "safety-center-strings": hashlib.sha256(self.safety_center_strings).hexdigest(),
        }
        self.guest_artifacts = self.product / "meomeoplayer-artifacts.sha256"
        self.guest_artifacts.write_text(
            "".join(f"{digest(self.product / name)}  {name}\n" for name in (
                "kernel-ranchu", "ramdisk-qemu.img", "system-qemu.img", "vendor-qemu.img", "userdata.img",
                "VerifiedBootParams.textproto", "advancedFeatures.ini", "encryptionkey.img", "kernel_cmdline.txt", "NOTICE.txt",
                "system/build.prop", "data/seed.bin", "meomeoplayer-safety-center-patch.json",
            )),
            encoding="utf-8",
        )
        self.guest_source = self.product / "meomeoplayer-source.sha256"
        self.guest_source.write_text(
            "overlay " + "a" * 64 + "  GuestOS/device/meomeo/meomeo_arm64\n"
            "guest-home " + "b" * 64 + "  GuestTools/MeoMeoHome\n"
            "guest-root " + "c" * 64 + "  GuestTools/MeoMeoRoot\n"
            "systemui " + "d" * 64 + "  GuestOS/systemui\n"
            f"safety-center-patch-script {safety_hashes['safety-center-patch-script']}  /srv/meomeoplayer/source/Scripts/patch-guest-safety-center.py\n"
            f"safety-center-patch-report {safety_hashes['safety-center-patch-report']}  /srv/meomeoplayer/aosp-android-16/.meomeoplayer-safety-center-patch.json\n"
            f"safety-center-patch-report-export {safety_hashes['safety-center-patch-report-export']}  /srv/meomeoplayer/aosp-android-16/out/target/product/meomeo_arm64/meomeoplayer-safety-center-patch.json\n"
            f"safety-center-config {safety_hashes['safety-center-config']}  packages/modules/Permission/SafetyCenter/Resources/res/raw-v36/safety_center_config.xml\n"
            f"safety-center-strings {safety_hashes['safety-center-strings']}  packages/modules/Permission/SafetyCenter/Resources/res/values-v36/strings.xml\n"
            "goldfish-emu-img-zip-base " + "d" * 64 + "  device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk@HEAD\n"
            "goldfish-emu-img-zip-patched " + "e" * 64 + "  device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk\n"
            "goldfish-emu-img-zip-patch " + "f" * 64 + "  device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk.meomeoplayer.patch\n",
            encoding="utf-8",
        )
        self.guest_lock = self.product / "meomeoplayer-manifest.lock.xml"
        self.guest_lock.write_text(
            '<manifest revision="android-16.0.0_r4">\n'
            f'  <project name="device/generic/goldfish" revision="{"f3487b53aafe47000f08501243f5924526f1809a"}"/>\n'
            "</manifest>\n",
            encoding="utf-8",
        )
        self.guest_emulator_inputs = self.product / "meomeoplayer-emulator-inputs.sha256"
        self.guest_emulator_inputs.write_text(
            f"{digest(self.product / 'kernel-ranchu')}  ./arm64-v8a/kernel-ranchu\n",
            encoding="utf-8",
        )
        self.app_resources = self.product / "meomeoplayer-app-resources.json"
        self.app_resources.write_text(
            json.dumps(
                {
                    "schema": "meomeoplayer.android-app-resource-proof.v1",
                    "status": "PASSED",
                    "platform_cert_sha256": "c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8",
                    "apps": {
                        "home": {
                            "apk_name": "MeoMeoHome.apk",
                            "apk_path": "/srv/meomeoplayer/aosp-android-16/out/target/product/emu64a/product/app/MeoMeoHome/MeoMeoHome.apk",
                            "apk_sha256": "1" * 64,
                            "package": "dev.meomeoplayer.home",
                            "version_code": 2026102214,
                            "version_name": "0.9.10",
                            "launchable_activity": "dev.meomeoplayer.home.MainActivity",
                            "signer_cert_sha256": "c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8",
                            "v3_verified": True,
                            "compiled_resources": [
                                "anim/meomeo_home_enter",
                                "anim/meomeo_home_exit",
                                "drawable/meomeo_folder",
                                "drawable/meomeo_root",
                                "drawable/meomeo_settings",
                                "drawable/phosphor_folder_simple_bold",
                                "drawable/phosphor_gear_bold",
                                "drawable/phosphor_magnifying_glass_bold",
                                "drawable/phosphor_shield_check_bold",
                                "drawable/phosphor_x_bold",
                            ],
                            "payload_entries": {
                                "anim/meomeo_home_enter": "res/anim/meomeo_home_enter.xml",
                                "anim/meomeo_home_exit": "res/anim/meomeo_home_exit.xml",
                                "drawable/meomeo_folder": "res/drawable-nodpi-v4/meomeo_folder.png",
                                "drawable/meomeo_root": "res/drawable-nodpi-v4/meomeo_root.png",
                                "drawable/meomeo_settings": "res/drawable-nodpi-v4/meomeo_settings.png",
                                "drawable/phosphor_folder_simple_bold": "res/drawable/phosphor_folder_simple_bold.xml",
                                "drawable/phosphor_gear_bold": "res/drawable/phosphor_gear_bold.xml",
                                "drawable/phosphor_magnifying_glass_bold": "res/drawable/phosphor_magnifying_glass_bold.xml",
                                "drawable/phosphor_shield_check_bold": "res/drawable/phosphor_shield_check_bold.xml",
                                "drawable/phosphor_x_bold": "res/drawable/phosphor_x_bold.xml",
                            },
                        },
                        "root": {
                            "apk_name": "MeoMeoRoot.apk",
                            "apk_path": "/srv/meomeoplayer/aosp-android-16/out/target/product/emu64a/product/priv-app/MeoMeoRoot/MeoMeoRoot.apk",
                            "apk_sha256": "2" * 64,
                            "package": "dev.meomeoplayer.root",
                            "version_code": 2026102301,
                            "version_name": "0.5.9",
                            "launchable_activity": "dev.meomeoplayer.root.MainActivity",
                            "signer_cert_sha256": "c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8",
                            "v3_verified": True,
                            "compiled_resources": [
                                "drawable/ic_root_foreground",
                                "drawable/phosphor_magnifying_glass_bold",
                                "drawable/phosphor_shield_check_bold",
                                "drawable/phosphor_x_bold",
                                "mipmap/ic_launcher",
                            ],
                            "payload_entries": {
                                "drawable/ic_root_foreground": "res/drawable/ic_root_foreground.xml",
                                "drawable/phosphor_magnifying_glass_bold": "res/drawable/phosphor_magnifying_glass_bold.xml",
                                "drawable/phosphor_shield_check_bold": "res/drawable/phosphor_shield_check_bold.xml",
                                "drawable/phosphor_x_bold": "res/drawable/phosphor_x_bold.xml",
                                "mipmap/ic_launcher": "res/mipmap-anydpi-v26/ic_launcher.xml",
                            },
                        },
                    },
                    "contract": {
                        "home_resources": [
                            "drawable/meomeo_root",
                            "drawable/meomeo_settings",
                            "drawable/meomeo_folder",
                            "drawable/phosphor_folder_simple_bold",
                            "drawable/phosphor_gear_bold",
                            "drawable/phosphor_magnifying_glass_bold",
                            "drawable/phosphor_shield_check_bold",
                            "drawable/phosphor_x_bold",
                            "anim/meomeo_home_enter",
                            "anim/meomeo_home_exit",
                        ],
                        "root_resources": [
                            "drawable/ic_root_foreground",
                            "drawable/phosphor_magnifying_glass_bold",
                            "drawable/phosphor_shield_check_bold",
                            "drawable/phosphor_x_bold",
                            "mipmap/ic_launcher",
                        ],
                        "home_version_code": 2026102214,
                        "root_version_code": 2026102301,
                    },
                    "tools": {"aapt2": "/srv/meomeoplayer/aosp-android-16/out/host/linux-x86/bin/aapt2", "apksigner": "/srv/meomeoplayer/aosp-android-16/out/host/linux-x86/bin/apksigner"},
                },
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        self.wallpaper_resources = self.product / "meomeoplayer-wallpaper-resources.json"
        self.wallpaper_resources.write_text(
            json.dumps(
                {
                    "schema": "meomeoplayer.android-default-wallpaper-proof.v1",
                    "overlay": {
                        "source": "overlay/frameworks/base/core/res/res/drawable-nodpi/meomeo_default_wallpaper.jpg",
                        "source_sha256": "1d5afe1c57a9ccb75c59d6fa7dc5727c2cc8f0733a72735ffac9ea5d6518dad1",
                        "alias_kind": "values-resource-reference",
                        "runtime_decode_contract": "WallpaperManager-openRawResource-resolves-to-single-jpeg; runtime-bitmap-decode-not-executed",
                        "aliases": [
                            {
                                "path": "overlay/frameworks/base/core/res/res/values-nodpi-v4/default_wallpaper.xml",
                                "source": "@drawable/meomeo_default_wallpaper",
                            },
                            {
                                "path": "overlay/frameworks/base/core/res/res/values-sw600dp-nodpi-v13/default_wallpaper.xml",
                                "source": "@drawable/meomeo_default_wallpaper",
                            },
                            {
                                "path": "overlay/frameworks/base/core/res/res/values-sw720dp-nodpi-v13/default_wallpaper.xml",
                                "source": "@drawable/meomeo_default_wallpaper",
                            },
                        ],
                    },
                    "compiled": {
                        "artifact_kind": "runtime-resource-overlay",
                        "framework_res": "/srv/meomeoplayer/aosp-android-16/out/target/product/meomeo_arm64/system/framework/framework-res.apk",
                        "framework_res_sha256": "2" * 64,
                        "compiled_overlay": "/srv/meomeoplayer/aosp-android-16/out/target/product/meomeo_arm64/vendor/overlay/framework-res__meomeo_arm64__auto_generated_rro_vendor.apk",
                        "compiled_overlay_sha256": "3" * 64,
                        "overlay_target_package": "android",
                        "overlay_is_static": True,
                        "overlay_priority": 0,
                        "base_resource_id": "0x01080305",
                        "overlay_resource_id": "0x7f050000",
                        "idmap_id_binding": "0x01080305 -> 0x7f050000",
                        "idmap_mode": "offline-probe-ignore-overlayable",
                        "compiled_reference_type": "TYPE_REFERENCE",
                        "compiled_reference_target": "@drawable/meomeo_default_wallpaper",
                        "compiled_reference_payload_resource_id": "0x7f050001",
                        "compiled_qualifier_configs": [
                            "nodpi",
                            "sw600dp-nodpi",
                            "sw720dp-nodpi",
                        ],
                        "compiled_qualifier_entries": {
                            "nodpi": {
                                "config": "nodpi",
                                "payload": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                                "reference": "@drawable/meomeo_default_wallpaper",
                                "type": "TYPE_REFERENCE",
                            },
                            "sw600dp-nodpi": {
                                "config": "sw600dp-nodpi",
                                "payload": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                                "reference": "@drawable/meomeo_default_wallpaper",
                                "type": "TYPE_REFERENCE",
                            },
                            "sw720dp-nodpi": {
                                "config": "sw720dp-nodpi",
                                "payload": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                                "reference": "@drawable/meomeo_default_wallpaper",
                                "type": "TYPE_REFERENCE",
                            },
                        },
                        "qualifier_lookups": {
                            "nodpi": {
                                "raw": "cookie=1 config='nodpi' value=dataType=0x01 data=0x02050001",
                                "resolved_path": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                                "resolved_resource_id": "0x02050001",
                                "overlay_payload_resource_id": "0x7f050001",
                                "type": "TYPE_REFERENCE",
                            },
                            "sw600dp-nodpi": {
                                "raw": "cookie=1 config='sw600dp-nodpi' value=dataType=0x01 data=0x02050001",
                                "resolved_path": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                                "resolved_resource_id": "0x02050001",
                                "overlay_payload_resource_id": "0x7f050001",
                                "type": "TYPE_REFERENCE",
                            },
                            "sw720dp-nodpi": {
                                "raw": "cookie=1 config='sw720dp-nodpi' value=dataType=0x01 data=0x02050001",
                                "resolved_path": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                                "resolved_resource_id": "0x02050001",
                                "overlay_payload_resource_id": "0x7f050001",
                                "type": "TYPE_REFERENCE",
                            },
                        },
                        "compiled_resource_paths": [
                            "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
                        ],
                        "runtime_bitmap_decode": "not executed during offline build; verify after boot",
                        "runtime_idmap": "not generated during offline build; verify after boot",
                    },
                },
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        self.guest_provenance = self.product / "meomeoplayer-provenance.txt"
        self.guest_provenance.write_text(
            "status=BUILT_NOT_BOOT_VERIFIED\n"
            "source_tag=android-16.0.0_r4\n"
            "manifest_commit=15128c9e27cfa599c48d294babd39286ee8f1426\n"
            "goldfish_commit=f3487b53aafe47000f08501243f5924526f1809a\n"
            "product=meomeo_arm64\n"
            "lunch=meomeo_arm64 aosp_current userdebug\n"
            "root=meomeorootd plus app-facing su; consent property persist.meomeo.root.enabled\n"
            "play_store=prebaked in guest\n"
            "play_integrity=not verified\n"
            f"manifest_lock={self.guest_lock}\n"
            f"artifact_hashes={self.guest_artifacts}\n"
            f"source_hashes={self.guest_source}\n"
            f"emulator_inputs={self.guest_emulator_inputs}\n",
            encoding="utf-8",
        )
        with self.guest_provenance.open("a", encoding="utf-8") as output:
            output.write(f"app_resources={self.app_resources}\n")
            output.write(f"app_resources_sha256={digest(self.app_resources)}\n")
            output.write(f"wallpaper_resources={self.wallpaper_resources}\n")
            output.write(f"wallpaper_resources_sha256={digest(self.wallpaper_resources)}\n")
            output.write(
                "safety_center_patch_report_export="
                f"/srv/meomeoplayer/aosp-android-16/out/target/product/meomeo_arm64/{self.safety_center_receipt.name}\n"
            )
            output.write(f"safety_center_patch_script_sha256={safety_hashes['safety-center-patch-script']}\n")
            output.write(f"safety_center_patch_report_sha256={safety_hashes['safety-center-patch-report']}\n")
            output.write(f"safety_center_patch_report_export_sha256={safety_hashes['safety-center-patch-report-export']}\n")
            output.write(f"safety_center_config_sha256={safety_hashes['safety-center-config']}\n")
            output.write(f"safety_center_strings_sha256={safety_hashes['safety-center-strings']}\n")
        self.google_bundle = self.root / "synthetic-google-build-input.zip"
        self.google_bundle.write_bytes(b"synthetic prebaked Google input")
        with self.guest_provenance.open("a", encoding="utf-8") as output:
            output.write("google_bundle_status=PREBAKED_IN_GUEST\n")
            output.write(f"google_bundle_sha256={digest(self.google_bundle)}\n")

        self.platform_tools = self.root / "platform-tools"
        self.platform_tools.mkdir()
        adb = self.platform_tools / "adb"
        adb.write_bytes(b"synthetic adb")
        adb.chmod(0o755)
        (self.platform_tools / "libadb.dylib").write_bytes(b"dependency")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_packager(self, output: Path, *extra: str, include_google: bool = True) -> subprocess.CompletedProcess[str]:
        command = [
            sys.executable,
            str(SCRIPT),
            "--engine-receipt", str(self.receipt),
            "--guest-product-out", str(self.product),
            "--platform-tools", str(self.platform_tools),
            "--output", str(output),
            "--release-id", "synthetic-release",
            *extra,
        ]
        if include_google:
            command.extend(["--google-bundle", str(self.google_bundle)])
        return subprocess.run(command, text=True, capture_output=True, check=False)

    def run_packager_from_host_system(
        self,
        host_system: Path,
        output: Path,
        *extra: str,
        include_google: bool = True,
    ) -> subprocess.CompletedProcess[str]:
        command = [
            sys.executable,
            str(SCRIPT),
            "--host-system", str(host_system),
            "--guest-product-out", str(self.product),
            "--output", str(output),
            "--release-id", "fresh-host-release",
            *extra,
        ]
        if include_google:
            command.extend(["--google-bundle", str(self.google_bundle)])
        return subprocess.run(command, text=True, capture_output=True, check=False)

    @staticmethod
    def load_packager_module():
        spec = importlib.util.spec_from_file_location("package_meomeo_copy_mode_test", SCRIPT)
        if spec is None or spec.loader is None:
            raise RuntimeError(f"could not load {SCRIPT}")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_system_apps_preimage_manifest_accepts_current_and_legacy_names(self) -> None:
        module = self.load_packager_module()
        manifest = REPO / "GuestOS/apps/pinned-resource-preimages.json"
        manifest_sha256 = digest(manifest)
        self.assertEqual(
            manifest_sha256,
            "4930407942a0dbfdf60a1dc26a7ef177484829aa6d5acadee76f1746273e978b",
        )

        for basename in (
            "pinned-resource-preimages.json",
            "preimages.json",
        ):
            recorded_path, recorded_sha256 = (
                module.validate_system_apps_modernization_preimage_manifest(
                    f"/srv/meomeoplayer/source/GuestOS/apps/{basename}",
                    manifest_sha256,
                )
            )
            self.assertEqual(Path(recorded_path).name, basename)
            self.assertEqual(recorded_sha256, manifest_sha256)

    def test_system_apps_preimage_manifest_rejects_bad_basename(self) -> None:
        module = self.load_packager_module()
        with self.assertRaisesRegex(
            module.PackagingError,
            "system_apps_modernization_preimage_manifest must be an absolute path",
        ):
            module.validate_system_apps_modernization_preimage_manifest(
                "/srv/meomeoplayer/source/GuestOS/apps/other.json",
                "4930407942a0dbfdf60a1dc26a7ef177484829aa6d5acadee76f1746273e978b",
            )

    def test_system_apps_preimage_manifest_rejects_bad_digest(self) -> None:
        module = self.load_packager_module()
        with self.assertRaisesRegex(
            module.PackagingError,
            "system_apps_modernization_preimage_manifest_sha256 must be a SHA-256 digest",
        ):
            module.validate_system_apps_modernization_preimage_manifest(
                "/srv/meomeoplayer/source/GuestOS/apps/pinned-resource-preimages.json",
                "not-a-digest",
            )

    def add_renderengine_context_priority_group(self):
        """Add a complete synthetic new0011 group to the fixture."""
        module = self.load_packager_module()
        role_paths = module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PATHS
        role_hashes = {
            "renderengine-context-priority-patch": module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256,
            "renderengine-context-priority-patch-script": module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256,
            "renderengine-context-priority-provenance": module.RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256,
        }
        receipt = self.product / module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME
        receipt_value = {
            "changed_files": module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES,
            "design": module.RENDERENGINE_CONTEXT_PRIORITY_DESIGN,
            "expected_source_revision": module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION,
            "patch": {
                "path": "/srv/meomeoplayer/source/GuestOS/patches/"
                "new0011-renderengine-context-priority-cache.patch",
                "sha256": module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256,
            },
            "schema": module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_SCHEMA,
            "source_project": module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PROJECT,
            "source_revision": module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION,
            "source_revision_match": True,
            "status": "already_applied",
            "verification": {
                "source_sha256": {
                    item["path"]: item["after_sha256"]
                    for item in module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES
                },
                "structural_checks": "passed",
                "runtime_verified": False,
            },
        }
        receipt.write_text(json.dumps(receipt_value, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        source_lines = []
        for role in sorted(role_paths):
            source_hash = role_hashes.get(role, receipt_sha)
            if role.endswith("report-export"):
                recorded_path = "/srv/meomeoplayer/aosp-android-16/out/target/product/meomeo_arm64/" + receipt.name
            elif role.endswith("report"):
                recorded_path = "/srv/meomeoplayer/aosp-android-16/.meomeoplayer-renderengine-context-priority-cache-patch.json"
            else:
                recorded_path = "/srv/meomeoplayer/source/" + role_paths[role]
            source_lines.append(f"{role} {source_hash}  {recorded_path}\n")
        self.guest_source.write_text(
            self.guest_source.read_text(encoding="utf-8") + "".join(source_lines),
            encoding="utf-8",
        )
        artifact_lines = self.guest_artifacts.read_text(encoding="utf-8")
        self.guest_artifacts.write_text(
            artifact_lines + f"{receipt_sha}  {receipt.name}\n", encoding="utf-8"
        )
        provenance_lines = [
            "renderengine_context_priority_patch_script=/srv/meomeoplayer/source/GuestOS/patches/apply-renderengine-context-priority-cache-patch.py",
            f"renderengine_context_priority_patch_script_sha256={module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256}",
            "renderengine_context_priority_patch=/srv/meomeoplayer/source/GuestOS/patches/new0011-renderengine-context-priority-cache.patch",
            f"renderengine_context_priority_patch_sha256={module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256}",
            "renderengine_context_priority_provenance=/srv/meomeoplayer/source/GuestOS/patches/new0011-renderengine-context-priority-cache.provenance.json",
            f"renderengine_context_priority_provenance_sha256={module.RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256}",
            "renderengine_context_priority_status=already_applied",
            f"renderengine_context_priority_source_revision={module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION}",
            "renderengine_context_priority_report=/srv/meomeoplayer/aosp-android-16/.meomeoplayer-renderengine-context-priority-cache-patch.json",
            f"renderengine_context_priority_report_sha256={receipt_sha}",
            f"renderengine_context_priority_report_export=/srv/meomeoplayer/aosp-android-16/out/target/product/meomeo_arm64/{receipt.name}",
            f"renderengine_context_priority_report_export_sha256={receipt_sha}",
            "renderengine_context_priority_runtime_verified=false",
        ]
        self.guest_provenance.write_text(
            self.guest_provenance.read_text(encoding="utf-8")
            + "\n".join(provenance_lines)
            + "\n",
            encoding="utf-8",
        )
        fields = dict(
            line.split("=", 1)
            for line in self.guest_provenance.read_text(encoding="utf-8").splitlines()
            if "=" in line
        )
        return module, receipt, fields

    def add_finite_qs_expansion_group(
        self,
        *,
        legacy: bool = False,
        predecessor: bool = False,
        status: str = "already_applied",
    ):
        """Add the successor or one immutable finite-QS predecessor contract."""
        if legacy and predecessor:
            raise ValueError("legacy and predecessor finite-QS lineages are exclusive")
        module = self.load_packager_module()
        if legacy:
            receipt_schema = module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_RECEIPT_SCHEMA
            patch_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SHA256
            helper_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SCRIPT_SHA256
            provenance_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PROVENANCE_SHA256
            after_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_SOURCE_AFTER_SHA256
            contract = module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_CONTRACT
        elif predecessor:
            receipt_schema = module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_SCHEMA
            patch_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SHA256
            helper_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SCRIPT_SHA256
            provenance_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PROVENANCE_SHA256
            after_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_SOURCE_AFTER_SHA256
            contract = module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_CONTRACT
        else:
            receipt_schema = module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_SCHEMA
            patch_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256
            helper_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256
            provenance_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256
            after_sha = module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_AFTER_SHA256
            contract = module.SYSTEMUI_FINITE_QS_EXPANSION_CONTRACT
        receipt = self.product / module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME
        receipt_value = {
            "schema": receipt_schema,
            "status": status,
            "aosp_tag": module.AOSP_TAG,
            "source_project": module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT,
            "source_project_revision": module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT_REVISION,
            "source_file": {
                "path": module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_FILE,
                "blob_sha1": module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BLOB_SHA1,
                "before_sha256": module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BEFORE_SHA256,
                "after_sha256": after_sha,
            },
            "patch": {
                "path": module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RELATIVE,
                "sha256": patch_sha,
            },
            "contract": contract,
            # The worker receipt follows the established single-file
            # SystemUI receipt shape.  The separate provenance source role is
            # required by the V7 package inventory and is checked alongside
            # this receipt by the packager.
            "source_inventory_roles": module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_INVENTORY_ROLES,
            "runtime_verified": False,
        }
        if not legacy and not predecessor:
            receipt_value["migration"] = module.SYSTEMUI_FINITE_QS_EXPANSION_MIGRATION
        elif predecessor:
            receipt_value["migration"] = module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_MIGRATION
        receipt.write_text(
            json.dumps(receipt_value, sort_keys=True) + "\n", encoding="utf-8"
        )
        receipt_sha = digest(receipt)
        role_hashes = {
            "systemui-finite-qs-expansion-patch": patch_sha,
            "systemui-finite-qs-expansion-patch-script": helper_sha,
            "systemui-finite-qs-expansion-provenance": provenance_sha,
            "systemui-finite-qs-expansion-patch-report": receipt_sha,
            "systemui-finite-qs-expansion-patch-report-export": receipt_sha,
        }
        source_paths = module.GUEST_OPTIONAL_SOURCE_FILE_PATHS
        source_lines = []
        for role in sorted(module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES):
            if role.endswith("report-export"):
                recorded_path = (
                    "/srv/meomeoplayer/aosp-android-16/out/target/product/"
                    f"meomeo_arm64/{receipt.name}"
                )
            elif role.endswith("report"):
                recorded_path = (
                    "/srv/meomeoplayer/aosp-android-16/"
                    f"{module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_RELATIVE}"
                )
            else:
                recorded_path = "/srv/meomeoplayer/source/" + source_paths[role]
            source_lines.append(f"{role} {role_hashes[role]}  {recorded_path}\n")
        self.guest_source.write_text(
            self.guest_source.read_text(encoding="utf-8") + "".join(source_lines),
            encoding="utf-8",
        )
        self.guest_artifacts.write_text(
            self.guest_artifacts.read_text(encoding="utf-8")
            + f"{receipt_sha}  {receipt.name}\n",
            encoding="utf-8",
        )
        provenance_lines = [
            "systemui_finite_qs_expansion_patch_script=/srv/meomeoplayer/source/"
            + module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_RELATIVE,
            "systemui_finite_qs_expansion_patch_script_sha256="
            + helper_sha,
            "systemui_finite_qs_expansion_patch=/srv/meomeoplayer/source/"
            + module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RELATIVE,
            "systemui_finite_qs_expansion_patch_sha256="
            + patch_sha,
            "systemui_finite_qs_expansion_provenance=/srv/meomeoplayer/source/"
            + module.SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_RELATIVE,
            "systemui_finite_qs_expansion_provenance_sha256="
            + provenance_sha,
            "systemui_finite_qs_expansion_patch_status=" + status,
            "systemui_finite_qs_expansion_source_revision="
            + module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT_REVISION,
            "systemui_finite_qs_expansion_patch_report=/srv/meomeoplayer/aosp-android-16/"
            + module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_RELATIVE,
            "systemui_finite_qs_expansion_patch_report_sha256=" + receipt_sha,
            "systemui_finite_qs_expansion_patch_report_export="
            + "/srv/meomeoplayer/aosp-android-16/out/target/product/"
            + f"meomeo_arm64/{receipt.name}",
            "systemui_finite_qs_expansion_patch_report_export_sha256=" + receipt_sha,
            "systemui_finite_qs_expansion_runtime_verified=false",
        ]
        self.guest_provenance.write_text(
            self.guest_provenance.read_text(encoding="utf-8")
            + "\n".join(provenance_lines)
            + "\n",
            encoding="utf-8",
        )
        fields = dict(
            line.split("=", 1)
            for line in self.guest_provenance.read_text(encoding="utf-8").splitlines()
            if "=" in line
        )
        return module, receipt, fields

    def test_finite_qs_expansion_accepts_complete_v7_contract(self) -> None:
        module, receipt, fields = self.add_finite_qs_expansion_group()
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        result = module.validate_systemui_finite_qs_expansion_patch_receipt(
            receipt, records, artifact_hashes, fields
        )
        self.assertEqual(
            result["schema"], module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_SCHEMA
        )
        self.assertEqual(
            result["source_file"]["after_sha256"],
            module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_AFTER_SHA256,
        )
        self.assertEqual(
            result["source_inventory_roles"],
            module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_INVENTORY_ROLES,
        )

    def test_finite_qs_expansion_accepts_successor_v26_migration_status(self) -> None:
        module, receipt, fields = self.add_finite_qs_expansion_group(
            status="migrated_v26_after"
        )
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        result = module.validate_systemui_finite_qs_expansion_patch_receipt(
            receipt, records, artifact_hashes, fields
        )
        self.assertEqual(result["status"], "migrated_v26_after")
        _path, parsed_fields, _provenance_sha = module.require_guest_provenance(
            self.product, None, digest(self.google_bundle), aosp_only=False
        )
        self.assertEqual(
            parsed_fields["systemui_finite_qs_expansion_patch_status"],
            "migrated_v26_after",
        )

    def test_finite_qs_expansion_accepts_immutable_v25_contract(self) -> None:
        module, receipt, fields = self.add_finite_qs_expansion_group(legacy=True)
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        result = module.validate_systemui_finite_qs_expansion_patch_receipt(
            receipt, records, artifact_hashes, fields
        )
        self.assertEqual(
            result["schema"], module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_RECEIPT_SCHEMA
        )
        self.assertEqual(
            result["source_file"]["after_sha256"],
            module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_SOURCE_AFTER_SHA256,
        )
        self.assertNotIn("migration", result)

    def test_finite_qs_expansion_accepts_immutable_v26_predecessor(self) -> None:
        module, receipt, fields = self.add_finite_qs_expansion_group(predecessor=True)
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        result = module.validate_systemui_finite_qs_expansion_patch_receipt(
            receipt, records, artifact_hashes, fields
        )
        self.assertEqual(
            result["schema"], module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_SCHEMA
        )
        self.assertEqual(
            result["source_file"]["after_sha256"],
            module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_SOURCE_AFTER_SHA256,
        )
        self.assertEqual(
            result["migration"], module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_MIGRATION
        )

    def test_guest_provenance_accepts_immutable_v26_predecessor(self) -> None:
        module, _receipt, _fields = self.add_finite_qs_expansion_group(predecessor=True)
        path, parsed_fields, provenance_sha = module.require_guest_provenance(
            self.product, None, digest(self.google_bundle), aosp_only=False
        )
        self.assertEqual(path, self.guest_provenance)
        self.assertEqual(
            parsed_fields["systemui_finite_qs_expansion_patch_sha256"],
            module.SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SHA256,
        )
        self.assertEqual(provenance_sha, digest(self.guest_provenance))

    def test_guest_provenance_accepts_immutable_v25_lineage(self) -> None:
        module, _receipt, _fields = self.add_finite_qs_expansion_group(legacy=True)
        path, parsed_fields, provenance_sha = module.require_guest_provenance(
            self.product, None, digest(self.google_bundle), aosp_only=False
        )
        self.assertEqual(path, self.guest_provenance)
        self.assertEqual(
            parsed_fields["systemui_finite_qs_expansion_patch_sha256"],
            module.SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SHA256,
        )
        self.assertEqual(provenance_sha, digest(self.guest_provenance))

    def test_finite_qs_expansion_rejects_missing_source_role(self) -> None:
        module, _receipt, _fields = self.add_finite_qs_expansion_group()
        source = self.guest_source.read_text(encoding="utf-8")
        source = "\n".join(
            line
            for line in source.splitlines()
            if not line.startswith("systemui-finite-qs-expansion-provenance ")
        ) + "\n"
        self.guest_source.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(
            module.PackagingError,
            "SystemUI finite QS expansion records must be complete",
        ):
            module.parse_guest_source_inventory(self.guest_source)

    def test_finite_qs_expansion_rejects_unreviewed_source_hash(self) -> None:
        module, receipt, fields = self.add_finite_qs_expansion_group()
        source = self.guest_source.read_text(encoding="utf-8").replace(
            "systemui-finite-qs-expansion-patch "
            + module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256,
            "systemui-finite-qs-expansion-patch " + "f" * 64,
        )
        self.guest_source.write_text(source, encoding="utf-8")
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        with self.assertRaisesRegex(
            module.PackagingError,
            "does not match the reviewed SystemUI finite QS expansion source",
        ):
            module.validate_systemui_finite_qs_expansion_patch_receipt(
                receipt, records, artifact_hashes, fields
            )

    def test_finite_qs_expansion_rejects_mixed_receipt_binding(self) -> None:
        module, receipt, fields = self.add_finite_qs_expansion_group()
        value = json.loads(receipt.read_text(encoding="utf-8"))
        value["status"] = "applied"
        receipt.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        with self.assertRaisesRegex(
            module.PackagingError,
            "receipt export SHA-256 mismatch",
        ):
            module.validate_systemui_finite_qs_expansion_patch_receipt(
                receipt, records, artifact_hashes, fields
            )

    def test_finite_qs_expansion_rejects_altered_layout_contract(self) -> None:
        module, receipt, fields = self.add_finite_qs_expansion_group()
        value = json.loads(receipt.read_text(encoding="utf-8"))
        value["contract"]["zero_length_range_guard"] = "tampered"
        receipt.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        source_lines = []
        for line in self.guest_source.read_text(encoding="utf-8").splitlines():
            if line.startswith("systemui-finite-qs-expansion-patch-report "):
                line = f"systemui-finite-qs-expansion-patch-report {receipt_sha}  " + line.split(None, 2)[2]
            elif line.startswith("systemui-finite-qs-expansion-patch-report-export "):
                line = f"systemui-finite-qs-expansion-patch-report-export {receipt_sha}  " + line.split(None, 2)[2]
            source_lines.append(line)
        self.guest_source.write_text("\n".join(source_lines) + "\n", encoding="utf-8")
        artifact_lines = [
            f"{receipt_sha}  {receipt.name}"
            if line.endswith("  " + receipt.name)
            else line
            for line in self.guest_artifacts.read_text(encoding="utf-8").splitlines()
        ]
        self.guest_artifacts.write_text("\n".join(artifact_lines) + "\n", encoding="utf-8")
        fields["systemui_finite_qs_expansion_patch_report_sha256"] = receipt_sha
        fields["systemui_finite_qs_expansion_patch_report_export_sha256"] = receipt_sha
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        with self.assertRaisesRegex(
            module.PackagingError, "does not match the reviewed layout contract"
        ):
            module.validate_systemui_finite_qs_expansion_patch_receipt(
                receipt, records, artifact_hashes, fields
            )

    def test_finite_qs_expansion_exports_in_google_package_wrapper(self) -> None:
        module, receipt, _fields = self.add_finite_qs_expansion_group()
        output = self.root / "finite-qsg-google-package"
        result = self.run_packager(output)
        self.assertEqual(result.returncode, 0, result.stderr)
        packaged_receipt = output / "provenance/guest" / receipt.name
        self.assertEqual(packaged_receipt.read_bytes(), receipt.read_bytes())
        wrapper = json.loads(
            (output / "provenance/guest/managed-guest-provenance.json").read_text(
                encoding="utf-8"
            )
        )
        finite = wrapper["systemui_finite_qs_expansion_patch"]
        self.assertEqual(
            finite["receipt_path"],
            "provenance/guest/" + module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME,
        )
        self.assertEqual(finite["receipt_sha256"], digest(receipt))
        self.assertEqual(
            finite["source_hashes"][module.SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SOURCE_ROLE],
            module.SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256,
        )
        self.assertEqual(
            set(finite["source_hashes"]),
            set(module.SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES),
        )
        self.assertEqual(
            wrapper["input_bindings"]["systemui_finite_qs_expansion_patch_report_export"][
                "effective_path"
            ],
            "provenance/guest/" + module.SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME,
        )

    def test_finite_qs_expansion_exports_in_explicit_no_google_package(self) -> None:
        module, receipt, _fields = self.add_finite_qs_expansion_group()
        provenance = self.guest_provenance.read_text(encoding="utf-8")
        provenance = provenance.replace(
            "google_bundle_status=PREBAKED_IN_GUEST\n"
            + f"google_bundle_sha256={digest(self.google_bundle)}\n",
            "google_bundle_status=NOT_PROVIDED\n",
        ).replace("play_store=prebaked in guest\n", "play_store=not included\n")
        self.guest_provenance.write_text(provenance, encoding="utf-8")
        output = self.root / "finite-qsg-no-google-package"
        result = self.run_packager(
            output, "--development-without-google", include_google=False
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        wrapper = json.loads(
            (output / "provenance/guest/managed-guest-provenance.json").read_text(
                encoding="utf-8"
            )
        )
        self.assertEqual(wrapper["google_bundle_status"], "NOT_PROVIDED")
        self.assertEqual(
            wrapper["systemui_finite_qs_expansion_patch"]["receipt_sha256"],
            digest(receipt),
        )

    def test_renderengine_context_priority_accepts_complete_group(self) -> None:
        module, receipt, fields = self.add_renderengine_context_priority_group()
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        result = module.validate_renderengine_context_priority_receipt(
            receipt, records, artifact_hashes, fields
        )
        self.assertEqual(result["schema"], module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_SCHEMA)

    def test_renderengine_context_priority_rejects_missing_role(self) -> None:
        module, _receipt, _fields = self.add_renderengine_context_priority_group()
        source = self.guest_source.read_text(encoding="utf-8")
        source = "\n".join(
            line
            for line in source.splitlines()
            if not line.startswith("renderengine-context-priority-provenance ")
        ) + "\n"
        self.guest_source.write_text(source, encoding="utf-8")
        with self.assertRaisesRegex(module.PackagingError, "RenderEngine context-priority records must be complete"):
            module.parse_guest_source_inventory(self.guest_source)

    def test_renderengine_context_priority_rejects_bad_pinned_hash(self) -> None:
        module, receipt, fields = self.add_renderengine_context_priority_group()
        source = self.guest_source.read_text(encoding="utf-8").replace(
            f"renderengine-context-priority-patch {module.RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256}",
            "renderengine-context-priority-patch " + "f" * 64,
        )
        self.guest_source.write_text(source, encoding="utf-8")
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        with self.assertRaisesRegex(module.PackagingError, "does not match the reviewed RenderEngine source"):
            module.validate_renderengine_context_priority_receipt(
                receipt, records, artifact_hashes, fields
            )

    def test_renderengine_context_priority_rejects_nonmatching_receipt(self) -> None:
        module, receipt, fields = self.add_renderengine_context_priority_group()
        value = json.loads(receipt.read_text(encoding="utf-8"))
        value["status"] = "applied"
        receipt.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        with self.assertRaisesRegex(module.PackagingError, "does not match guest provenance"):
            module.validate_renderengine_context_priority_receipt(
                receipt, records, artifact_hashes, fields
            )

    def test_renderengine_context_priority_rejects_source_image_binding(self) -> None:
        module, receipt, fields = self.add_renderengine_context_priority_group()
        value = json.loads(receipt.read_text(encoding="utf-8"))
        value["verification"]["source_sha256"][
            module.RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES[1]["path"]
        ] = "f" * 64
        receipt.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
        receipt_sha = digest(receipt)
        source = self.guest_source.read_text(encoding="utf-8")
        for role in (
            "renderengine-context-priority-report",
            "renderengine-context-priority-report-export",
        ):
            lines = []
            for line in source.splitlines():
                if line.startswith(role + " "):
                    line = f"{role} {receipt_sha}  " + line.split(None, 2)[2]
                lines.append(line)
            source = "\n".join(lines) + "\n"
        self.guest_source.write_text(source, encoding="utf-8")
        artifact = self.guest_artifacts.read_text(encoding="utf-8")
        artifact = "\n".join(
            f"{receipt_sha}  {receipt.name}" if line.endswith("  " + receipt.name) else line
            for line in artifact.splitlines()
        ) + "\n"
        self.guest_artifacts.write_text(artifact, encoding="utf-8")
        fields["renderengine_context_priority_report_sha256"] = receipt_sha
        fields["renderengine_context_priority_report_export_sha256"] = receipt_sha
        records = module.parse_guest_source_inventory(self.guest_source)
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        with self.assertRaisesRegex(module.PackagingError, "verification is not the reviewed result"):
            module.validate_renderengine_context_priority_receipt(
                receipt, records, artifact_hashes, fields
            )

    def update_app_resource_proof(self, mutate) -> None:
        """Rewrite the synthetic proof and keep its provenance hash in sync."""
        value = json.loads(self.app_resources.read_text(encoding="utf-8"))
        mutate(value)
        self.app_resources.write_text(
            json.dumps(value, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        lines = []
        for line in self.guest_provenance.read_text(encoding="utf-8").splitlines():
            if line.startswith("app_resources_sha256="):
                line = f"app_resources_sha256={digest(self.app_resources)}"
            lines.append(line)
        self.guest_provenance.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def use_current_app_resource_contract(self) -> None:
        """Promote the synthetic proof to the current source-manifest profile."""
        manifest_paths = {
            "home": REPO / "GuestTools/MeoMeoHome/AndroidManifest.xml",
            "root": REPO / (
                "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager/"
                "AndroidManifest.xml"
            ),
        }
        versions = {
            role: self.manifest_version(manifest)
            for role, manifest in manifest_paths.items()
        }

        def promote(value) -> None:
            for role, manifest in manifest_paths.items():
                version_code, version_name = versions[role]
                value["apps"][role]["version_code"] = version_code
                value["apps"][role]["version_name"] = version_name
                value["contract"][f"{role}_version_code"] = version_code
            home = value["apps"]["home"]
            for resource in (
                "color/meomeo_home_icon_background",
                "drawable/ic_home_foreground",
                "mipmap/ic_launcher",
            ):
                if resource not in home["compiled_resources"]:
                    home["compiled_resources"].append(resource)
            home["payload_entries"].update(
                {
                    "drawable/ic_home_foreground": "res/drawable/ic_home_foreground.xml",
                    "mipmap/ic_launcher": "res/mipmap-anydpi-v26/ic_launcher.xml",
                }
            )
            for resource in (
                "color/meomeo_home_icon_background",
                "drawable/ic_home_foreground",
                "mipmap/ic_launcher",
            ):
                if resource not in value["contract"]["home_resources"]:
                    value["contract"]["home_resources"].append(resource)
            value["source_contracts"] = {
                role: {
                    "manifest_path": str(manifest),
                    "manifest_sha256": digest(manifest),
                    "package": (
                        "dev.meomeoplayer.home"
                        if role == "home"
                        else "dev.meomeoplayer.root"
                    ),
                    "version_code": versions[role][0],
                    "version_name": versions[role][1],
                }
                for role, manifest in manifest_paths.items()
            }

        self.update_app_resource_proof(promote)

    @staticmethod
    def manifest_version(manifest: Path) -> tuple[int, str]:
        """Read the version contract from the source manifest used by packaging."""
        root = ET.parse(manifest).getroot()
        try:
            version_code = root.attrib[f"{{{ANDROID_XMLNS}}}versionCode"]
            version_name = root.attrib[f"{{{ANDROID_XMLNS}}}versionName"]
        except KeyError as error:
            raise AssertionError(
                f"{manifest} must declare android:versionCode and android:versionName"
            ) from error
        return int(version_code), version_name

    def update_wallpaper_resource_proof(self, mutate) -> None:
        """Rewrite the wallpaper proof and keep its provenance hash in sync."""
        value = json.loads(self.wallpaper_resources.read_text(encoding="utf-8"))
        mutate(value)
        self.wallpaper_resources.write_text(
            json.dumps(value, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        lines = []
        for line in self.guest_provenance.read_text(encoding="utf-8").splitlines():
            if line.startswith("wallpaper_resources_sha256="):
                line = f"wallpaper_resources_sha256={digest(self.wallpaper_resources)}"
            lines.append(line)
        self.guest_provenance.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def relocate_guest_inputs(self) -> tuple[Path, bytes, str]:
        """Move the five local inventories while leaving Linux paths in raw provenance."""
        remote_root = "/mnt/meomeoplayer/aosp-android-16/out/target/product/meomeo_arm64"
        recorded = {
            "manifest_lock": "meomeoplayer-manifest.lock.xml",
            "artifact_hashes": "meomeoplayer-artifacts.sha256",
            "source_hashes": "meomeoplayer-source.sha256",
            "emulator_inputs": "meomeoplayer-emulator-inputs.sha256",
            "safety_center_patch_report_export": "meomeoplayer-safety-center-patch.json",
            "wallpaper_resources": "meomeoplayer-wallpaper-resources.json",
        }
        lines = []
        for line in self.guest_provenance.read_text(encoding="utf-8").splitlines():
            key = line.split("=", 1)[0]
            if key in recorded:
                line = f"{key}={remote_root}/{recorded[key]}"
            lines.append(line)
        self.guest_provenance.write_text("\n".join(lines) + "\n", encoding="utf-8")
        raw_bytes = self.guest_provenance.read_bytes()

        relocated = self.root / "downloaded-guest-provenance"
        relocated.mkdir()
        for source in (
            self.guest_lock,
            self.guest_source,
            self.guest_artifacts,
            self.guest_emulator_inputs,
            self.safety_center_receipt,
            self.wallpaper_resources,
        ):
            (relocated / source.name).write_bytes(source.read_bytes())
        return relocated, raw_bytes, remote_root

    def test_packages_composite_product_and_preserves_relative_symlink(self) -> None:
        output = self.root / "private-package"
        result = self.run_packager(output)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o700)
        self.assertTrue((output / "emulator" / "emulator").is_file())
        self.assertEqual(os.readlink(output / "emulator" / "libalias"), "libhelper")
        self.assertTrue(os.access(output / "platform-tools" / "adb", os.X_OK))
        safety_receipt = output / "provenance/guest/meomeoplayer-safety-center-patch.json"
        self.assertEqual(safety_receipt.read_bytes(), self.safety_center_receipt.read_bytes())
        wallpaper_proof = output / "provenance/guest/meomeoplayer-wallpaper-resources.json"
        self.assertEqual(wallpaper_proof.read_bytes(), self.wallpaper_resources.read_bytes())
        guest_wrapper = json.loads(
            (output / "provenance/guest/managed-guest-provenance.json").read_text(encoding="utf-8")
        )
        self.assertEqual(
            guest_wrapper["wallpaper_resources_path"],
            "provenance/guest/meomeoplayer-wallpaper-resources.json",
        )
        self.assertEqual(guest_wrapper["wallpaper_resources_sha256"], digest(wallpaper_proof))
        self.assertEqual(
            guest_wrapper["input_bindings"]["wallpaper_resources"]["effective_path"],
            "provenance/guest/meomeoplayer-wallpaper-resources.json",
        )
        self.assertEqual(
            guest_wrapper["safety_center_patch"]["receipt_path"],
            "provenance/guest/meomeoplayer-safety-center-patch.json",
        )
        self.assertEqual(
            guest_wrapper["safety_center_patch"]["source_hashes"]["safety-center-config"],
            hashlib.sha256(self.safety_center_config).hexdigest(),
        )
        image_root = output / "system-images/android-36/meomeo/arm64-v8a"
        self.assertEqual((image_root / "system.img").read_bytes(), b"system composite")
        self.assertEqual((image_root / "ramdisk.img").read_bytes(), b"ramdisk composite")
        self.assertEqual((image_root / "vendor.img").read_bytes(), b"vendor composite")
        self.assertEqual((image_root / "build.prop").read_text(encoding="utf-8"), "ro.product.name=meomeo\n")
        self.assertEqual((image_root / "data" / "seed.bin").read_bytes(), b"synthetic userdata seed")
        manifest = json.loads((output / "system.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["schema"], "meomeoplayer.managed-android-system.v1")
        self.assertEqual(manifest["copy_strategy"]["requested"], "byte-copy")
        self.assertEqual(manifest["copy_strategy"]["actual"]["large_regular_files"], "byte-copy")
        self.assertGreater(manifest["copy_strategy"]["regular_files"]["total"], 0)
        paths = {entry["path"] for entry in manifest["files"]}
        self.assertIn("emulator/libalias", paths)
        self.assertIn("system-images/android-36/meomeo/arm64-v8a/data/seed.bin", paths)
        self.assertNotIn("system.json", paths)
        symlink = next(entry for entry in manifest["files"] if entry["path"] == "emulator/libalias")
        self.assertEqual(symlink["kind"], "symlink")
        self.assertEqual(symlink["target"], "libhelper")

    @unittest.skipUnless(sys.platform == "darwin", "clonefile(2) is Darwin-only")
    def test_required_clone_is_write_isolated(self) -> None:
        module = self.load_packager_module()
        source = self.root / "large-source.bin"
        original = (b"immutable-clone-input\x00" * 100_000)
        self.assertGreaterEqual(len(original), module.CLONE_THRESHOLD_BYTES)
        source.write_bytes(original)
        source.chmod(0o640)
        destination = self.root / "clone-output.bin"
        report = module.new_copy_strategy_report(module.COPY_MODE_REQUIRED_CLONE)

        module.copy_one(
            source,
            destination,
            "synthetic large clone input",
            module.COPY_MODE_REQUIRED_CLONE,
            report,
        )

        self.assertEqual(destination.read_bytes(), original)
        self.assertNotEqual(destination.stat().st_ino, source.stat().st_ino)
        self.assertEqual(destination.stat().st_mode & 0o777, 0o640)
        with destination.open("r+b") as output:
            output.seek(4096)
            output.write(b"changed-only-in-clone")
        self.assertEqual(source.read_bytes(), original)
        self.assertEqual(report["regular_files"]["clonefile"], 1)
        self.assertEqual(report["regular_files"]["byte_copy"], 0)

    def test_required_clone_mode_propagates_through_packager_for_small_files(self) -> None:
        output = self.root / "required-clone-package"
        result = self.run_packager(output, "--copy-mode", "required-clone")
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads((output / "system.json").read_text(encoding="utf-8"))
        strategy = manifest["copy_strategy"]
        self.assertEqual(strategy["requested"], "required-clone")
        self.assertEqual(strategy["actual"]["large_regular_files"], "clonefile(2)")
        self.assertEqual(strategy["regular_files"]["clonefile"], 0)
        self.assertGreater(strategy["regular_files"]["byte_copy"], 0)

    @unittest.skipUnless(sys.platform == "darwin", "clonefile(2) is Darwin-only")
    def test_required_clone_rejects_unsupported_or_cross_device_without_fallback(self) -> None:
        module = self.load_packager_module()
        source = self.root / "large-source.bin"
        source.write_bytes(b"clone-required-source\x00" * 100_000)

        for suffix, reason in (("unsupported", "errno=95 (Operation not supported)"), ("cross-device", "errno=18 (Invalid cross-device link)")):
            destination = self.root / f"clone-output-{suffix}.bin"
            report = module.new_copy_strategy_report(module.COPY_MODE_REQUIRED_CLONE)
            with mock.patch.object(
                module,
                "invoke_clonefile",
                side_effect=module.PackagingError(
                    f"synthetic clonefile(2) failed: {reason}; required-clone does not fall back to byte-copy"
                ),
            ):
                with self.assertRaisesRegex(module.PackagingError, "does not fall back to byte-copy"):
                    module.copy_one(
                        source,
                        destination,
                        "synthetic required clone input",
                        module.COPY_MODE_REQUIRED_CLONE,
                        report,
                    )
            self.assertFalse(destination.exists())
            self.assertEqual(report["regular_files"]["clonefile"], 0)
            self.assertEqual(report["regular_files"]["byte_copy"], 0)

    def test_relocates_absolute_linux_guest_inputs_without_rewriting_raw_provenance(self) -> None:
        relocated, raw_bytes, remote_root = self.relocate_guest_inputs()
        output = self.root / "relocated-package"
        result = self.run_packager(
            output,
            "--guest-manifest", str(relocated / "meomeoplayer-manifest.lock.xml"),
            "--guest-source-hashes", str(relocated / "meomeoplayer-source.sha256"),
            "--guest-artifact-hashes", str(relocated / "meomeoplayer-artifacts.sha256"),
            "--guest-emulator-inputs", str(relocated / "meomeoplayer-emulator-inputs.sha256"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        raw_copy = output / "provenance/guest/aosp-build-provenance.txt"
        self.assertEqual(raw_copy.read_bytes(), raw_bytes)
        wrapper = json.loads((output / "provenance/guest/managed-guest-provenance.json").read_text(encoding="utf-8"))
        bindings = wrapper["input_bindings"]
        for role, filename in (
            ("manifest_lock", "meomeoplayer-manifest.lock.xml"),
            ("source_hashes", "meomeoplayer-source.sha256"),
            ("artifact_hashes", "meomeoplayer-artifacts.sha256"),
            ("emulator_inputs", "meomeoplayer-emulator-inputs.sha256"),
        ):
            self.assertEqual(bindings[role]["recorded_path"], f"{remote_root}/{filename}")
            self.assertEqual(bindings[role]["effective_path"], {
                "manifest_lock": "provenance/guest/aosp-manifest.lock.xml",
                "source_hashes": "provenance/guest/aosp-source.sha256",
                "artifact_hashes": "provenance/guest/aosp-artifacts.sha256",
                "emulator_inputs": "provenance/guest/aosp-emulator-inputs.sha256",
            }[role])
            self.assertEqual(bindings[role]["sha256"], digest(relocated / filename))
        self.assertEqual(
            (output / "system-images/android-36/meomeo/arm64-v8a/system.img").read_bytes(),
            b"system composite",
        )

    def test_accepts_typed_source_rows_emitted_by_guest_builder(self) -> None:
        spec = importlib.util.spec_from_file_location("package_meomeo_source_parser", SCRIPT)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        records = module.parse_guest_source_inventory(self.guest_source)
        self.assertEqual(
            set(records),
            {
                "overlay",
                "guest-home",
                "guest-root",
                "systemui",
                "safety-center-patch-script",
                "safety-center-patch-report",
                "safety-center-patch-report-export",
                "safety-center-config",
                "safety-center-strings",
                "goldfish-emu-img-zip-base",
                "goldfish-emu-img-zip-patched",
                "goldfish-emu-img-zip-patch",
            },
        )
        self.assertEqual(records["goldfish-emu-img-zip-base"], "d" * 64)

    def test_accepts_optional_gfxstream_source_rows_from_newer_guest_export(self) -> None:
        spec = importlib.util.spec_from_file_location("package_meomeo_optional_source_parser", SCRIPT)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        self.guest_source.write_text(
            self.guest_source.read_text(encoding="utf-8")
            + "gfxstream-bind-sync-patch " + "1" * 64
            + "  /srv/meomeoplayer/source/GuestOS/patches/new0009-colorbuffer-bind-sync-compatibility.patch\n"
            + "gfxstream-bind-sync-report " + "2" * 64
            + "  /srv/meomeoplayer/aosp-android-16/.meomeoplayer-gfxstream-bind-sync-patch.json\n"
            + "gfxstream-bind-sync-report-export " + "3" * 64
            + "  /srv/meomeoplayer/aosp-android-16/out/target/product/emu64a/meomeoplayer-gfxstream-bind-sync-patch.json\n",
            encoding="utf-8",
        )
        records = module.parse_guest_source_inventory(self.guest_source)
        self.assertEqual(records["gfxstream-bind-sync-patch"], "1" * 64)
        self.assertEqual(records["gfxstream-bind-sync-report"], "2" * 64)
        self.assertEqual(records["gfxstream-bind-sync-report-export"], "3" * 64)

    def test_accepts_optional_browser_source_row_when_browser_is_shipped(self) -> None:
        spec = importlib.util.spec_from_file_location("package_meomeo_browser_source_parser", SCRIPT)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        self.guest_source.write_text(
            self.guest_source.read_text(encoding="utf-8")
            + "guest-ui " + "5" * 64
            + "  /srv/meomeoplayer/source/GuestTools/MeoMeoUI\n"
            + "guest-browser " + "4" * 64
            + "  /srv/meomeoplayer/source/GuestTools/MeoMeoBrowser\n",
            encoding="utf-8",
        )
        records = module.parse_guest_source_inventory(self.guest_source)
        self.assertEqual(records["guest-ui"], "5" * 64)
        self.assertEqual(records["guest-browser"], "4" * 64)

    def test_rejects_unrecognized_guest_source_role(self) -> None:
        spec = importlib.util.spec_from_file_location("package_meomeo_strict_source_parser", SCRIPT)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        self.guest_source.write_text(
            self.guest_source.read_text(encoding="utf-8")
            + "arbitrary-role "
            + "1" * 64
            + " packages/modules/Permission/README.md\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(module.PackagingError, "guest source hashes has an invalid line"):
            module.parse_guest_source_inventory(self.guest_source)

    def test_rejects_typed_source_row_with_forged_goldfish_path(self) -> None:
        source = self.guest_source.read_text(encoding="utf-8")
        source = source.replace(
            "device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk@HEAD",
            "device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk@UNTRUSTED",
        )
        self.guest_source.write_text(source, encoding="utf-8")
        output = self.root / "forged-source-path-package"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unexpected goldfish-emu-img-zip-base path", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_explicit_inventory_with_wrong_role_basename(self) -> None:
        relocated, _raw_bytes, _remote_root = self.relocate_guest_inputs()
        output = self.root / "wrong-inventory-package"
        result = self.run_packager(
            output,
            "--guest-manifest", str(relocated / "meomeoplayer-manifest.lock.xml"),
            "--guest-source-hashes", str(relocated / "meomeoplayer-source.sha256"),
            # This is a real source inventory passed to the artifact role.
            "--guest-artifact-hashes", str(relocated / "meomeoplayer-source.sha256"),
            "--guest-emulator-inputs", str(relocated / "meomeoplayer-emulator-inputs.sha256"),
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("guest artifact hashes must use basename", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_explicit_artifact_inventory_with_wrong_content(self) -> None:
        relocated, _raw_bytes, _remote_root = self.relocate_guest_inputs()
        wrong_directory = self.root / "wrong-artifact-content"
        wrong_directory.mkdir()
        wrong_artifacts = wrong_directory / "meomeoplayer-artifacts.sha256"
        wrong_artifacts.write_bytes(self.guest_source.read_bytes())
        output = self.root / "wrong-content-package"
        result = self.run_packager(
            output,
            "--guest-manifest", str(relocated / "meomeoplayer-manifest.lock.xml"),
            "--guest-source-hashes", str(relocated / "meomeoplayer-source.sha256"),
            "--guest-artifact-hashes", str(wrong_artifacts),
            "--guest-emulator-inputs", str(relocated / "meomeoplayer-emulator-inputs.sha256"),
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("guest artifact hashes has an invalid hash line", result.stderr)
        self.assertFalse(output.exists())

    def test_consumes_final_emulator_layout_and_separate_input_inventory(self) -> None:
        emulator_root = self.product / "emulator" / "arm64-v8a"
        emulator_root.mkdir(parents=True)
        for name, data in {
            "kernel-ranchu": b"canonical kernel",
            "ramdisk.img": b"canonical ramdisk",
            "system.img": b"canonical composite system",
            "vendor.img": b"canonical composite vendor",
            "VerifiedBootParams.textproto": b"canonical verified boot params",
            "advancedFeatures.ini": b"[canonical]\n",
            "encryptionkey.img": b"canonical encryption key",
            "kernel_cmdline.txt": b"canonical console=ttyS0",
            "build.prop": (
                b"ro.product.name=canonical-meomeo\n"
                b"ro.build.version.sdk=36\n"
                b"ro.build.version.sdk_full=36.1\n"
            ),
            "NOTICE.txt": b"canonical notice",
            "source.properties": (
                b"Pkg.Desc=Android SDK System Image\n"
                b"Pkg.UserSrc=false\n"
                b"Pkg.Revision=1\n"
                b"AndroidVersion.ApiLevel=36.1\n"
                b"AndroidVersion.ExtensionLevel=20\n"
                b"SystemImage.Abi=arm64-v8a\n"
                b"SystemImage.GpuSupport=true\n"
                b"SystemImage.TagId=default\n"
                b"SystemImage.TagDisplay=Default Android System Image\n"
            ),
        }.items():
            (emulator_root / name).write_bytes(data)
        (emulator_root / "data").mkdir()
        (emulator_root / "data" / "seed.bin").write_bytes(b"canonical userdata seed")
        self.emulator_inputs = self.product / "meomeoplayer-emulator-inputs.sha256"
        lines = []
        for path in sorted(emulator_root.rglob("*")):
            if path.is_file() and not path.is_symlink():
                relative = "./arm64-v8a/" + path.relative_to(emulator_root).as_posix()
                # The final builder currently writes the same sha256sum line
                # twice; the parser accepts identical duplicates and rejects
                # conflicting ones.
                lines.extend([f"{digest(path)}  {relative}\n"] * 2)
        self.emulator_inputs.write_text("".join(lines), encoding="utf-8")

        relocated, _raw_bytes, _remote_root = self.relocate_guest_inputs()
        output = self.root / "canonical-package"
        result = self.run_packager(
            output,
            "--guest-manifest", str(relocated / "meomeoplayer-manifest.lock.xml"),
            "--guest-source-hashes", str(relocated / "meomeoplayer-source.sha256"),
            "--guest-artifact-hashes", str(relocated / "meomeoplayer-artifacts.sha256"),
            "--guest-emulator-inputs", str(relocated / "meomeoplayer-emulator-inputs.sha256"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        image_root = output / "system-images/android-36/meomeo/arm64-v8a"
        self.assertEqual((image_root / "system.img").read_bytes(), b"canonical composite system")
        self.assertEqual((image_root / "vendor.img").read_bytes(), b"canonical composite vendor")
        self.assertEqual((image_root / "userdata.img").read_bytes(), b"userdata")
        self.assertEqual(
            (image_root / "build.prop").read_bytes(),
            (
                b"ro.product.name=canonical-meomeo\n"
                b"ro.build.version.sdk=36\n"
                b"ro.build.version.sdk_full=36.1\n"
            ),
        )
        self.assertEqual((image_root / "data/seed.bin").read_bytes(), b"canonical userdata seed")
        source_properties = (image_root / "source.properties").read_text(encoding="utf-8")
        self.assertIn("Pkg.Path=system-images;android-36;meomeo;arm64-v8a", source_properties)
        self.assertIn("SystemImage.TagId=meomeo", source_properties)
        self.assertIn("Pkg.Desc=MeoMeoPlayer Android 16 ARM64", source_properties)
        self.assertIn("AndroidVersion.ApiLevel=36.1", source_properties)
        self.assertIn("AndroidVersion.ExtensionLevel=20", source_properties)
        self.assertNotIn("SystemImage.TagId=default", source_properties)
        self.assertTrue((output / "provenance/guest/aosp-emulator-inputs.sha256").is_file())
        wrapper = json.loads((output / "provenance/guest/managed-guest-provenance.json").read_text(encoding="utf-8"))
        self.assertEqual(wrapper["emulator_inputs_path"], "provenance/guest/aosp-emulator-inputs.sha256")
        self.assertEqual(wrapper["image_format"], "aosp-emulator-export")
        self.assertEqual(wrapper["images"]["system"]["format"], "aosp-emulator-export")

    def test_rejects_unknown_api_major_or_minor_in_source_properties(self) -> None:
        spec = importlib.util.spec_from_file_location("package_meomeo_api_validation", SCRIPT)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        source = self.root / "api-source.properties"
        source.write_text(
            "SystemImage.Abi=arm64-v8a\n"
            "AndroidVersion.ApiLevel=36.1\n"
            "SystemImage.TagId=default\n",
            encoding="utf-8",
        )
        build = self.root / "api-build.prop"
        build.write_text(
            "ro.build.version.sdk=36\n"
            "ro.build.version.sdk_full=36.1\n",
            encoding="utf-8",
        )
        module.validate_source_properties_input(source, "API test source.properties", build)

        source.write_text(source.read_text(encoding="utf-8").replace("36.1", "36.2"), encoding="utf-8")
        with self.assertRaisesRegex(module.PackagingError, "does not match the full SDK API"):
            module.validate_source_properties_input(source, "API test source.properties", build)

        source.write_text(source.read_text(encoding="utf-8").replace("36.2", "37.1"), encoding="utf-8")
        with self.assertRaisesRegex(module.PackagingError, "major must be 36"):
            module.validate_source_properties_input(source, "API test source.properties", build)

    def test_rejects_raw_product_without_composite_images(self) -> None:
        (self.product / "ramdisk-qemu.img").unlink()
        (self.product / "system-qemu.img").unlink()
        (self.product / "system.img").write_bytes(b"raw sdk-like system")
        output = self.root / "should-not-exist"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output.exists())
        self.assertIn("system-qemu.img", result.stderr)

    def test_rejects_missing_canonical_boot_support_input(self) -> None:
        (self.product / "advancedFeatures.ini").unlink()
        output = self.root / "should-not-exist"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("advanced_features", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_sdk_named_guest_root(self) -> None:
        (self.product / "ramdisk-qemu.img").unlink()
        (self.product / "system-qemu.img").unlink()
        sdk = self.root / "system-images" / "android-36" / "google_apis" / "arm64-v8a"
        sdk.mkdir(parents=True)
        (sdk / "system-qemu.img").write_bytes(b"wrong")
        output = self.root / "should-not-exist"
        result = self.run_packager(output, "--emulator-format-root", str(sdk))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SDK", result.stderr)

    def test_google_bundle_is_recorded_only_after_guest_prebake_provenance(self) -> None:
        output = self.root / "google-package"
        result = self.run_packager(output)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((output / "google-bundle").exists())
        google_record = json.loads((output / "provenance/guest/managed-guest-provenance.json").read_text(encoding="utf-8"))["google_bundle_input"]
        self.assertEqual(google_record["source_sha256"], digest(self.google_bundle))
        self.assertFalse(google_record["runtime_injected"])
        wrapper = json.loads((output / "provenance/guest/managed-guest-provenance.json").read_text(encoding="utf-8"))
        self.assertEqual(wrapper["google_bundle_status"], "PREBAKED_IN_GUEST")
        self.assertEqual(wrapper["google_bundle_sha256"], digest(self.google_bundle))
        self.assertEqual(wrapper["root_service"], "meomeorootd")
        self.assertEqual(wrapper["root_client"], "su")
        manifest = json.loads((output / "system.json").read_text(encoding="utf-8"))
        self.assertIn("provenance/guest/managed-guest-provenance.json", {entry["path"] for entry in manifest["files"]})

    def test_google_bundle_is_required_for_normal_package(self) -> None:
        output = self.root / "should-not-exist"
        result = self.run_packager(output, include_google=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--google-bundle", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_without_compiled_app_resource_proof(self) -> None:
        self.app_resources.unlink()
        output = self.root / "missing-app-resource-proof"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("guest APK resource proof", result.stderr)
        self.assertFalse(output.exists())

    def test_accepts_legacy_guest_lineage_without_wallpaper_proof(self) -> None:
        provenance = self.guest_provenance.read_text(encoding="utf-8")
        provenance = "\n".join(
            line
            for line in provenance.splitlines()
            if not line.startswith("wallpaper_resources=")
            and not line.startswith("wallpaper_resources_sha256=")
        ) + "\n"
        self.guest_provenance.write_text(provenance, encoding="utf-8")
        output = self.root / "legacy-without-wallpaper-proof"
        result = self.run_packager(output)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(
            (output / "provenance/guest/meomeoplayer-wallpaper-resources.json").exists()
        )
        wrapper = json.loads(
            (output / "provenance/guest/managed-guest-provenance.json").read_text(encoding="utf-8")
        )
        self.assertNotIn("wallpaper_resources_path", wrapper)
        self.assertNotIn("wallpaper_resources", wrapper["input_bindings"])

    def test_rejects_wallpaper_proof_when_provenance_digest_is_tampered(self) -> None:
        provenance = self.guest_provenance.read_text(encoding="utf-8")
        provenance = "\n".join(
            f"wallpaper_resources_sha256={'f' * 64}" if line.startswith("wallpaper_resources_sha256=") else line
            for line in provenance.splitlines()
        ) + "\n"
        self.guest_provenance.write_text(provenance, encoding="utf-8")
        output = self.root / "tampered-wallpaper-proof"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("default-wallpaper resource proof SHA-256 mismatch", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_wallpaper_proof_without_static_android_rro_contract(self) -> None:
        def remove_rro_contract(value) -> None:
            value["compiled"]["overlay_target_package"] = "com.example.other"

        self.update_wallpaper_resource_proof(remove_rro_contract)
        output = self.root / "invalid-wallpaper-rro-contract"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("compiled framework RRO does not target android", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_wallpaper_proof_with_unverified_qualifier_mapping(self) -> None:
        def corrupt_qualifier_mapping(value) -> None:
            value["compiled"]["qualifier_lookups"]["sw600dp-nodpi"]["resolved_path"] = (
                "res/drawable-nodpi-v4/default_wallpaper.xml"
            )

        self.update_wallpaper_resource_proof(corrupt_qualifier_mapping)
        output = self.root / "invalid-wallpaper-qualifier-mapping"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("offline lookup sw600dp-nodpi resolved unexpectedly", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_missing_root_adaptive_resource(self) -> None:
        def remove_root_adaptive_icon(value) -> None:
            value["apps"]["root"]["compiled_resources"].remove("mipmap/ic_launcher")

        self.update_app_resource_proof(remove_root_adaptive_icon)
        output = self.root / "missing-root-adaptive-resource"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("root compiled resource IDs are incomplete", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_missing_home_adaptive_resource(self) -> None:
        self.use_current_app_resource_contract()

        def remove_home_adaptive_icon(value) -> None:
            value["apps"]["home"]["compiled_resources"].remove(
                "drawable/ic_home_foreground"
            )

        self.update_app_resource_proof(remove_home_adaptive_icon)
        output = self.root / "missing-home-adaptive-resource"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("home compiled resource IDs are incomplete", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_missing_home_adaptive_payload(self) -> None:
        self.use_current_app_resource_contract()

        def remove_home_adaptive_payload(value) -> None:
            del value["apps"]["home"]["payload_entries"][
                "drawable/ic_home_foreground"
            ]

        self.update_app_resource_proof(remove_home_adaptive_payload)
        output = self.root / "missing-home-adaptive-payload"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("home is missing payload for drawable/ic_home_foreground", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_missing_home_adaptive_background_resource(self) -> None:
        self.use_current_app_resource_contract()

        def remove_home_adaptive_background(value) -> None:
            value["apps"]["home"]["compiled_resources"].remove(
                "color/meomeo_home_icon_background"
            )

        self.update_app_resource_proof(remove_home_adaptive_background)
        output = self.root / "missing-home-adaptive-background-resource"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("home compiled resource IDs are incomplete", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_missing_root_adaptive_payload(self) -> None:
        def remove_root_adaptive_payload(value) -> None:
            del value["apps"]["root"]["payload_entries"]["mipmap/ic_launcher"]

        self.update_app_resource_proof(remove_root_adaptive_payload)
        output = self.root / "missing-root-adaptive-payload"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("root is missing payload for mipmap/ic_launcher", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_missing_root_notification_resource(self) -> None:
        def remove_root_notification_icon(value) -> None:
            value["apps"]["root"]["compiled_resources"].remove(
                "drawable/phosphor_shield_check_bold"
            )

        self.update_app_resource_proof(remove_root_notification_icon)
        output = self.root / "missing-root-notification-resource"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("root compiled resource IDs are incomplete", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_missing_root_notification_payload(self) -> None:
        def remove_root_notification_payload(value) -> None:
            del value["apps"]["root"]["payload_entries"][
                "drawable/phosphor_shield_check_bold"
            ]

        self.update_app_resource_proof(remove_root_notification_payload)
        output = self.root / "missing-root-notification-payload"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "root is missing payload for drawable/phosphor_shield_check_bold",
            result.stderr,
        )
        self.assertFalse(output.exists())

    def test_rejects_guest_export_with_stale_home_root_versions(self) -> None:
        def downgrade_app_versions(value) -> None:
            value["apps"]["home"]["version_code"] = 2026102102
            value["apps"]["home"]["version_name"] = "0.9.1"
            value["apps"]["root"]["version_code"] = 2026102102
            value["apps"]["root"]["version_name"] = "0.5.1"

        self.update_app_resource_proof(downgrade_app_versions)
        output = self.root / "stale-home-root-versions"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("package/version/activity does not match the export contract", result.stderr)
        self.assertFalse(output.exists())

    def test_accepts_current_home_0916_source_manifest_profile(self) -> None:
        self.use_current_app_resource_contract()
        output = self.root / "current-home-0915"
        result = self.run_packager(output)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_current_profile_with_wrong_home_version(self) -> None:
        self.use_current_app_resource_contract()

        def downgrade_home_only(value) -> None:
            value["apps"]["home"]["version_code"] = 2026102314
            value["apps"]["home"]["version_name"] = "0.9.13"

        self.update_app_resource_proof(downgrade_home_only)
        output = self.root / "wrong-current-home-version"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("package/version/activity does not match the export contract", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_current_profile_with_tampered_home_manifest_hash(self) -> None:
        self.use_current_app_resource_contract()

        def tamper_home_manifest_hash(value) -> None:
            value["source_contracts"]["home"]["manifest_sha256"] = "f" * 64

        self.update_app_resource_proof(tamper_home_manifest_hash)
        output = self.root / "tampered-current-home-manifest"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("manifest SHA-256 does not match", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_safety_center_receipt_when_resource_hash_is_tampered(self) -> None:
        receipt = json.loads(self.safety_center_receipt.read_text(encoding="utf-8"))
        receipt["source"][0]["patched_sha256"] = "f" * 64
        self.safety_center_receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        output = self.root / "tampered-safety-center-receipt"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Safety Center patch receipt", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_legacy_adb_only_root_provenance(self) -> None:
        provenance = self.guest_provenance.read_text(encoding="utf-8")
        provenance = provenance.replace(
            "root=meomeorootd plus app-facing su; consent property persist.meomeo.root.enabled\n",
            "root=developer adb root via userdebug; app-facing su is not configured\n",
        )
        self.guest_provenance.write_text(provenance, encoding="utf-8")
        output = self.root / "should-not-exist"
        result = self.run_packager(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("meomeorootd", result.stderr)
        self.assertFalse(output.exists())

    def test_development_without_google_is_explicit_and_marked(self) -> None:
        # A no-Google engineering export must carry an honest raw provenance
        # status as well.  It must not reuse a PREBAKED_IN_GUEST claim whose
        # input hash is absent from this invocation.
        provenance = self.guest_provenance.read_text(encoding="utf-8")
        provenance = provenance.replace(
            "google_bundle_status=PREBAKED_IN_GUEST\n"
            f"google_bundle_sha256={digest(self.google_bundle)}\n",
            "google_bundle_status=NOT_PROVIDED\n",
        )
        provenance = provenance.replace("play_store=prebaked in guest\n", "play_store=not included\n")
        self.guest_provenance.write_text(provenance, encoding="utf-8")
        output = self.root / "development-package"
        result = self.run_packager(output, "--development-without-google", include_google=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        wrapper = json.loads((output / "provenance/guest/managed-guest-provenance.json").read_text(encoding="utf-8"))
        self.assertEqual(wrapper["google_bundle_status"], "NOT_PROVIDED")
        self.assertIsNone(wrapper["google_bundle_sha256"])
        self.assertTrue(wrapper["development_without_google"])

    def test_aosp_only_audit_binds_to_selected_image_inputs(self) -> None:
        """An old audit cannot bless a refreshed canonical image selection."""
        module = self.load_packager_module()
        emulator_root = self.root / "aosp-emulator-export"
        emulator_root.mkdir()
        emulator_files = {
            "kernel-ranchu": b"canonical kernel",
            "ramdisk.img": b"canonical ramdisk",
            "system.img": b"canonical system",
            "vendor.img": b"canonical vendor",
            "VerifiedBootParams.textproto": b"canonical verified boot",
            "advancedFeatures.ini": b"[features]\n",
            "encryptionkey.img": b"canonical encryption key",
            "kernel_cmdline.txt": b"console=ttyS0",
            "build.prop": b"ro.product.name=meomeo\nro.build.version.sdk=36\n",
            "NOTICE.txt": b"canonical notice",
        }
        for filename, contents in emulator_files.items():
            (emulator_root / filename).write_bytes(contents)
        (emulator_root / "source.properties").write_text(
            "Pkg.Desc=MeoMeoPlayer Android 16 ARM64\n"
            "Pkg.Path=system-images;android-36;meomeo;arm64-v8a\n"
            "SystemImage.Abi=arm64-v8a\n"
            "SystemImage.TagId=meomeo\n"
            "AndroidVersion.ApiLevel=36\n",
            encoding="utf-8",
        )
        data_root = emulator_root / "data"
        data_root.mkdir()
        (data_root / "seed.bin").write_bytes(b"canonical userdata seed")
        emulator_hashes = {
            filename: digest(emulator_root / filename)
            for filename in emulator_files
        }
        emulator_hashes["data/seed.bin"] = digest(data_root / "seed.bin")
        artifact_hashes = module.parse_hash_inventory(
            self.guest_artifacts, "guest artifact hashes"
        )
        images = module.image_inputs(
            self.product,
            artifact_hashes,
            None,
            digest(self.guest_provenance),
            emulator_root,
            emulator_hashes,
        )
        boot_inputs = module.hard_boot_inputs(
            self.product,
            artifact_hashes,
            None,
            emulator_root,
            emulator_hashes,
        )
        selected = module._selected_guest_image_records(images, boot_inputs)
        audit_path = self.root / module.AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME
        audit_path.write_text(
            json.dumps(
                {
                    "schema": module.AOSP_ONLY_DISTRIBUTION_AUDIT_SCHEMA,
                    "status": "PASSED",
                    "distribution_mode": "AOSP_ONLY",
                    "google_bundle_status": "EXCLUDED_FROM_BUILD",
                    "google_bundle_sha256": None,
                    "clean_source_checkout": True,
                    "no_google_apks": True,
                    "no_google_userdata": True,
                    "no_userdata_accounts": True,
                    "google_apk_count": 0,
                    "userdata_account_count": 0,
                    "google_package_names": [],
                    "source_revision": "android-16.0.0_r4",
                    "source_tree_sha256": "1" * 64,
                    "raw_build_provenance_sha256": digest(self.guest_provenance),
                    "source_hashes_sha256": digest(self.guest_source),
                    "artifact_hashes_sha256": digest(self.guest_artifacts),
                    "guest_image_files": [
                        {"path": path, "sha256": selected[path]}
                        for path in sorted(selected)
                    ],
                },
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        module.require_aosp_only_distribution_audit(
            self.product,
            audit_path,
            {},
            self.guest_provenance,
            self.guest_source,
            self.guest_artifacts,
            images,
            boot_inputs,
        )

        # A refreshed emulator inventory can make image_inputs accept a new
        # file.  The old audit must still reject that selected file before the
        # package staging tree is created.
        (emulator_root / "system.img").write_bytes(b"refreshed canonical system")
        emulator_hashes["system.img"] = digest(emulator_root / "system.img")
        refreshed_images = module.image_inputs(
            self.product,
            artifact_hashes,
            None,
            digest(self.guest_provenance),
            emulator_root,
            emulator_hashes,
        )
        refreshed_boot_inputs = module.hard_boot_inputs(
            self.product,
            artifact_hashes,
            None,
            emulator_root,
            emulator_hashes,
        )
        with self.assertRaisesRegex(
            module.PackagingError,
            "does not match the selected package input",
        ):
            module.require_aosp_only_distribution_audit(
                self.product,
                audit_path,
                {},
                self.guest_provenance,
                self.guest_source,
                self.guest_artifacts,
                refreshed_images,
                refreshed_boot_inputs,
            )

    def test_accepts_only_explicitly_prevalidated_emulator_format_root(self) -> None:
        (self.product / "ramdisk-qemu.img").unlink()
        (self.product / "system-qemu.img").unlink()
        (self.product / "system.img").write_bytes(b"raw product image retained beside explicit export")
        format_root = self.root / "exported-emulator-format"
        format_root.mkdir()
        image_files = {}
        for role, filename, data in (
            ("kernel", "kernel-ranchu", b"exported kernel"),
            ("ramdisk", "ramdisk.img", b"exported ramdisk"),
            ("system", "system.img", b"exported composite system"),
            ("vendor", "vendor.img", b"exported composite vendor"),
            ("userdata", "userdata.img", b"exported userdata"),
        ):
            path = format_root / filename
            path.write_bytes(data)
            image_files[role] = {"path": filename, "sha256": digest(path)}
        for filename, data in (
            ("VerifiedBootParams.textproto", b"exported verified boot params"),
            ("advancedFeatures.ini", b"[features]\n"),
            ("encryptionkey.img", b"exported encryption key"),
            ("kernel_cmdline.txt", b"console=ttyS0"),
            (
                "build.prop",
                b"ro.product.name=meomeo\n"
                b"ro.build.version.sdk=36\n"
                b"ro.build.version.sdk_full=36.1\n",
            ),
            ("NOTICE.txt", b"exported notice"),
        ):
            (format_root / filename).write_bytes(data)
        (format_root / "data").mkdir()
        (format_root / "data" / "seed.bin").write_bytes(b"exported userdata seed")
        boot_inputs = {}
        for role, filename in (
            ("verified_boot_params", "VerifiedBootParams.textproto"),
            ("advanced_features", "advancedFeatures.ini"),
            ("encryption_key", "encryptionkey.img"),
            ("kernel_cmdline", "kernel_cmdline.txt"),
            ("build_properties", "build.prop"),
            ("notice", "NOTICE.txt"),
        ):
            boot_inputs[role] = {"path": filename, "sha256": digest(format_root / filename)}
        boot_inputs["data"] = {"path": "data", "sha256": self._tree_digest(format_root / "data"), "entry_count": 1}
        (format_root / "emulator-format-provenance.json").write_text(
            json.dumps({
                "schema": "meomeoplayer.emulator-format-provenance.v1",
                "status": "passed",
                "product": "MeoMeoPlayer",
                "origin": "aosp_meomeo_product",
                "guest_provenance_sha256": digest(self.guest_provenance),
                "images": image_files,
                "boot_inputs": boot_inputs,
            }) + "\n",
            encoding="utf-8",
        )
        # A prevalidated composite root must carry its own boot support.  The
        # product output still has a same-named file, so a packager that
        # falls back to PRODUCT_OUT would accidentally build a hybrid image.
        format_support = (format_root / "advancedFeatures.ini").read_bytes()
        (format_root / "advancedFeatures.ini").unlink()
        missing_support_output = self.root / "prevalidated-missing-support"
        missing_support_result = self.run_packager(
            missing_support_output,
            "--emulator-format-root", str(format_root),
        )
        self.assertNotEqual(missing_support_result.returncode, 0)
        self.assertIn("advanced_features", missing_support_result.stderr)
        self.assertFalse(missing_support_output.exists())
        (format_root / "advancedFeatures.ini").write_bytes(format_support)

        output = self.root / "prevalidated-package"
        result = self.run_packager(output, "--emulator-format-root", str(format_root))
        self.assertEqual(result.returncode, 0, result.stderr)
        image_root = output / "system-images/android-36/meomeo/arm64-v8a"
        self.assertEqual((image_root / "system.img").read_bytes(), b"exported composite system")
        self.assertIn("AndroidVersion.ApiLevel=36.1", (image_root / "source.properties").read_text(encoding="utf-8"))

    def test_cleans_private_staging_after_post_marker_failure(self) -> None:
        """A failure after inventory ownership handoff must not leave images behind."""
        spec = importlib.util.spec_from_file_location("package_meomeo_system_test_module", SCRIPT)
        self.assertIsNotNone(spec)
        self.assertIsNotNone(spec.loader)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        output = self.root / "post-marker-failure"
        arguments = module.parse_args([
            "--engine-receipt", str(self.receipt),
            "--guest-product-out", str(self.product),
            "--platform-tools", str(self.platform_tools),
            "--google-bundle", str(self.google_bundle),
            "--output", str(output),
            "--release-id", "synthetic-release",
        ])

        def fail_inventory(_staging: Path) -> list[dict[str, object]]:
            raise module.PackagingError("synthetic inventory failure")

        module.inventory = fail_inventory
        with self.assertRaises(module.PackagingError):
            module.package(arguments)
        self.assertFalse(output.exists())
        self.assertEqual(list(self.root.glob(".post-marker-failure.*.staging")), [])
        self.assertEqual(list(self.root.glob(".post-marker-failure.packaging.lock")), [])

    def test_reuses_only_validated_host_layer_and_preserves_its_provenance_bytes(self) -> None:
        host_package = self.root / "validated-host-package"
        first = self.run_packager(host_package)
        self.assertEqual(first.returncode, 0, first.stderr)

        packager = self.load_packager_module()
        validator = packager.load_managed_package_validator()
        before = validator.validate_package(host_package, "host fixture")
        before_snapshot = packager.managed_host_snapshot(before)
        host_provenance = (host_package / "provenance/host/managed-host-provenance.json").read_bytes()
        host_manifest_binding = before["manifest"]["host_source_provenance"]
        host_tree = packager.non_guest_inventory(before["inventory"])

        output = self.root / "fresh-guest-with-reused-host"
        result = self.run_packager_from_host_system(
            host_package,
            output,
            "--release-id", "fresh-managed-release",
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        after = validator.validate_package(output, "fresh package")
        self.assertEqual(packager.non_guest_inventory(after["inventory"]), host_tree)
        self.assertEqual(
            (output / "provenance/host/managed-host-provenance.json").read_bytes(),
            host_provenance,
        )
        self.assertEqual(after["manifest"]["host_source_provenance"], host_manifest_binding)
        self.assertEqual(
            (output / "emulator/emulator").read_bytes(),
            (host_package / "emulator/emulator").read_bytes(),
        )
        self.assertEqual(
            os.readlink(output / "emulator/libalias"),
            os.readlink(host_package / "emulator/libalias"),
        )
        self.assertEqual(
            (output / "platform-tools/adb").read_bytes(),
            (host_package / "platform-tools/adb").read_bytes(),
        )
        self.assertEqual(
            packager.managed_host_snapshot(
                validator.validate_package(host_package, "unchanged host fixture")
            ),
            before_snapshot,
        )
        self.assertEqual(after["manifest_release_id"], "fresh-managed-release")

    def test_host_system_mode_fails_closed_on_invalid_package_and_preserves_engine_receipt_mode(self) -> None:
        host_package = self.root / "tampered-host-package"
        first = self.run_packager(host_package)
        self.assertEqual(first.returncode, 0, first.stderr)
        engine = host_package / "emulator/emulator"
        engine.write_bytes(b"tampered host engine")

        output = self.root / "invalid-host-output"
        result = self.run_packager_from_host_system(host_package, output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("managed-package validation", result.stderr)
        self.assertFalse(output.exists())

        legacy_output = self.root / "legacy-engine-receipt-output"
        legacy_result = self.run_packager(legacy_output)
        self.assertEqual(legacy_result.returncode, 0, legacy_result.stderr)
        self.assertTrue((legacy_output / "provenance/host/engine-receipt.json").is_file())

    def test_post_publish_validation_failure_removes_this_invocations_package(self) -> None:
        host_package = self.root / "rollback-host-package"
        first = self.run_packager(host_package)
        self.assertEqual(first.returncode, 0, first.stderr)

        module = self.load_packager_module()
        validator = module.load_managed_package_validator()

        class RejectPublishedPackage:
            def validate_package(self, path: Path, label: str):
                info = validator.validate_package(path, label)
                if label == "published managed package":
                    raise RuntimeError("synthetic post-publish rejection")
                return info

        module.load_managed_package_validator = lambda: RejectPublishedPackage()
        output = self.root / "post-publish-invalid-output"
        arguments = module.parse_args([
            "--host-system", str(host_package),
            "--guest-product-out", str(self.product),
            "--google-bundle", str(self.google_bundle),
            "--output", str(output),
            "--release-id", "post-publish-invalid",
        ])
        with self.assertRaisesRegex(
            module.PackagingError,
            "synthetic post-publish rejection; the invalid published output was removed",
        ):
            module.package(arguments)
        self.assertFalse(output.exists())

    def test_post_publish_rollback_preserves_a_replacement_output_path(self) -> None:
        host_package = self.root / "rollback-replacement-host-package"
        first = self.run_packager(host_package)
        self.assertEqual(first.returncode, 0, first.stderr)

        module = self.load_packager_module()
        validator = module.load_managed_package_validator()
        output = self.root / "replaced-after-publish-output"
        displaced = self.root / "our-published-package-after-path-swap"

        class ReplacePublishedPathThenReject:
            def validate_package(self, path: Path, label: str):
                info = validator.validate_package(path, label)
                if label == "published managed package":
                    os.replace(path, displaced)
                    path.mkdir()
                    (path / "foreign-output-marker").write_text("preserve", encoding="utf-8")
                    raise RuntimeError("synthetic post-publish rejection")
                return info

        module.load_managed_package_validator = lambda: ReplacePublishedPathThenReject()
        arguments = module.parse_args([
            "--host-system", str(host_package),
            "--guest-product-out", str(self.product),
            "--google-bundle", str(self.google_bundle),
            "--output", str(output),
            "--release-id", "post-publish-replacement",
        ])
        with self.assertRaisesRegex(
            module.PackagingError,
            "synthetic post-publish rejection; the output path no longer identifies this invocation's published directory, so it was preserved",
        ):
            module.package(arguments)
        self.assertEqual(
            (output / "foreign-output-marker").read_text(encoding="utf-8"),
            "preserve",
        )
        self.assertTrue((displaced / "system.json").is_file())

    def test_host_guest_lineage_match_accepts_the_host_values_and_rejects_a_mismatch(self) -> None:
        packager = self.load_packager_module()
        host_info = {
            "guest_provenance": {
                "source_tag": "reviewed-android-variant",
                "manifest_commit": "a" * 40,
                "goldfish_commit": "b" * 40,
            }
        }
        guest_fields = dict(host_info["guest_provenance"])
        packager.validate_guest_host_family(host_info, guest_fields)
        guest_fields["goldfish_commit"] = "c" * 40
        with self.assertRaises(packager.PackagingError):
            packager.validate_guest_host_family(host_info, guest_fields)

    def test_host_system_and_engine_receipt_are_mutually_exclusive(self) -> None:
        packager = self.load_packager_module()
        with self.assertRaises(SystemExit):
            packager.parse_args([
                "--engine-receipt", str(self.receipt),
                "--host-system", str(self.root / "host-package"),
                "--guest-product-out", str(self.product),
            ])

    @staticmethod
    def _tree_digest(path: Path) -> str:
        records = [{
            "path": member.relative_to(path).as_posix(),
            "kind": "regular",
            "size": member.stat().st_size,
            "sha256": digest(member),
        } for member in sorted(path.rglob("*")) if member.is_file() and not member.is_symlink()]
        payload = json.dumps(sorted(records, key=lambda item: item["path"]), sort_keys=True, separators=(",", ":")).encode("utf-8")
        return hashlib.sha256(payload).hexdigest()


if __name__ == "__main__":
    unittest.main()
