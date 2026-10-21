#!/usr/bin/env python3
"""Tests for the create-only ANGLE 0019 package derivation boundary."""

from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import stat
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "derive-angle-0019-candidate-system.py"


def load_helper():
    spec = importlib.util.spec_from_file_location("derive_angle_0019_candidate_test", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class DeriveAngle0019CandidateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.helper = load_helper()

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-angle-0019-test-")
        self.root = Path(self.temp.name)
        self.base = self.root / "base"
        self.base.mkdir(mode=0o700)
        self.artifact_rel = self.helper.TARGET_ARTIFACT
        artifact = self.base / self.artifact_rel
        artifact.parent.mkdir(mode=0o755, parents=True)
        artifact.write_bytes(b"base ANGLE GLESv2 dylib")
        for rel, payload in {
            "emulator/lib64/gles_angle/libEGL.dylib": b"base ANGLE EGL",
            "emulator/lib64/libgfxstream_backend.dylib": b"base gfxstream backend",
            "emulator/emulator": b"host engine",
            "platform-tools/adb": b"host adb",
            "emulator/NOTICE.csv": b"notices",
        }.items():
            path = self.base / rel
            path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
            path.write_bytes(payload)

        self.guest_path = self.base / "provenance/guest/managed-guest-provenance.json"
        self.guest_path.parent.mkdir(mode=0o755, parents=True)
        self.guest_path.write_text(
            json.dumps({
                "schema": self.helper.GUEST_SCHEMA,
                "product": "MeoMeoPlayer",
                "product_id": "meomeo_arm64",
                "source_tag": "android-16.0.0_r4",
                "images": {},
                "root_service": "meomeorootd",
                "root_client": "su",
            }, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        self.host_path = self.base / self.helper.HOST_RELATIVE
        self.host_path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        self.host_path.write_text(
            json.dumps({
                "schema": self.helper.HOST_SCHEMA,
                "product": "MeoMeoPlayer",
                "engine_path": "emulator/emulator",
                "target": "darwin_aarch64",
                "derived_iosurface_transport_layer": {
                    "schema": "meomeoplayer.managed-android-host-iosurface-reference.v1",
                    "production_rollout_accepted": False,
                },
            }, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        self.release = "meomeo-android-iosurface-new0018r1-1de6e805-v2-candidate-test"
        self.refresh_manifest(self.release)

        self.staged = self.root / "staged-libGLESv2.dylib"
        self.staged.write_bytes(b"ANGLE 0019 rebuilt GLESv2 dylib")
        self.patch = ROOT / "NativeRuntime/AndroidEngine/patches" / self.helper.PATCH_NAME
        self.source_before = self.root / "FrameBufferMtl.before.mm"
        self.source_after = self.root / "FrameBufferMtl.after.mm"
        self.source_before.write_text("old FrameBufferMtl source\n", encoding="utf-8")
        self.source_after.write_text("new FrameBufferMtl source with ANGLE 0019\n", encoding="utf-8")
        self.codesign = self.root / "codesign-stub"
        self.codesign.write_text(
            """#!/usr/bin/env python3
import hashlib
import sys
path = sys.argv[-1]
if '--verify' in sys.argv:
    raise SystemExit(0)
digest = hashlib.sha256(open(path, 'rb').read()).hexdigest()
print('Executable=' + path, file=sys.stderr)
print('Identifier=org.meomeo.angle.glesv2', file=sys.stderr)
print('Format=Mach-O thin (arm64)', file=sys.stderr)
print('CodeDirectory v=20500', file=sys.stderr)
print('CandidateCDHashFull sha256=' + digest, file=sys.stderr)
print('Signature=adhoc', file=sys.stderr)
""",
            encoding="utf-8",
        )
        self.codesign.chmod(self.codesign.stat().st_mode | stat.S_IXUSR)
        self.receipt = self.root / "angle-0019-receipt.json"
        self.write_receipt()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def digest(self, path: Path) -> str:
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def refresh_manifest(self, release: str | None = None) -> None:
        manifest_path = self.base / "system.json"
        manifest = {
            "schema": self.helper.SYSTEM_SCHEMA,
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "release_id": release or self.release,
            "guest_source_provenance": {
                "path": "provenance/guest/managed-guest-provenance.json",
                "sha256": self.digest(self.guest_path),
            },
            "host_source_provenance": {
                "path": self.helper.HOST_RELATIVE,
                "sha256": self.digest(self.host_path),
            },
        }
        manifest["files"] = self.helper.inventory(self.base)
        manifest_path.write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")

    def write_receipt(self) -> None:
        base_manifest = self.base / "system.json"
        staged_digest = self.digest(self.staged)
        base_digest = self.digest(self.base / self.artifact_rel)
        self.receipt.write_text(
            json.dumps({
                "schema": self.helper.RECEIPT_SCHEMA,
                "product": "MeoMeoPlayer",
                "target": "darwin_aarch64",
                "status": "built_candidate_external_incremental",
                "scope_status": "candidate_only_not_installed",
                "production_rollout_accepted": False,
                "base_system": {
                    "release_id": self.release,
                    "manifest_sha256": self.digest(base_manifest),
                    "artifact_path": self.artifact_rel,
                    "artifact_sha256": base_digest,
                },
                "angle_artifact": {
                    "path": self.artifact_rel,
                    "before_sha256": base_digest,
                    "after_sha256": staged_digest,
                    "sha256": staged_digest,
                    "size": self.staged.stat().st_size,
                },
                "source_patch": {
                    "applied": True,
                    "shared_checkout_mutated": False,
                    "target_path": self.helper.SOURCE_RELATIVE_PATH,
                    "patch": {"path": str(self.patch), "sha256": self.digest(self.patch)},
                    "files": [{
                        "relative_path": self.helper.SOURCE_RELATIVE_PATH,
                        "before_path": str(self.source_before),
                        "before_sha256": self.digest(self.source_before),
                        "after_path": str(self.source_after),
                        "after_sha256": self.digest(self.source_after),
                    }],
                },
                "build": {
                    "incremental_rebuild": True,
                    "full_release_build": False,
                    "install": False,
                    "runtime_launch": False,
                    "software_rendering_fallback": False,
                },
                "signing": {
                    "verification": "passed",
                    "identity": "adhoc",
                    "identifier": "org.meomeo.angle.glesv2",
                    "cdhash_full": staged_digest,
                },
                "unchanged_artifacts": [
                    {"path": rel, "sha256": self.digest(self.base / rel)}
                    for rel in self.helper.REQUIRED_UNCHANGED_ARTIFACTS
                ],
                "inventory": {
                    "base_manifest_sha256": self.digest(base_manifest),
                    "changed_paths": [self.artifact_rel],
                },
            }, sort_keys=True) + "\n",
            encoding="utf-8",
        )

    def derive(self, output: Path | None = None) -> dict:
        args = self.helper.parse_args([
            "--base-system", str(self.base),
            "--staged-artifact", str(self.staged),
            "--receipt", str(self.receipt),
            "--output", str(output or (self.root / "candidate")),
            "--release-id", "meomeo-angle-new0019-candidate-test",
            "--codesign-tool", str(self.codesign),
        ])
        return self.helper.derive(args)

    def test_compact_cdhash_format_remains_supported(self) -> None:
        compact = self.root / "codesign-compact-stub"
        compact.write_text(
            self.codesign.read_text(encoding="utf-8").replace(
                "CandidateCDHashFull sha256=", "CandidateCDHashFull="
            ),
            encoding="utf-8",
        )
        compact.chmod(compact.stat().st_mode | stat.S_IXUSR)
        observed = self.helper.run_codesign(self.staged, "compact-format fixture", compact)
        self.assertEqual(observed["CandidateCDHashFull"], self.digest(self.staged))

    def test_derives_only_the_rebuilt_glesv2_and_preserves_guest_and_host(self) -> None:
        guest_before = self.guest_path.read_bytes()
        host_before = copy.deepcopy(json.loads(self.host_path.read_text(encoding="utf-8")))
        base_entries = self.helper.inventory(self.base)
        result = self.derive()
        output = Path(result["package"])
        self.assertTrue(output.is_dir())
        self.assertEqual((output / self.artifact_rel).read_bytes(), self.staged.read_bytes())
        self.assertEqual((output / "provenance/guest/managed-guest-provenance.json").read_bytes(), guest_before)
        for rel in self.helper.REQUIRED_UNCHANGED_ARTIFACTS:
            self.assertEqual(self.digest(output / rel), self.digest(self.base / rel), rel)
        host = json.loads((output / self.helper.HOST_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(host["derived_iosurface_transport_layer"], host_before["derived_iosurface_transport_layer"])
        self.assertFalse(host["derived_angle_0019_layer"]["production_rollout_accepted"])
        self.assertEqual(host["derived_angle_0019_layer"]["artifact_path"], self.artifact_rel)
        manifest = json.loads((output / "system.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["release_id"], "meomeo-angle-new0019-candidate-test")
        base_map = {row["path"]: row for row in base_entries}
        candidate_map = {row["path"]: row for row in self.helper.inventory(output)}
        for path, row in base_map.items():
            if path not in {self.artifact_rel, self.helper.HOST_RELATIVE}:
                self.assertEqual(candidate_map[path], row, path)
        delta = json.loads((output / self.helper.DELTA_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(delta["changed_paths"], [
            self.artifact_rel,
            self.helper.HOST_RELATIVE,
            self.helper.RECEIPT_RELATIVE,
            self.helper.DELTA_RELATIVE,
            "system.json",
        ])
        self.assertFalse(delta["policy"]["production_rollout_accepted"])

    def test_stale_receipt_is_rejected(self) -> None:
        receipt = json.loads(self.receipt.read_text(encoding="utf-8"))
        receipt["base_system"]["manifest_sha256"] = "0" * 64
        self.receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "stale: base manifest"):
            self.derive(self.root / "stale-output")
        self.assertFalse((self.root / "stale-output").exists())

    def test_unexpected_unchanged_artifact_change_is_rejected(self) -> None:
        receipt = json.loads(self.receipt.read_text(encoding="utf-8"))
        receipt["unchanged_artifacts"][0]["sha256"] = "1" * 64
        self.receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "stale for unchanged artifact"):
            self.derive(self.root / "unexpected-output")
        self.assertFalse((self.root / "unexpected-output").exists())

    def test_signer_digest_mismatch_is_rejected(self) -> None:
        receipt = json.loads(self.receipt.read_text(encoding="utf-8"))
        receipt["signing"]["cdhash_full"] = "f" * 64
        self.receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "cdhash_full"):
            self.derive(self.root / "unsigned-output")
        self.assertFalse((self.root / "unsigned-output").exists())

    def test_source_after_tamper_is_rejected(self) -> None:
        self.source_after.write_text("tampered source\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "source after file"):
            self.derive(self.root / "source-tamper-output")
        self.assertFalse((self.root / "source-tamper-output").exists())

    def test_output_symlink_alias_to_documents_is_rejected(self) -> None:
        documents = self.root / "Documents"
        documents.mkdir()
        alias = self.root / "documents-alias"
        alias.symlink_to(documents, target_is_directory=True)
        with self.assertRaisesRegex(self.helper.DeriveError, "outside Documents"):
            self.derive(alias / "candidate")

    def test_output_symlink_alias_to_base_is_rejected(self) -> None:
        alias = self.root / "base-alias"
        alias.symlink_to(self.base, target_is_directory=True)
        with self.assertRaisesRegex(self.helper.DeriveError, "overlap"):
            self.derive(alias / "candidate")

    def test_accepted_iosurface_base_is_rejected_without_rewrite(self) -> None:
        host = json.loads(self.host_path.read_text(encoding="utf-8"))
        host["derived_iosurface_transport_layer"]["production_rollout_accepted"] = True
        self.host_path.write_text(json.dumps(host, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest()
        with self.assertRaisesRegex(self.helper.DeriveError, "production_rollout_accepted"):
            self.derive(self.root / "accepted-output")
        self.assertTrue(json.loads(self.host_path.read_text(encoding="utf-8"))["derived_iosurface_transport_layer"]["production_rollout_accepted"])


if __name__ == "__main__":
    unittest.main()

