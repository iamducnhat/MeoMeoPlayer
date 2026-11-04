#!/usr/bin/env python3
"""Focused gates for the Google-free AOSP distribution audit."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import stat
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "audit-aosp-distribution.py"


def load_module():
    spec = importlib.util.spec_from_file_location("audit_aosp_distribution", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit-aosp-distribution.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


MODULE = load_module()


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class AOSPDistributionAuditTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="meomeo-aosp-audit-")
        self.root = Path(self.temporary.name)
        self.aosp = self.root / "aosp"
        self.aosp.mkdir()
        self.source = self.aosp / "device" / "meomeo" / "meomeo_arm64"
        self.source.mkdir(parents=True)
        (self.source / "AndroidProducts.mk").write_text(
            "PRODUCT_MAKEFILES := meomeo\n", encoding="utf-8"
        )
        self.product = self.aosp / "out" / "target" / "product" / "emu64a"
        self.product.mkdir(parents=True)

        for partition in ("system", "product", "system_ext", "vendor"):
            (self.product / partition / "app" / "AospApp").mkdir(parents=True)
        # Android's PRODUCT_OUT uses absolute aliases below system for the
        # separately mounted product, system_ext, and vendor partitions. The
        # audit must bind those canonical roots once without treating the
        # harmless mount aliases as payload symlinks.
        for alias in ("product", "system_ext", "vendor"):
            (self.product / "system" / alias).symlink_to(f"/{alias}")
        (self.product / "system" / "lib64").mkdir(parents=True, exist_ok=True)
        (self.product / "system" / "lib64" / "libaosp.so").write_bytes(b"shared library")
        module_lib = (
            self.product
            / "system"
            / "app"
            / "AospApp"
            / "lib"
            / "arm64"
            / "libaosp.so"
        )
        module_lib.parent.mkdir(parents=True)
        module_lib.symlink_to("/system/lib64/libaosp.so")
        runtime_alias = self.product / "vendor" / "etc" / "displayconfig"
        runtime_alias.parent.mkdir(parents=True, exist_ok=True)
        runtime_alias.symlink_to("/data/system/displayconfig")
        (self.product / "system" / "app" / "AospApp" / "AospApp.apk").write_bytes(
            b"aosp system apk"
        )
        (self.product / "product" / "app" / "AospApp" / "AospApp.apk").write_bytes(
            b"aosp product apk"
        )
        (
            self.product
            / "system_ext"
            / "app"
            / "AospApp"
            / "AospApp.apk"
        ).write_bytes(b"aosp system ext apk")
        (self.product / "vendor" / "app" / "AospApp" / "AospApp.apk").write_bytes(
            b"aosp vendor apk"
        )

        self.emulator = self.product / "emulator" / "arm64-v8a"
        self.emulator.mkdir(parents=True)
        for name in (
            "kernel-ranchu",
            "ramdisk.img",
            "system.img",
            "vendor.img",
            "VerifiedBootParams.textproto",
            "advancedFeatures.ini",
            "encryptionkey.img",
            "kernel_cmdline.txt",
            "build.prop",
            "NOTICE.txt",
            "source.properties",
        ):
            (self.emulator / name).write_bytes(name.encode("utf-8"))
        (self.emulator / "data").mkdir()
        (self.emulator / "data" / "empty_data_disk").write_bytes(b"factory seed")

        # An ext4 magic at the conventional superblock offset exercises the
        # raw-image debugfs path without requiring a real multi-hundred-MB
        # filesystem fixture.
        userdata_bytes = bytearray(0x43A)
        userdata_bytes[0x438:0x43A] = b"\x53\xef"
        self.userdata = self.product / "userdata.img"
        self.userdata.write_bytes(userdata_bytes)

        self.raw = self.product / "meomeoplayer-provenance.txt"
        self.raw.write_text(
            "status=BUILT_NOT_BOOT_VERIFIED\n"
            "source_tag=android-16.0.0_r4\n"
            "manifest_commit=" + "1" * 40 + "\n"
            "google_bundle_status=EXCLUDED_FROM_BUILD\n"
            "distribution_mode=AOSP_ONLY\n"
            "play_store=not included\n",
            encoding="utf-8",
        )
        self.source_inventory = self.product / "meomeoplayer-source.sha256"
        self.source_inventory.write_text(
            "overlay " + "a" * 64 + "  GuestOS/device/meomeo/meomeo_arm64\n"
            "guest-home " + "b" * 64 + "  GuestOS/provenance.json\n"
            "guest-root " + "c" * 64 + "  GuestTools/provenance.json\n",
            encoding="utf-8",
        )
        self.artifact_inventory = self.product / "meomeoplayer-artifacts.sha256"
        self.artifact_inventory.write_text(
            f"{digest(self.userdata)}  {self.userdata}\n", encoding="utf-8"
        )
        self.emulator_inventory = self.product / "meomeoplayer-emulator-inputs.sha256"
        lines = []
        for path in sorted(self.emulator.rglob("*")):
            if path.is_file():
                lines.append(
                    f"{digest(path)}  ./arm64-v8a/"
                    f"{path.relative_to(self.emulator).as_posix()}\n"
                )
        self.emulator_inventory.write_text("".join(lines), encoding="utf-8")

        self.aapt2 = self._tool(
            "aapt2",
            """#!/bin/sh
case "$3" in
  *GmsCore.apk) package=com.google.android.gms ;;
  *Phonesky.apk) package=com.android.vending ;;
  *) package=dev.meomeoplayer.aosp ;;
esac
printf "package: name='%s' versionCode='1'\\n" "$package"
""",
        )
        self.debugfs = self._tool(
            "debugfs",
            """#!/bin/sh
set -eu
case "$2" in
  *"/system_ce/0")
    printf '/17/100644/0/0/accounts_ce.db/1/\\n'
    ;;
  *"/system_ce")
    printf '/16/040755/0/0/.//\\n'
    printf '/2/040755/0/0/..//\\n'
    printf '/17/040755/0/0/0//\\n'
    ;;
  *)
    printf '/2/040755/0/0/.//\\n'
    printf '/2/040755/0/0/..//\\n'
    printf '/12/100644/0/0/empty_data_disk/0/\\n'
    # debugfs exposes ext4 preallocated empty directory slots as this exact
    # inode-zero record; other malformed records remain fatal.
    printf '/0/000000/0/0//0/\\n'
    ;;
esac
""",
        )
        self.simg2img = self._tool(
            "simg2img",
            """#!/bin/sh
set -eu
cp "$1" "$2"
""",
        )

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _tool(self, name: str, body: str) -> Path:
        path = self.root / name
        path.write_text(body, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        return path

    def audit(self, **overrides):
        arguments = {
            "aosp_root": self.aosp,
            "product_out": self.product,
            "raw_provenance": self.raw,
            "source_hashes": self.source_inventory,
            "artifact_hashes": self.artifact_inventory,
            "emulator_inputs": self.emulator_inventory,
            "aapt2": self.aapt2,
            "debugfs": self.debugfs,
            "simg2img": None,
            "output": self.root / "audit.json",
        }
        arguments.update(overrides)
        return MODULE.generate_audit(**arguments)

    def test_zero_google_positive_audit_binds_real_payloads(self) -> None:
        # A reviewed local AOSP patch outside the owned staging root is valid
        # input; the audit must not substitute a Git-pristine check for the
        # explicit no-Google staging boundary.
        patched_aosp_file = self.aosp / "frameworks" / "base" / "ReviewedPatch.java"
        patched_aosp_file.parent.mkdir(parents=True)
        patched_aosp_file.write_text("// reviewed local AOSP patch\n", encoding="utf-8")
        output = self.audit()
        payload = json.loads(output.read_text(encoding="utf-8"))

        self.assertEqual(payload["schema"], MODULE.SCHEMA)
        self.assertEqual(payload["status"], "PASSED")
        self.assertEqual(payload["distribution_mode"], "AOSP_ONLY")
        self.assertEqual(payload["google_bundle_status"], "EXCLUDED_FROM_BUILD")
        self.assertEqual(payload["source_build_mode"], "EXCLUDED_FROM_BUILD")
        self.assertIsNone(payload["google_bundle_sha256"])
        self.assertEqual(payload["google_package_names"], [])
        self.assertEqual(payload["google_apk_count"], 0)
        self.assertEqual(payload["userdata_account_count"], 0)
        self.assertTrue(payload["no_google_apks"])
        self.assertTrue(payload["no_google_userdata"])
        self.assertTrue(payload["no_userdata_accounts"])
        self.assertEqual(payload["userdata"]["simg2img_used"], False)
        self.assertEqual(payload["userdata"]["debugfs_directory_count"], 1)
        self.assertEqual(payload["userdata"]["debugfs_entry_count"], 1)
        self.assertTrue(
            any(
                item["path"].endswith("/data/empty_data_disk")
                for item in payload["guest_image_files"]
            )
        )
        self.assertTrue(
            any(
                item["path"].endswith("/userdata.img")
                for item in payload["guest_image_files"]
            )
        )
        self.assertEqual(payload["raw_build_provenance_sha256"], digest(self.raw))
        self.assertEqual(payload["source_hashes_sha256"], digest(self.source_inventory))
        self.assertEqual(
            payload["artifact_hashes_sha256"], digest(self.artifact_inventory)
        )
        self.assertEqual(payload["emulator_inputs_sha256"], digest(self.emulator_inventory))
        self.assertEqual(payload["source_inventory"]["record_count"], 3)
        self.assertEqual(len(payload["apk_inventory"]), 4)

    def test_source_inventory_keeps_distinct_typed_roles_for_one_path(self) -> None:
        path = "/srv/meomeoplayer/aosp-android-16/packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
        balance_role = "quickstep-landscape-recents-balance-source"
        diagnostics_role = "quickstep-landscape-recents-diagnostics-recents-source"
        inventory = self.root / "typed-source.sha256"
        inventory.write_text(
            f"{balance_role} {'a' * 64}  {path}\n"
            f"{diagnostics_role} {'b' * 64}  {path}\n",
            encoding="utf-8",
        )

        records = MODULE.parse_hash_inventory(
            inventory,
            "guest source inventory",
            typed_roles_are_distinct=True,
        )

        self.assertEqual(len(records), 2)
        self.assertEqual(records[(balance_role, path)].digest, "a" * 64)
        self.assertEqual(records[(diagnostics_role, path)].digest, "b" * 64)
        self.assertEqual(records[(balance_role, path)].role, balance_role)
        self.assertEqual(records[(diagnostics_role, path)].role, diagnostics_role)

    def test_source_inventory_rejects_conflicting_same_role_and_path(self) -> None:
        path = "/srv/meomeoplayer/aosp-android-16/packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
        role = "quickstep-landscape-recents-balance-source"
        inventory = self.root / "conflicting-typed-source.sha256"
        inventory.write_text(
            f"{role} {'a' * 64}  {path}\n"
            f"{role} {'b' * 64}  {path}\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(
            MODULE.AuditError,
            r"conflicting hashes for role .* at .*RecentsView\.java",
        ):
            MODULE.parse_hash_inventory(
                inventory,
                "guest source inventory",
                typed_roles_are_distinct=True,
            )

    def test_hash_inventory_preserves_exact_two_field_duplicate_compatibility(self) -> None:
        path = self.root / "artifact.bin"
        inventory = self.root / "repeated-artifacts.sha256"
        inventory.write_text(
            f"{'a' * 64}  {path}\n{'a' * 64}  {path}\n",
            encoding="utf-8",
        )

        records = MODULE.parse_hash_inventory(inventory, "guest artifact inventory")
        self.assertEqual(len(records), 1)

    def test_hash_inventory_rejects_conflicting_two_field_path(self) -> None:
        path = self.root / "artifact.bin"
        inventory = self.root / "conflicting-artifacts.sha256"
        inventory.write_text(
            f"{'a' * 64}  {path}\n{'b' * 64}  {path}\n",
            encoding="utf-8",
        )

        with self.assertRaisesRegex(MODULE.AuditError, r"conflicting hashes"):
            MODULE.parse_hash_inventory(inventory, "guest artifact inventory")

    def test_hash_inventory_rejects_unsafe_and_traversal_paths_in_both_modes(self) -> None:
        for typed_roles_are_distinct in (False, True):
            for raw_path, expected_error in (
                (r"GuestOS\\escape", "unsafe path"),
                ("GuestOS/../escape", "traversal path"),
            ):
                with self.subTest(
                    typed_roles_are_distinct=typed_roles_are_distinct,
                    raw_path=raw_path,
                ):
                    inventory = self.root / "unsafe.sha256"
                    if typed_roles_are_distinct:
                        line = f"source-role {'a' * 64}  {raw_path}\n"
                    else:
                        line = f"{'a' * 64}  {raw_path}\n"
                    inventory.write_text(line, encoding="utf-8")
                    with self.assertRaisesRegex(
                        MODULE.AuditError,
                        expected_error,
                    ):
                        MODULE.parse_hash_inventory(
                            inventory,
                            "guest source inventory",
                            typed_roles_are_distinct=typed_roles_are_distinct,
                        )

    def test_v25_recents_inventory_preserves_the_observed_before_after_chain(self) -> None:
        balance = json.loads(
            (
                REPO
                / "GuestOS/navigation/quickstep-landscape-recents-balance.provenance.json"
            ).read_text(encoding="utf-8")
        )
        diagnostics = json.loads(
            (
                REPO
                / "GuestOS/navigation/quickstep-landscape-recents-diagnostics.provenance.json"
            ).read_text(encoding="utf-8")
        )
        balance_file = balance["source_contract"]["files"]["recents_view"]
        diagnostics_file = diagnostics["source_contract"]["files"]["recents_view"]
        self.assertEqual(balance_file["postimage_sha256"], diagnostics_file["preimage_sha256"])

        remote_path = (
            "/srv/meomeoplayer/aosp-android-16/"
            + balance_file["relative"]
        )
        self.assertEqual(remote_path, "/srv/meomeoplayer/aosp-android-16/" + diagnostics_file["relative"])
        inventory = self.root / "v25-recents-source.sha256"
        inventory.write_text(
            "quickstep-landscape-recents-balance-source "
            f"{balance_file['postimage_sha256']}  {remote_path}\n"
            "quickstep-landscape-recents-diagnostics-recents-source "
            f"{diagnostics_file['postimage_sha256']}  {remote_path}\n",
            encoding="utf-8",
        )

        records = MODULE.parse_hash_inventory(
            inventory,
            "guest source inventory",
            typed_roles_are_distinct=True,
        )
        balance_record = records[("quickstep-landscape-recents-balance-source", remote_path)]
        diagnostics_record = records[("quickstep-landscape-recents-diagnostics-recents-source", remote_path)]
        self.assertEqual(balance_record.digest, balance_file["postimage_sha256"])
        self.assertEqual(diagnostics_record.digest, diagnostics_file["postimage_sha256"])
        self.assertNotEqual(balance_record.digest, diagnostics_record.digest)

    def test_rejects_unrecognized_zero_inode_debugfs_record(self) -> None:
        self.debugfs.write_text(
            "#!/bin/sh\n"
            "printf '/2/040755/0/0/.//\\n'\n"
            "printf '/2/040755/0/0/..//\\n'\n"
            "printf '/0/000000/0/0//1/\\n'\n",
            encoding="utf-8",
        )
        self.debugfs.chmod(self.debugfs.stat().st_mode | stat.S_IXUSR)
        with self.assertRaisesRegex(MODULE.AuditError, "invalid/uninspectable entry"):
            self.audit()

    def test_rejects_google_core_package_from_aapt2_metadata(self) -> None:
        google_apk = (
            self.product
            / "product"
            / "app"
            / "AospApp"
            / "GmsCore.apk"
        )
        google_apk.write_bytes(b"google apk")
        with self.assertRaisesRegex(MODULE.AuditError, "Google core package IDs"):
            self.audit()

    def test_rejects_residual_meomeogms_product_path(self) -> None:
        residual = (
            self.product
            / "system_ext"
            / "priv-app"
            / "MeoMeoGmsCore"
        )
        residual.mkdir(parents=True)
        (residual / "GmsCore.apk").write_bytes(b"residual")
        with self.assertRaisesRegex(MODULE.AuditError, "residual Google"):
            self.audit()

    def test_rejects_account_content_reported_by_debugfs(self) -> None:
        self.debugfs.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            "case \"$2\" in\n"
            "  *\"/system_ce/0\")\n"
            "    printf '/17/040755/0/0/.//\\n'\n"
            "    printf '/16/040755/0/0/..//\\n'\n"
            "    printf '/18/100644/0/0/accounts_ce.db/1/\\n'\n"
            "    ;;\n"
            "  *\"/system_ce\")\n"
            "    printf '/16/040755/0/0/.//\\n'\n"
            "    printf '/2/040755/0/0/..//\\n'\n"
            "    printf '/17/040755/0/0/0//\\n'\n"
            "    ;;\n"
            "  *)\n"
            "    printf '/2/040755/0/0/.//\\n'\n"
            "    printf '/2/040755/0/0/..//\\n'\n"
            "    printf '/16/040755/0/0/system_ce//\\n'\n"
            "    ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        self.debugfs.chmod(self.debugfs.stat().st_mode | stat.S_IXUSR)
        with self.assertRaisesRegex(MODULE.AuditError, "account/Google content"):
            self.audit()

    def test_owned_source_symlink_fails_closed(self) -> None:
        link = self.source / "source-link"
        link.symlink_to("/data/system/displayconfig")
        with self.assertRaisesRegex(MODULE.AuditError, "owned AOSP source staging root contains a symlink"):
            self.audit()

    def test_rejects_unlisted_product_partition_alias(self) -> None:
        alias = self.product / "system" / "odm"
        alias.symlink_to("/odm")
        with self.assertRaisesRegex(MODULE.AuditError, "product system partition contains a symlinked"):
            self.audit()

    def test_accepts_exact_vendor_displayconfig_runtime_alias(self) -> None:
        payload = json.loads(self.audit().read_text(encoding="utf-8"))
        self.assertEqual(payload["status"], "PASSED")

    def test_rejects_unlisted_vendor_runtime_data_alias(self) -> None:
        alias = self.product / "vendor" / "etc" / "permissions" / "unlisted.xml"
        alias.parent.mkdir(parents=True, exist_ok=True)
        alias.symlink_to("/data/system/unlisted.xml")
        with self.assertRaisesRegex(MODULE.AuditError, "product vendor partition contains a symlinked"):
            self.audit()

    def test_rejects_account_database_in_product_data_subtree(self) -> None:
        account_db = self.emulator / "data" / "system" / "users" / "0.xml"
        account_db.parent.mkdir(parents=True)
        account_db.write_bytes(b"account metadata")
        self.emulator_inventory.write_text(
            self.emulator_inventory.read_text(encoding="utf-8")
            + f"{digest(account_db)}  ./arm64-v8a/data/system/users/0.xml\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(MODULE.AuditError, "account/Google content"):
            self.audit()

    def test_rejects_debugfs_diagnostic_even_with_zero_exit(self) -> None:
        self.debugfs.write_text(
            "#!/bin/sh\n"
            "printf '/2/040755/0/0/.//\\n'\n"
            "printf '/2/040755/0/0/..//\\n'\n"
            "printf '/12/100644/0/0/empty_data_disk/0/\\n'\n"
            "printf 'warning: encrypted directory\\n' >&2\n",
            encoding="utf-8",
        )
        self.debugfs.chmod(self.debugfs.stat().st_mode | stat.S_IXUSR)
        with self.assertRaisesRegex(MODULE.AuditError, "debugfs userdata inspection reported a diagnostic"):
            self.audit()

    def test_sparse_userdata_uses_simg2img_before_debugfs(self) -> None:
        self.userdata.write_bytes(MODULE._SPARSE_MAGIC + b"sparse payload")
        self.artifact_inventory.write_text(
            f"{digest(self.userdata)}  {self.userdata}\n", encoding="utf-8"
        )
        payload = json.loads(
            self.audit(simg2img=self.simg2img).read_text(encoding="utf-8")
        )
        self.assertEqual(payload["userdata"]["image_format"], "android_sparse")
        self.assertTrue(payload["userdata"]["simg2img_used"])
        self.assertEqual(
            payload["userdata"]["inspected_raw_sha256"], digest(self.userdata)
        )

    def test_sparse_userdata_without_simg2img_fails_closed(self) -> None:
        self.userdata.write_bytes(MODULE._SPARSE_MAGIC + b"sparse payload")
        self.artifact_inventory.write_text(
            f"{digest(self.userdata)}  {self.userdata}\n", encoding="utf-8"
        )
        missing = self.root / "no-simg2img"
        with self.assertRaisesRegex(MODULE.AuditError, "simg2img"):
            self.audit(simg2img=missing)

    def test_missing_aapt2_tool_fails_closed(self) -> None:
        missing = self.root / "no-aapt2"
        with self.assertRaisesRegex(MODULE.AuditError, "aapt2"):
            self.audit(aapt2=missing)

    def test_missing_debugfs_tool_fails_closed(self) -> None:
        missing = self.root / "no-debugfs"
        with self.assertRaisesRegex(MODULE.AuditError, "debugfs"):
            self.audit(debugfs=missing)

    def test_invalid_final_image_hash_fails_before_audit_creation(self) -> None:
        rows = self.emulator_inventory.read_text(encoding="utf-8")
        self.emulator_inventory.write_text("0" * 64 + rows[64:], encoding="utf-8")
        output = self.root / "invalid-audit.json"
        with self.assertRaisesRegex(MODULE.AuditError, "emulator input hash mismatch"):
            self.audit(output=output)
        self.assertFalse(output.exists())

    def test_rejects_unconsumed_emulator_top_level_payload(self) -> None:
        extra = self.emulator / "unmanaged-extra.bin"
        extra.write_bytes(b"not copied by package boundary")
        self.emulator_inventory.write_text(
            self.emulator_inventory.read_text(encoding="utf-8")
            + f"{digest(extra)}  ./arm64-v8a/unmanaged-extra.bin\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(MODULE.AuditError, "unconsumed top-level"):
            self.audit()

    def test_raw_google_mode_cannot_be_relabelled(self) -> None:
        self.raw.write_text(
            self.raw.read_text(encoding="utf-8").replace(
                "EXCLUDED_FROM_BUILD", "PREBAKED_IN_GUEST"
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(MODULE.AuditError, "google_bundle_status"):
            self.audit()

    def test_source_build_mode_cannot_relabel_google_inputs(self) -> None:
        self.raw.write_text(
            self.raw.read_text(encoding="utf-8")
            + "source_build_mode=PREBAKED_IN_GUEST\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(MODULE.AuditError, "source_build_mode"):
            self.audit()

    def test_audit_output_is_create_only(self) -> None:
        output = self.root / "audit-create-only.json"
        self.audit(output=output)
        with self.assertRaisesRegex(MODULE.AuditError, "create-only"):
            self.audit(output=output)


if __name__ == "__main__":
    unittest.main()
