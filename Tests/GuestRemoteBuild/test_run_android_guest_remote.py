#!/usr/bin/env python3
"""Synthetic transport tests for the remote guest launcher.

No test opens SSH, starts AOSP, touches a VM, or installs a package.
"""
from __future__ import annotations

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts" / "run-android-guest-remote.py"
spec = importlib.util.spec_from_file_location("remote_guest_launcher", SCRIPT)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)


class GuestRemoteBuildTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-guest-remote-test-")
        self.root = Path(self.temp.name)
        self.bundle = self.root / "google-bundle"
        self.bundle.mkdir()
        self.bundle.chmod(0o755)
        roles = {
            "play_store": ("com.android.vending", "Phonesky.apk"),
            "gms_core": ("com.google.android.gms", "GmsCore.apk"),
            "gsf": ("com.google.android.gsf", "Gsf.apk"),
        }
        packages = {}
        for role, (package, name) in roles.items():
            apk = self.bundle / name
            apk.write_bytes((role + "-synthetic").encode())
            packages[role] = {
                "package": package,
                "apk": name,
                "sha256": hashlib.sha256(apk.read_bytes()).hexdigest(),
                "signer_cert_sha256": "a" * 64,
            }
        (self.bundle / "bundle.json").write_text(json.dumps({
            "schema": 1,
            "distribution": "operator-provided",
            "signing_lineage_verified": True,
            "packages": packages,
            "privileged_permissions": {},
        }), encoding="utf-8")
        self.run_id = "123e4567-e89b-12d3-a456-426614174000"
        self.base = [
            "--host-ssh-alias", "builder",
            "--remote-root", "/mnt/meomeoplayer",
            "--gms-bundle", str(self.bundle),
            "--run-id", self.run_id,
        ]

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_default_is_reviewable_dry_run_and_never_calls_ssh(self) -> None:
        output = io.StringIO()
        with patch.object(module, "ssh", side_effect=AssertionError("dry-run opened SSH")):
            with redirect_stdout(output):
                result = module.main(self.base)
        self.assertEqual(result, 0)
        plan = json.loads(output.getvalue())
        self.assertEqual(plan["mode"], "dry-run")
        self.assertTrue(plan["execute_required"])
        self.assertEqual(plan["run_id"], self.run_id)
        self.assertFalse(plan["safety"]["sdk_or_avd_staged"])
        self.assertFalse(plan["safety"]["userdata_staged"])

    def test_missing_google_bundle_is_blocked_before_transport(self) -> None:
        error = io.StringIO()
        args = [
            "--host-ssh-alias", "builder", "--remote-root", "/mnt/meomeoplayer",
            "--gms-bundle", str(self.root / "does-not-exist"), "--run-id", self.run_id,
        ]
        with patch.object(module, "ssh", side_effect=AssertionError("transport opened")):
            with redirect_stderr(error):
                result = module.main(args)
        self.assertEqual(result, 2)
        self.assertIn("gms-bundle", error.getvalue())

    def test_aosp_only_plan_needs_no_google_input_and_freezes_explicit_builder_mode(self) -> None:
        args = [
            "--host-ssh-alias", "builder", "--remote-root", "/mnt/meomeoplayer",
            "--aosp-only", "--run-id", self.run_id,
        ]
        plan = module.make_plan(module.build_parser().parse_args(args))
        self.assertEqual(plan.distribution_mode, "aosp-only")
        self.assertEqual(plan.google_bundle_status, "EXCLUDED_FROM_BUILD")
        self.assertIsNone(plan.bundle)
        self.assertIsNotNone(plan.inventory)
        self.assertFalse(any(row["path"].startswith("inputs/google-bundle")
                             for row in plan.inventory.payload["records"]))

        wrapper = module.render_builder(plan.paths, plan.jobs, plan.min_ram, plan.min_free,
                                        plan.no_sync, plan.distribution_mode)
        self.assertIn("--aosp-only", wrapper)
        self.assertNotIn("--gms-bundle", wrapper)

        archive_path = self.root / "aosp-only-stage.tar"
        with archive_path.open("wb") as stream:
            module.write_stage_tar(stream, plan)
        extracted = self.root / "aosp-only-run"
        extracted.mkdir()
        (extracted / "inputs").mkdir()
        with tarfile.open(archive_path, "r") as archive:
            archive.extractall(extracted)
        with tarfile.open(archive_path, "r") as archive:
            members = archive.getnames()
        self.assertFalse(any(name.startswith("inputs/google-bundle") for name in members))
        report = extracted / "provenance" / "verification.json"
        result = subprocess.run(
            [sys.executable, str(extracted / "provenance" / "verify-source.py"), str(extracted), str(report)],
            text=True, capture_output=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        verification = json.loads(result.stdout)
        self.assertEqual(verification["status"], "passed")
        self.assertEqual(verification["reused_google_bundle_file_count"], 0)

    def test_development_without_google_is_explicit_and_not_reusable(self) -> None:
        args = [
            "--host-ssh-alias", "builder", "--remote-root", "/mnt/meomeoplayer",
            "--development-without-google", "--run-id", self.run_id,
        ]
        plan = module.make_plan(module.build_parser().parse_args(args))
        self.assertEqual(plan.distribution_mode, "development-without-google")
        self.assertEqual(plan.google_bundle_status, "NOT_PROVIDED")
        self.assertIsNone(plan.bundle)
        wrapper = module.render_builder(plan.paths, plan.jobs, plan.min_ram, plan.min_free,
                                        plan.no_sync, plan.distribution_mode)
        self.assertIn("--development-without-google", wrapper)
        self.assertNotIn("--gms-bundle", wrapper)

        error = io.StringIO()
        with redirect_stderr(error):
            result = module.main([
                "--host-ssh-alias", "builder", "--remote-root", "/mnt/meomeoplayer",
                "--development-without-google", "--gms-bundle", str(self.bundle),
                "--run-id", self.run_id,
            ])
        self.assertEqual(result, 2)
        self.assertIn("cannot be combined", error.getvalue())

    def test_google_free_modes_reject_remote_google_reuse(self) -> None:
        error = io.StringIO()
        with redirect_stderr(error):
            result = module.main([
                "--host-ssh-alias", "builder", "--remote-root", "/mnt/meomeoplayer",
                "--aosp-only", "--reuse-gms-from-run", "223e4567-e89b-12d3-a456-426614174000",
                "--run-id", self.run_id,
            ])
        self.assertEqual(result, 2)
        self.assertIn("only valid for the Google distribution mode", error.getvalue())

    def test_distribution_mode_flags_are_mutually_exclusive(self) -> None:
        with self.assertRaises(SystemExit):
            module.build_parser().parse_args([
                "--host-ssh-alias", "builder", "--remote-root", "/mnt/meomeoplayer",
                "--aosp-only", "--development-without-google",
            ])

    def test_alias_shell_injection_is_rejected(self) -> None:
        error = io.StringIO()
        args = [*self.base]
        args[1] = "builder;touch /tmp/meomeo-remote-injection"
        with redirect_stderr(error):
            result = module.main(args)
        self.assertEqual(result, 2)
        self.assertIn("SSH alias", error.getvalue())

    def test_remote_argument_is_shlex_quoted_and_identity_is_an_ssh_option(self) -> None:
        argv = module.ssh_argv("builder", "/tmp/key with spaces", ["python3", "-", "value;touch /tmp/x"])
        self.assertEqual(argv[argv.index("-i") + 1], "/tmp/key with spaces")
        self.assertIn("'value;touch /tmp/x'", argv[-1])
        self.assertNotIn("touch /tmp/x'", argv[-1].replace("'value;touch /tmp/x'", ""))

    def test_known_hosts_file_is_forwarded_to_every_ssh_argv_and_default_stays_guarded(self) -> None:
        known_hosts = self.root / "builder-known_hosts"
        known_hosts.write_text("builder ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIsynthetic\n", encoding="utf-8")
        explicit = module.ssh_argv("builder", None, ["python3", "-"], str(known_hosts))
        option_index = explicit.index("UserKnownHostsFile=" + str(known_hosts))
        self.assertEqual(explicit[option_index - 1], "-o")
        self.assertIn("StrictHostKeyChecking=yes", explicit)
        self.assertIn("BatchMode=yes", explicit)

        default = module.ssh_argv("builder", None, ["python3", "-"])
        self.assertIn("StrictHostKeyChecking=yes", default)
        self.assertIn("BatchMode=yes", default)
        self.assertFalse(any(item.startswith("UserKnownHostsFile=") for item in default))

    def test_failed_preflight_stops_before_prepare_or_transfer(self) -> None:
        args = module.build_parser().parse_args(self.base + ["--execute"])
        plan = module.make_plan(args)
        failed = module.Result(0, json.dumps({"status": "failed", "errors": ["RAM below floor"]}), "")
        with patch.object(module, "ssh", return_value=failed), \
             patch.object(module, "prepare", side_effect=AssertionError("prepare ran")), \
             patch.object(module, "transfer", side_effect=AssertionError("transfer ran")):
            with self.assertRaises(module.RemoteGuestError):
                module.execute_new(plan, args)

    def test_prepare_refusal_does_not_mark_existing_run_failed(self) -> None:
        """A duplicate UUID must preserve the already-owned status record."""
        args = module.build_parser().parse_args(self.base + ["--execute"])
        plan = module.make_plan(args)
        refusal = module.RemoteGuestError(
            f"remote run preparation failed with exit 1:\nrefusing to overwrite existing run root: {plan.paths.run}"
        )
        with patch.object(module, "preflight", return_value={"status": "passed"}), \
             patch.object(module, "prepare", side_effect=refusal), \
             patch.object(module, "mark_failure", side_effect=AssertionError("existing run was mutated")), \
             patch.object(module, "transfer", side_effect=AssertionError("transfer ran after prepare refusal")):
            with self.assertRaisesRegex(module.RemoteGuestError, "refusing to overwrite existing run root"):
                module.execute_new(plan, args)

    def test_failure_after_prepare_marks_only_new_run_failed(self) -> None:
        """Once this invocation owns a prepared root, later failures are recorded."""
        args = module.build_parser().parse_args(self.base + ["--execute"])
        plan = module.make_plan(args)
        mark_calls: list[tuple[object, str]] = []
        with patch.object(module, "preflight", return_value={"status": "passed"}), \
             patch.object(module, "prepare"), \
             patch.object(module, "transfer", side_effect=module.RemoteGuestError("synthetic transfer failure")), \
             patch.object(module, "mark_failure", side_effect=lambda received_plan, detail: mark_calls.append((received_plan, detail))):
            with self.assertRaisesRegex(module.RemoteGuestError, "synthetic transfer failure"):
                module.execute_new(plan, args)
        self.assertEqual(len(mark_calls), 1)
        self.assertIs(mark_calls[0][0], plan)
        self.assertIn("synthetic transfer failure", mark_calls[0][1])

    def test_nominal_64_gib_boundary_62_passes_16_fails_with_disk_and_tools_valid(self) -> None:
        # Keep the non-RAM dimensions valid so this fixture isolates the
        # measured MemTotal boundary used by the remote preflight.
        valid_other_resources = {"free_gib": 400, "missing_commands": []}
        nominal_bytes = 64 * module.BYTES_PER_GIB
        # Integer bytes must round the lower bound upward: accepting
        # nominal * 0.95 means accepting no less than the first whole byte at
        # or above that rational threshold.
        expected_required = nominal_bytes - nominal_bytes * module.RAM_ALLOWANCE_PERCENT // 100
        self.assertEqual(
            module.ram_preflight_measurement(64, 62 * module.BYTES_PER_GIB)["ram_required_bytes"],
            expected_required,
        )

        passing = {
            **module.ram_preflight_measurement(64, 62 * module.BYTES_PER_GIB),
            **valid_other_resources,
        }
        failing = {
            **module.ram_preflight_measurement(64, 16 * module.BYTES_PER_GIB),
            **valid_other_resources,
        }
        self.assertTrue(passing["ram_passed"])
        self.assertEqual(passing["ram_observed_bytes"], 62 * module.BYTES_PER_GIB)
        self.assertEqual(passing["free_gib"], 400)
        self.assertEqual(passing["missing_commands"], [])
        self.assertFalse(failing["ram_passed"])
        self.assertEqual(failing["ram_observed_bytes"], 16 * module.BYTES_PER_GIB)
        self.assertEqual(failing["free_gib"], 400)
        self.assertEqual(failing["missing_commands"], [])

    def test_stage_inventory_round_trip_verifies_without_ssh(self) -> None:
        args = module.build_parser().parse_args(self.base)
        plan = module.make_plan(args)
        self.assertIsNotNone(plan.inventory)
        archive_path = self.root / "stage.tar"
        with archive_path.open("wb") as stream:
            module.write_stage_tar(stream, plan)
        extracted = self.root / "remote-run"
        extracted.mkdir()
        with tarfile.open(archive_path, "r") as archive:
            archive.extractall(extracted)
        verifier = extracted / "provenance" / "verify-source.py"
        report = extracted / "provenance" / "verification.json"
        result = subprocess.run(
            [sys.executable, str(verifier), str(extracted), str(report)],
            text=True, capture_output=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        value = json.loads(result.stdout)
        self.assertEqual(value["status"], "passed")
        self.assertEqual(value["inventory_sha256"], plan.inventory.sha256)
        self.assertIn(
            "source/Scripts/validate-meomeo-app-resources.py",
            {row["path"] for row in plan.inventory.payload["records"]},
        )
        self.assertTrue((extracted / "source/Scripts/validate-meomeo-app-resources.py").is_file())
        self.assertIn(
            "source/Scripts/validate-default-wallpaper.py",
            {row["path"] for row in plan.inventory.payload["records"]},
        )
        self.assertTrue((extracted / "source/Scripts/validate-default-wallpaper.py").is_file())
        self.assertIn(
            "source/Scripts/patch-guest-safety-center.py",
            {row["path"] for row in plan.inventory.payload["records"]},
        )
        self.assertTrue((extracted / "source/Scripts/patch-guest-safety-center.py").is_file())
        self.assertIn(
            "source/Scripts/patch-guest-permission-dialog.py",
            {row["path"] for row in plan.inventory.payload["records"]},
        )
        self.assertTrue((extracted / "source/Scripts/patch-guest-permission-dialog.py").is_file())

    def test_render_verifier_rejects_missing_permission_dialog_helper(self) -> None:
        args = module.build_parser().parse_args(self.base)
        plan = module.make_plan(args)
        archive_path = self.root / "stage.tar"
        with archive_path.open("wb") as stream:
            module.write_stage_tar(stream, plan)
        extracted = self.root / "remote-run"
        extracted.mkdir()
        with tarfile.open(archive_path, "r") as archive:
            archive.extractall(extracted)

        helper = extracted / "source/Scripts/patch-guest-permission-dialog.py"
        self.assertTrue(helper.is_file())
        helper.unlink()
        report = extracted / "provenance" / "verification-missing-helper.json"
        result = subprocess.run(
            [sys.executable, str(extracted / "provenance" / "verify-source.py"), str(extracted), str(report)],
            text=True, capture_output=True, check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("source/Scripts/patch-guest-permission-dialog.py", result.stderr)

    def test_transfer_streams_tar_to_local_receiver_and_detaches_closed_stdin(self) -> None:
        args = module.build_parser().parse_args(self.base)
        original = module.make_plan(args)
        remote_root = self.root / f"remote-root-{len(list(self.root.iterdir()))}"
        plan = module.Plan(
            original.alias,
            original.identity_file,
            original.known_hosts_file,
            module.paths_for(str(remote_root), original.paths.run_id),
            original.jobs,
            original.min_ram,
            original.min_free,
            original.bundle,
            original.inventory,
        )
        Path(plan.paths.run).mkdir(parents=True)
        receiver = (
            "import pathlib, sys, tarfile; "
            "root=pathlib.Path(sys.argv[1]); root.mkdir(parents=True, exist_ok=True); "
            "tarfile.open(fileobj=sys.stdin.buffer, mode='r|*').extractall(root)"
        )

        def local_receiver(*_args: object, **_kwargs: object) -> list[str]:
            return [sys.executable, "-c", receiver, plan.paths.run]

        with patch.object(module, "ssh_argv", side_effect=local_receiver):
            module.transfer(plan)

        report = Path(plan.paths.run) / "provenance" / "verification.json"
        result = subprocess.run(
            [sys.executable, str(Path(plan.paths.run) / "provenance" / "verify-source.py"), plan.paths.run, str(report)],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["status"], "passed")

    def _reuse_fixture(self, reuse: bool = True) -> tuple[object, Path, Path, Path, str, str]:
        """Create an owned remote-root fixture and stage a new run locally."""
        source_id = "223e4567-e89b-12d3-a456-426614174000"
        new_id = "123e4567-e89b-12d3-a456-426614174000"
        arguments = [*self.base, "--run-id", new_id]
        if reuse:
            arguments.extend(["--reuse-gms-from-run", source_id])
        plan = module.make_plan(module.build_parser().parse_args(arguments))
        remote_root = self.root / f"remote-root-{len(list(self.root.iterdir()))}"
        remote_root.mkdir()
        old = module.paths_for(str(remote_root), source_id)
        new = module.paths_for(str(remote_root), new_id)
        Path(old.google).mkdir(parents=True)
        Path(old.google).chmod(0o755)
        for item in self.bundle.rglob("*"):
            destination = Path(old.google) / item.relative_to(self.bundle)
            if item.is_dir():
                destination.mkdir()
            else:
                destination.write_bytes(item.read_bytes())
        Path(new.run).mkdir(parents=True)
        Path(new.status).write_text(json.dumps({"run_id": new_id}), encoding="utf-8")
        with (self.root / "stage.tar").open("wb") as stream:
            module.write_stage_tar(stream, plan)
        with tarfile.open(self.root / "stage.tar", "r") as archive:
            archive.extractall(new.run)
        return plan, remote_root, Path(old.google), Path(new.run), source_id, new_id

    def _run_reuse_script(self, remote_root: Path, new_run: Path, source_id: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-c", module.REMOTE_REUSE_GMS, str(remote_root), str(new_run), source_id],
            text=True, capture_output=True, check=False,
        )

    def test_explicit_reuse_copies_bytes_and_leaves_prior_bundle_unchanged(self) -> None:
        plan, remote_root, old_bundle, new_run, source_id, _ = self._reuse_fixture()
        old_snapshot = {
            item.relative_to(old_bundle).as_posix(): item.read_bytes()
            for item in old_bundle.rglob("*") if item.is_file()
        }
        previous_umask = os.umask(0o077)
        try:
            result = self._run_reuse_script(remote_root, new_run, source_id)
        finally:
            os.umask(previous_umask)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["file_count"], 4)
        self.assertEqual((new_run / "inputs" / "google-bundle").stat().st_mode & 0o777, 0o755)
        for relative, old_bytes in old_snapshot.items():
            copied = new_run / "inputs" / "google-bundle" / relative
            self.assertEqual(copied.read_bytes(), old_bytes)
            self.assertNotEqual(copied.stat().st_ino, (old_bundle / relative).stat().st_ino)
        self.assertEqual(
            old_snapshot,
            {item.relative_to(old_bundle).as_posix(): item.read_bytes()
             for item in old_bundle.rglob("*") if item.is_file()},
        )
        self.assertEqual(plan.inventory.sha256, json.loads(
            (new_run / "provenance/source-inventory.json").read_text(encoding="utf-8")
        )["inventory_sha256"])
        report = new_run / "provenance" / "verification.json"
        verified = subprocess.run(
            [sys.executable, str(new_run / "provenance" / "verify-source.py"), str(new_run), str(report)],
            text=True, capture_output=True, check=False,
        )
        self.assertEqual(verified.returncode, 0, verified.stderr)
        verification = json.loads(verified.stdout)
        self.assertEqual(verification["status"], "passed")
        self.assertEqual(verification["reused_google_bundle_file_count"], 4)
        self.assertTrue(verification["reused_google_bundle_files_verified"])

    def test_reuse_tar_omits_bundle_bytes_but_default_tar_keeps_them(self) -> None:
        reuse_plan, _root, _old, _new, _source_id, _new_id = self._reuse_fixture(reuse=True)
        with (self.root / "stage.tar").open("rb") as stream:
            members = tarfile.open(fileobj=stream, mode="r:").getnames()
        self.assertFalse(any(name.startswith("inputs/google-bundle") for name in members))
        default_plan, _root, _old, _new, _source_id, _new_id = self._reuse_fixture(reuse=False)
        with (self.root / "stage.tar").open("wb") as stream:
            module.write_stage_tar(stream, default_plan)
        with tarfile.open(self.root / "stage.tar", "r") as archive:
            members = archive.getnames()
            self.assertIn("inputs/google-bundle/GmsCore.apk", members)
            self.assertEqual(
                archive.extractfile("inputs/google-bundle/GmsCore.apk").read(),
                (self.bundle / "GmsCore.apk").read_bytes(),
            )

    def test_reuse_hash_mismatch_fails_before_launch(self) -> None:
        plan, remote_root, old_bundle, new_run, source_id, _ = self._reuse_fixture()
        (old_bundle / "GmsCore.apk").write_bytes(b"tampered")
        args = module.build_parser().parse_args(self.base + ["--run-id", plan.paths.run_id, "--reuse-gms-from-run", source_id, "--execute"])
        calls: list[str] = []

        def fake_ssh(_plan: object, remote: list[str], input_data: bytes | None = None, timeout: int = 300) -> module.Result:
            if input_data == module.REMOTE_REUSE_GMS.encode():
                result = self._run_reuse_script(remote_root, new_run, source_id)
                return module.Result(result.returncode, result.stdout, result.stderr)
            raise AssertionError(f"unexpected SSH call: {remote}")

        with patch.object(module, "preflight", return_value={"status": "passed"}), \
             patch.object(module, "prepare"), patch.object(module, "transfer"), \
             patch.object(module, "ssh", side_effect=fake_ssh), \
             patch.object(module, "launch", side_effect=lambda _plan: calls.append("launch")):
            with self.assertRaises(module.RemoteGuestError):
                module.execute_new(plan, args)
        self.assertEqual(calls, [])

    def test_reuse_rejects_prior_symlink(self) -> None:
        _plan, remote_root, old_bundle, new_run, source_id, _ = self._reuse_fixture()
        target = old_bundle / "GmsCore.apk"
        target.unlink()
        target.symlink_to("Phonesky.apk")
        result = self._run_reuse_script(remote_root, new_run, source_id)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("regular file", result.stderr)

    def test_reuse_option_rejects_same_or_unsafe_uuid_before_transport(self) -> None:
        error = io.StringIO()
        same = [*self.base, "--reuse-gms-from-run", self.run_id]
        with redirect_stderr(error):
            self.assertEqual(module.main(same), 2)
        self.assertIn("cannot name the new run", error.getvalue())
        error.seek(0); error.truncate(0)
        unsafe = [*self.base, "--reuse-gms-from-run", "../../old-run"]
        with redirect_stderr(error):
            self.assertEqual(module.main(unsafe), 2)
        self.assertIn("lower-case UUID", error.getvalue())


if __name__ == "__main__":
    unittest.main()
