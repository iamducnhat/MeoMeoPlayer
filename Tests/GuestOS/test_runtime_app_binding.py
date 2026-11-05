from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
PLANNER = ROOT / "Scripts/plan-guest-visual-matrix.py"
AUDITOR = ROOT / "Scripts/audit-guest-visual-matrix.py"


def load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RuntimeAppBindingTests(unittest.TestCase):
    @staticmethod
    def _digest(char: str) -> str:
        return char * 64

    def _write_binding(self, directory: Path) -> Path:
        home_manifest = directory / "MeoMeoHome" / "AndroidManifest.xml"
        root_manifest = directory / "MeoMeoRoot" / "AndroidManifest.xml"
        home_manifest.parent.mkdir(parents=True)
        root_manifest.parent.mkdir(parents=True)
        home_manifest.write_text(
            "<manifest package=\"dev.meomeoplayer.home\" />\n", encoding="utf-8"
        )
        root_manifest.write_text(
            "<manifest package=\"dev.meomeoplayer.root\" />\n", encoding="utf-8"
        )
        home_manifest_sha = hashlib.sha256(home_manifest.read_bytes()).hexdigest()
        root_manifest_sha = hashlib.sha256(root_manifest.read_bytes()).hexdigest()
        proof_path = directory / "resource-proof.json"
        proof = {
            "schema": "meomeoplayer.android-app-resource-proof.v1",
            "status": "PASSED",
            "apps": {
                "home": {
                    "package": "dev.meomeoplayer.home",
                    "version_name": "9.9.9",
                    "version_code": 90909,
                    "apk_sha256": self._digest("b"),
                    "signer_cert_sha256": self._digest("d"),
                },
                "root": {
                    "package": "dev.meomeoplayer.root",
                    "version_name": "7.7.7",
                    "version_code": 70707,
                    "apk_sha256": self._digest("e"),
                    "signer_cert_sha256": self._digest("0"),
                },
            },
            "source_contracts": {
                "home": {
                    "package": "dev.meomeoplayer.home",
                    "version_name": "9.9.9",
                    "version_code": 90909,
                    "manifest_sha256": home_manifest_sha,
                },
                "root": {
                    "package": "dev.meomeoplayer.root",
                    "version_name": "7.7.7",
                    "version_code": 70707,
                    "manifest_sha256": root_manifest_sha,
                },
            },
        }
        proof_path.write_text(json.dumps(proof, sort_keys=True), encoding="utf-8")
        proof_sha = hashlib.sha256(proof_path.read_bytes()).hexdigest()
        package_root = directory / "package-root"
        image_directory = package_root / "system-images/android-36/meomeo/arm64-v8a"
        image_directory.mkdir(parents=True)
        distribution_manifest = {
            "files": [
                {
                    "path": "system-images/android-36/meomeo/arm64-v8a/system.img",
                    "kind": "regular",
                    "size": 4,
                    "sha256": self._digest("5"),
                }
            ]
        }
        manifest_path = package_root / "system.json"
        manifest_path.write_text(json.dumps(distribution_manifest, sort_keys=True), encoding="utf-8")
        manifest_sha = hashlib.sha256(manifest_path.read_bytes()).hexdigest()
        record = distribution_manifest["files"][0]
        inventory_sha = hashlib.sha256(
            "\n".join(
                [
                    "\x1f".join(
                        (
                            record["path"],
                            record["kind"],
                            str(record["size"]),
                            record["sha256"],
                            "",
                        )
                    )
                ]
            ).encode("utf-8")
        ).hexdigest()
        binding = {
            "schema": "meomeoplayer.runtime-app-binding-readonly.v1",
            "binding_kind": "runtime_app_binding",
            "status": "PASSED",
            "release_id": "qa-runtime-release",
            "distribution_identity": {
                "kind": "canonical_distribution_identity",
                "release_id": "qa-runtime-release",
                "manifest_sha256": manifest_sha,
                "engine_sha256": self._digest("2"),
                "adb_sha256": self._digest("3"),
                "distribution_inventory_sha256": inventory_sha,
                "package_root": str(package_root),
            },
            "distribution_manifest": {
                "kind": "managed_distribution_manifest",
                "path": str(manifest_path),
                "image_directory": str(image_directory),
                "sha256": manifest_sha,
            },
            "raw_system_image": {
                "kind": "raw_system_image_file",
                "path": "system.img",
                "sha256": self._digest("4"),
            },
            "session_binding": {
                "deviceID": "DEVICE-1",
                "epoch": "EPOCH-1",
                "distribution_inventory_sha256": inventory_sha,
            },
            "source_contracts": {
                "home": {
                    "manifest_path": str(home_manifest),
                    "manifest_sha256": home_manifest_sha,
                    "package": "dev.meomeoplayer.home",
                    "version_name": "9.9.9",
                    "version_code": 90909,
                },
                "root": {
                    "manifest_path": str(root_manifest),
                    "manifest_sha256": root_manifest_sha,
                    "package": "dev.meomeoplayer.root",
                    "version_name": "7.7.7",
                    "version_code": 70707,
                },
            },
            "apps": [
                {
                    "package": "dev.meomeoplayer.home",
                    "version_name": "9.9.9",
                    "version_code": 90909,
                    "apk_sha256": self._digest("b"),
                    "resource_proof_path": str(proof_path),
                    "resource_proof_sha256": proof_sha,
                    "signer_cert_sha256": self._digest("d"),
                    "source_manifest_sha256": home_manifest_sha,
                },
                {
                    "package": "dev.meomeoplayer.root",
                    "version_name": "7.7.7",
                    "version_code": 70707,
                    "apk_sha256": self._digest("e"),
                    "resource_proof_path": str(proof_path),
                    "resource_proof_sha256": proof_sha,
                    "signer_cert_sha256": self._digest("0"),
                    "source_manifest_sha256": root_manifest_sha,
                },
            ],
        }
        path = directory / "runtime-binding.json"
        path.write_text(json.dumps(binding, sort_keys=True), encoding="utf-8")
        return path

    def test_runtime_profile_is_manifest_and_proof_backed(self) -> None:
        planner = load_module(PLANNER, "runtime_planner")
        auditor = load_module(AUDITOR, "runtime_auditor_inventory")
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            path = self._write_binding(directory)
            plan = planner.build_plan(ROOT, runtime_binding_path=path)
            receipt = json.loads(path.read_text(encoding="utf-8"))
            distribution = receipt["distribution_identity"]
            binding = SimpleNamespace(
                raw_session={
                    "distribution_identity": {
                        "release_id": distribution["release_id"],
                        "manifest_sha256": distribution["manifest_sha256"],
                        "engine_sha256": distribution["engine_sha256"],
                        "adb_sha256": distribution["adb_sha256"],
                        "image_sha256": distribution["distribution_inventory_sha256"],
                        "package_root": distribution["package_root"],
                    },
                    "imageDirectory": str(directory / "package-root/system-images/android-36/meomeo/arm64-v8a"),
                }
            )
            observed_distribution = auditor._session_distribution_identity(binding)
            self.assertEqual(
                auditor._recompute_session_distribution_inventory(binding, observed_distribution),
                distribution["distribution_inventory_sha256"],
            )
        release = plan["release"]
        self.assertEqual(release["binding_kind"], "runtime_app_binding")
        self.assertEqual(release["binding_schema"], planner.RUNTIME_BINDING_SCHEMA)
        self.assertEqual(release["distribution_identity"]["kind"], "canonical_distribution_identity")
        self.assertTrue(
            release["distribution_identity"]["distribution_inventory_sha256"]
            != self._digest("a")
        )
        self.assertEqual(release["raw_system_image"]["sha256"], self._digest("4"))
        self.assertEqual(release["home"]["signer_source"], "verified_resource_proof")
        self.assertNotIn("system_image_sha256", release)
        self.assertNotIn("source_image_sha256", release)
        self.assertNotIn("membership_file", release)

    def test_explicit_legacy_membership_profile_is_not_runtime_binding(self) -> None:
        planner = load_module(PLANNER, "legacy_planner")
        with tempfile.TemporaryDirectory() as temporary:
            apps = []
            for package, version_name, version_code, digest_char in (
                ("dev.meomeoplayer.home", "0.9.4", 2026102208, "a"),
                ("dev.meomeoplayer.root", "0.5.8", 2026102207, "b"),
            ):
                apps.append(
                    {
                        "expected_package": package,
                        "expected_version_name": version_name,
                        "expected_version_code": version_code,
                        "aapt_dump_badging": {
                            "package": package,
                            "version_name": version_name,
                            "version_code": version_code,
                        },
                        "sha256": digest_char * 64,
                        "path_in_image": (
                            f"system/app/{package.rsplit('.', 1)[-1]}/"
                            f"{package.rsplit('.', 1)[-1]}.apk"
                        ),
                    }
                )
            receipt = {
                "test_fixture": "synthetic membership; not evidence about a shipped image",
                "schema": planner.EXPECTED_MEMBERSHIP_SCHEMA,
                "all_sha256_match": True,
                "all_zip_valid": True,
                "all_actual_identity_matches": True,
                "source_image_sha256_from_receipt": "c" * 64,
                "apps": apps,
            }
            path = Path(temporary) / "synthetic-image-membership.json"
            path.write_text(json.dumps(receipt), encoding="utf-8")
            plan = planner.build_plan(ROOT, membership_path=path)
        self.assertEqual(plan["release"]["binding_kind"], "image_membership")
        self.assertEqual(plan["release"]["release_label"], "b629 / Home094 / Root058")
        self.assertEqual(plan["release"]["binding_schema"], planner.EXPECTED_MEMBERSHIP_SCHEMA)

    def test_manifest_hash_mismatch_is_rejected_before_plan_creation(self) -> None:
        planner = load_module(PLANNER, "runtime_planner_bad_manifest")
        with tempfile.TemporaryDirectory() as temporary:
            path = self._write_binding(Path(temporary))
            value = json.loads(path.read_text(encoding="utf-8"))
            value["source_contracts"]["home"]["manifest_sha256"] = self._digest("9")
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaises(planner.MatrixPlanError):
                planner.build_plan(ROOT, runtime_binding_path=path)

    def test_resource_proof_foreign_apk_is_rejected(self) -> None:
        planner = load_module(PLANNER, "runtime_planner_bad_proof")
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            path = self._write_binding(directory)
            value = json.loads(path.read_text(encoding="utf-8"))
            proof_path = directory / "resource-proof.json"
            proof = json.loads(proof_path.read_text(encoding="utf-8"))
            proof["apps"]["home"]["apk_sha256"] = self._digest("f")
            proof_path.write_text(json.dumps(proof, sort_keys=True), encoding="utf-8")
            proof_sha = hashlib.sha256(proof_path.read_bytes()).hexdigest()
            value["apps"][0]["resource_proof_sha256"] = proof_sha
            value["apps"][1]["resource_proof_sha256"] = proof_sha
            path.write_text(json.dumps(value, sort_keys=True), encoding="utf-8")
            with self.assertRaises(planner.MatrixPlanError):
                planner.build_plan(ROOT, runtime_binding_path=path)

    def test_ambiguous_distribution_alias_is_rejected(self) -> None:
        planner = load_module(PLANNER, "runtime_planner_alias")
        with tempfile.TemporaryDirectory() as temporary:
            path = self._write_binding(Path(temporary))
            value = json.loads(path.read_text(encoding="utf-8"))
            value["system_image_sha256"] = self._digest("a")
            path.write_text(json.dumps(value), encoding="utf-8")
            with self.assertRaises(planner.MatrixPlanError):
                planner.build_plan(ROOT, runtime_binding_path=path)

    def _session_binding(self, auditor):
        return SimpleNamespace(
            identity={"deviceID": "DEVICE-1", "epoch": "EPOCH-1"},
            raw_session={
                "distribution_identity": {
                    "release_id": "qa-runtime-release",
                    "manifest_sha256": self._digest("1"),
                    "engine_sha256": self._digest("2"),
                    "adb_sha256": self._digest("3"),
                    "image_sha256": self._digest("a"),
                    "package_root": "package-root",
                }
            },
        )

    def _package_records(self, home_version: str = "9.9.9"):
        return {
            "dev.meomeoplayer.home": {
                "package": "dev.meomeoplayer.home",
                "version_name": home_version,
                "version_code": 90909,
                "apk_sha256": self._digest("b"),
                "apk_readable": True,
                "dumpsys_returncode": 0,
                "pm_path_returncode": 0,
                "dumpsys_package_name": "dev.meomeoplayer.home",
                "pm_path_count": 1,
                "split_apk_supported": False,
            },
            "dev.meomeoplayer.root": {
                "package": "dev.meomeoplayer.root",
                "version_name": "7.7.7",
                "version_code": 70707,
                "apk_sha256": self._digest("e"),
                "apk_readable": True,
                "dumpsys_returncode": 0,
                "pm_path_returncode": 0,
                "dumpsys_package_name": "dev.meomeoplayer.root",
                "pm_path_count": 1,
                "split_apk_supported": False,
            },
        }

    def test_runtime_preflight_rejects_package_mismatch(self) -> None:
        planner = load_module(PLANNER, "runtime_planner_preflight")
        auditor = load_module(AUDITOR, "runtime_auditor_preflight")
        with tempfile.TemporaryDirectory() as temporary:
            plan = planner.build_plan(ROOT, runtime_binding_path=self._write_binding(Path(temporary)))
        with self.assertRaises(auditor.AuditError) as context:
            auditor.preflight_runtime_binding(plan, self._session_binding(auditor), self._package_records("wrong"))
        self.assertIn("before any guest mutation", str(context.exception))

    def test_saved_plan_must_match_reopened_receipt(self) -> None:
        planner = load_module(PLANNER, "runtime_planner_reopen")
        auditor = load_module(AUDITOR, "runtime_auditor_reopen")
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            receipt = self._write_binding(directory)
            plan = planner.build_plan(ROOT, runtime_binding_path=receipt)
            plan_path = directory / "plan.json"
            plan["release"]["release_id"] = "tampered"
            plan_path.write_text(json.dumps(plan), encoding="utf-8")
            with self.assertRaises(auditor.AuditError):
                auditor.load_plan(ROOT, plan_path, receipt)

    def test_fence_failure_does_not_restore(self) -> None:
        auditor = load_module(AUDITOR, "runtime_auditor_fence")
        with tempfile.TemporaryDirectory() as temporary:
            with (
                mock.patch.object(auditor, "assert_guest_fence", side_effect=auditor.AuditError("fence")),
                mock.patch.object(auditor, "restore_state") as restore,
            ):
                result = auditor.run_case(
                    SimpleNamespace(),
                    {"id": "fence", "status": "required", "surfaces": []},
                    Path(temporary),
                    {},
                    {},
                    settle_seconds=0,
                )
        restore.assert_not_called()
        self.assertFalse(result["mutation_started"])
        self.assertEqual(result["restore"]["status"], "not_run_pre_mutation_failure")

    def test_split_apk_layout_is_rejected_before_hashing(self) -> None:
        auditor = load_module(AUDITOR, "runtime_auditor_split")

        class FakeADB:
            @staticmethod
            def shell(args, *, check=False):
                if args[0] == "dumpsys":
                    return auditor.CommandResult(
                        tuple(args),
                        0,
                        b"Package [dev.meomeoplayer.home]\nversionName=9.9.9 versionCode=90909\n",
                        b"",
                    )
                return auditor.CommandResult(
                    tuple(args),
                    0,
                    b"package:/data/app/base.apk\nsplit:/data/app/config.apk\n",
                    b"",
                )

            @staticmethod
            def exec_out(args, *, check=False):
                raise AssertionError("split APK must be rejected before exec-out")

        with self.assertRaises(auditor.AuditError) as context:
            auditor.package_snapshot(FakeADB(), "dev.meomeoplayer.home")
        self.assertIn("unsupported split APK layout", str(context.exception))

    def test_live_report_does_not_restore_or_mutate_after_preflight_mismatch(self) -> None:
        planner = load_module(PLANNER, "runtime_planner_live_gate")
        auditor = load_module(AUDITOR, "runtime_auditor_live_gate")
        with tempfile.TemporaryDirectory() as temporary:
            plan = planner.build_plan(ROOT, runtime_binding_path=self._write_binding(Path(temporary)))
            output = Path(temporary) / "report"
            binding = self._session_binding(auditor)
            binding.identity.update({"processID": 1, "startedAt": 2})
            binding.serial = "serial"
            binding.public_identity = {"deviceID": "DEVICE-1", "epoch": "EPOCH-1"}
            package_records = self._package_records("mismatch")
            fake_adb = SimpleNamespace()
            with (
                mock.patch.object(auditor, "ADB", return_value=fake_adb),
                mock.patch.object(auditor, "assert_session_fence"),
                mock.patch.object(auditor, "capture_guest_identity", return_value={}),
                mock.patch.object(auditor, "capture_state", return_value={}),
                mock.patch.object(auditor, "package_snapshot", side_effect=lambda _adb, package: package_records[package]),
                mock.patch.object(auditor, "resolve_root_activity", side_effect=AssertionError("must not resolve")),
                mock.patch.object(auditor, "restore_state", side_effect=AssertionError("must not restore")) as restore,
            ):
                report = auditor.live_report(
                    plan,
                    binding,
                    output,
                    include_guest_only=False,
                    settle_seconds=0,
                    selected_case_ids=None,
                )
        restore.assert_not_called()
        self.assertIn("preflight_error", report)
        self.assertEqual(report["restore"]["status"], "not_run_pre_mutation_failure")
        self.assertEqual(report["cases"][0]["reason"], "preflight failed before this case")


if __name__ == "__main__":
    unittest.main()
