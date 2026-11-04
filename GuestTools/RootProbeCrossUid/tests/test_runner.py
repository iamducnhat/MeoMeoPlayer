#!/usr/bin/env python3
"""Offline contract tests for the cross-UID QA runner."""

from __future__ import annotations

import importlib.util
import pathlib
import sys
import tempfile
import types
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "GuestTools/RootProbeCrossUid/run-qa.py"
NATIVE_SOURCE = ROOT / "GuestTools/RootProbeCrossUid/src/native/cross_uid_canary.c"
SPEC = importlib.util.spec_from_file_location("root_probe_cross_uid_qa", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class RootProbeCrossUidRunnerTests(unittest.TestCase):
    def test_fixed_artifact_contract_is_complete(self) -> None:
        self.assertEqual(len(MODULE.KNOWN_ARTIFACTS), 2)
        self.assertEqual(set(MODULE.KNOWN_ARTIFACTS), {
            MODULE.TARGET_PACKAGE, MODULE.REQUESTER_PACKAGE,
        })
        self.assertRegex(MODULE.KNOWN_CERTIFICATE_SHA256, r"^[0-9a-f]{64}$")
        for artifact in MODULE.KNOWN_ARTIFACTS.values():
            self.assertRegex(artifact["sha256"], r"^[0-9a-f]{64}$")

    def test_target_jni_symbols_match_target_canary_package(self) -> None:
        source = NATIVE_SOURCE.read_text(encoding="utf-8")
        for method in ("initialize", "length", "intact", "release"):
            self.assertIn(
                f"Java_dev_meomeoplayer_rootprobecanary_TargetCanary_{method}", source,
            )
        self.assertNotIn("Java_dev_meomeoplayer_rootprobecrossuid_target_TargetCanary", source)

    def test_verification_sdk_is_explicit_and_absolute(self) -> None:
        with self.assertRaises(MODULE.RunnerError):
            MODULE._absolute_non_symlink_path(pathlib.Path("sdk"), "verification SDK root")
        parser = MODULE.build_parser()
        with self.assertRaises(SystemExit):
            parser.parse_args([
                "preflight", "--session", "/tmp/session.json", "--output", "/tmp/out",
            ])
        args = parser.parse_args([
            "preflight", "--session", "/tmp/session.json",
            "--verification-sdk", "/Users/example/Android/sdk", "--output", "/tmp/out",
        ])
        self.assertEqual(args.verification_sdk, pathlib.Path("/Users/example/Android/sdk"))

    def test_package_parser_requires_one_identity_and_signer(self) -> None:
        package = MODULE.REQUESTER_PACKAGE
        state = MODULE.parse_package_state(
            f"package:{package} uid:10234\n",
            f"package:/data/app/{package}/base.apk\n",
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  /data/app/base.apk\n",
            "signing certificate SHA-256: " + MODULE.KNOWN_CERTIFICATE_SHA256 + "\n",
            package,
        )
        self.assertTrue(state["installed"])
        self.assertEqual(state["uid"], 10234)
        self.assertEqual(state["sha256"], "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        self.assertEqual(state["signer_cert_sha256"], MODULE.KNOWN_CERTIFICATE_SHA256)

    def test_package_parser_does_not_infer_uid_from_unrelated_text(self) -> None:
        state = MODULE.parse_package_state(
            "package:com.example.other uid:10234\n",
            "",
            "",
            "",
            MODULE.REQUESTER_PACKAGE,
        )
        self.assertFalse(state["installed"])
        self.assertIsNone(state["uid"])

    def test_package_parser_treats_malformed_owned_row_as_present(self) -> None:
        # A package-manager row without a UID is an installed-package signal,
        # but it must fail closed at exact identity validation rather than
        # letting the absent-package preflight proceed.
        package = MODULE.REQUESTER_PACKAGE
        state = MODULE.parse_package_state(
            f"package:{package}\n", "", "", "", package,
        )
        self.assertTrue(state["installed"])
        self.assertIsNone(state["uid"])

    def test_package_parser_does_not_match_a_package_name_prefix(self) -> None:
        package = MODULE.REQUESTER_PACKAGE
        state = MODULE.parse_package_state(
            f"package:{package}.other uid:10234\n", "", "", "", package,
        )
        self.assertFalse(state["installed"])
        self.assertIsNone(state["uid"])

    def test_exact_installed_identity_is_required_before_uninstall(self) -> None:
        artifact = MODULE.Artifact(
            MODULE.REQUESTER_PACKAGE,
            pathlib.Path("/tmp/requester.apk"),
            "a" * 64,
            "b" * 64,
            MODULE.REQUESTER_PACKAGE,
            "dev.meomeoplayer.rootprobe.crossuid.MainActivity",
        )
        exact = {
            "installed": True, "uid": 10234, "sha256": "a" * 64,
            "signer_digests_observed": ["b" * 64],
        }
        self.assertEqual(MODULE.validate_installed_identity(exact, artifact), (True, "exact"))
        wrong_signer = dict(exact, signer_digests_observed=["c" * 64])
        self.assertEqual(MODULE.validate_installed_identity(wrong_signer, artifact)[0], False)
        wrong_hash = dict(exact, sha256="c" * 64)
        self.assertEqual(MODULE.validate_installed_identity(wrong_hash, artifact)[0], False)
        missing_guest_signer = MODULE.parse_package_state(
            f"package:{MODULE.REQUESTER_PACKAGE} uid:10234\n",
            f"package:/data/app/{MODULE.REQUESTER_PACKAGE}/base.apk\n",
            "a" * 64 + "  /data/app/base.apk\n",
            "",
            MODULE.REQUESTER_PACKAGE,
        )
        missing_guest_signer.update({"sha256": "a" * 64, "uid": 10234})
        self.assertEqual(
            MODULE.validate_installed_identity(missing_guest_signer, artifact),
            (True, "exact-host-hash-signer-bound"),
        )

    def test_cleanup_blocks_an_installed_package_without_exact_run_identity(self) -> None:
        artifact = MODULE.Artifact(
            MODULE.TARGET_PACKAGE,
            pathlib.Path("/tmp/target.apk"),
            "a" * 64,
            "b" * 64,
            MODULE.TARGET_PACKAGE,
            None,
        )
        tools = MODULE.VerificationTools(
            pathlib.Path("/sdk"), pathlib.Path("/sdk/aapt2"), pathlib.Path("/sdk/apksigner"),
        )
        binding = types.SimpleNamespace(identity=lambda: {"session_id": "test"})
        with tempfile.TemporaryDirectory() as temporary:
            runner = MODULE.CrossUidQA(
                binding, {MODULE.TARGET_PACKAGE: artifact}, pathlib.Path(temporary), tools,
            )
            state = runner.install_states[MODULE.TARGET_PACKAGE]
            state.preflight_absent = True
            state.install_attempted = True
            state.installed_by_run = False
            state.exact_identity = False
            state.ambiguous = True
            runner.package_state = lambda package: {"installed": True}
            with self.assertRaises(MODULE.RunnerError):
                runner.cleanup_package(MODULE.TARGET_PACKAGE)
            self.assertEqual(state.cleanup_status, "blocked-installed-identity-ambiguous")

    def test_result_requires_distinct_owned_uids_pids_and_release(self) -> None:
        result = {
            "status": "root",
            "memory_mode": "cross-uid-owned-canary",
            "target_package": MODULE.TARGET_PACKAGE,
            "requester_package": MODULE.REQUESTER_PACKAGE,
            "target_uid": 10235,
            "requester_uid": 10234,
            "target_pid": 8765,
            "requester_pid": 4321,
            "target_distinct_uids": True,
            "target_distinct_pids": True,
            "run_id": "0123456789abcdef0123456789abcdef",
            "target_session_id": "fedcba9876543210fedcba9876543210",
            "su_uid": 0,
            "su_exit": 0,
            "marker_match": True,
            "output_complete": True,
            "memory_cleanup_status": "marker-release-confirmed",
        }
        self.assertEqual(
            MODULE.validate_result(result, 10235, 10234),
            (True, "cross-UID owned canary accepted"),
        )
        self.assertEqual(
            MODULE.validate_result(dict(result, target_uid=10234), 10234, 10234)[0],
            False,
        )
        self.assertEqual(
            MODULE.validate_result(dict(result, memory_cleanup_status="marker-release-unverified"), 10235, 10234)[0],
            False,
        )

    def test_result_parser_only_accepts_bounded_json_marker(self) -> None:
        valid = '{"status":"denied","run_id":"0123456789abcdef0123456789abcdef"}'
        self.assertEqual(MODULE.parse_result_line(["I/RootProbeCrossUid: " + MODULE.ROOT_RESULT_MARKER + valid]),
                         {"status": "denied", "run_id": "0123456789abcdef0123456789abcdef"})
        self.assertIsNone(MODULE.parse_result_line(["I/RootProbeCrossUid: " + MODULE.ROOT_RESULT_MARKER + "not-json"]))
        self.assertIsNone(MODULE.parse_result_line(["I/Other: {\"status\":\"root\"}"]))

    def test_mutation_allowlist_rejects_arbitrary_command_and_package(self) -> None:
        paths = {
            MODULE.TARGET_PACKAGE: pathlib.Path("/tmp/target.apk"),
            MODULE.REQUESTER_PACKAGE: pathlib.Path("/tmp/requester.apk"),
        }
        self.assertTrue(MODULE.allowlisted_mutation(
            ["install", "--no-streaming", "/tmp/target.apk"], "install-target", paths))
        self.assertTrue(MODULE.allowlisted_mutation(
            ["uninstall", MODULE.REQUESTER_PACKAGE], "uninstall-requester", paths))
        self.assertFalse(MODULE.allowlisted_mutation(
            ["shell", "sh", "-c", "cat /proc/1/mem"], "arbitrary", paths))
        self.assertFalse(MODULE.allowlisted_mutation(
            ["uninstall", "com.third.party.game"], "uninstall-target", paths))
        self.assertFalse(MODULE.allowlisted_mutation(
            ["shell", "am", "start", "-n", "com.third.party/.Activity"], "start-requester", paths))


if __name__ == "__main__":
    unittest.main()
