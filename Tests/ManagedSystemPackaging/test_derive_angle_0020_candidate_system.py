#!/usr/bin/env python3
"""Tests for the create-only ANGLE 0020 package derivation boundary."""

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
SCRIPT = ROOT / "Scripts" / "derive-angle-0020-candidate-system.py"


def load_helper():
    spec = importlib.util.spec_from_file_location("derive_angle_0020_candidate_test", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class DeriveAngle0020CandidateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.helper = load_helper()

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-angle-0020-test-")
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
                "derived_angle_0019_layer": {
                    "schema": "meomeoplayer.managed-android-host-angle-0019-reference.v1",
                    "artifact_path": self.artifact_rel,
                    "production_rollout_accepted": False,
                },
            }, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        self.release = "meomeo-android-iosurface-new0019-angle-old-guest-candidate-test"
        self.refresh_manifest(self.release)

        self.staged = self.root / "staged-libGLESv2.dylib"
        self.staged.write_bytes(b"ANGLE 0020 rebuilt GLESv2 dylib")
        self.patch = ROOT / "NativeRuntime/AndroidEngine/patches" / self.helper.PATCH_NAME
        receipt_source = Path(
            "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/"
            "new0020-metal-render-target-move-format-20261022/build/new0020-angle-candidate-receipt.json"
        )
        source = json.loads(receipt_source.read_text(encoding="utf-8"))["source"]
        self.source_before = self.root / "RenderTargetMtl.before.mm"
        self.source_after = self.root / "RenderTargetMtl.after.mm"
        self.source_mirror = self.root / "RenderTargetMtl.mirror.mm"
        self.canonical_source = self.root / "RenderTargetMtl.canonical.mm"
        self.source_framebuffer = self.root / "FrameBufferMtl.mm"
        for destination, source_path in [
            (self.source_before, Path(source["base_source_path"])),
            (self.source_after, Path(source["candidate_source_path"])),
            (self.source_mirror, Path(source["candidate_source_mirror_path"])),
            (self.canonical_source, Path(source["canonical_source_path"])),
            (self.source_framebuffer, Path(source["base_source_path"]).with_name("FrameBufferMtl.mm")),
        ]:
            destination.write_bytes(source_path.read_bytes())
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
        self.receipt = self.root / "angle-0020-receipt.json"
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
                "source": {
                    "project": "ANGLE",
                    "baseline_commit": "901e32aa9923b05c3a2af846bf8a28fc79c93d0be",
                    "base_source_path": str(self.source_before),
                    "base_source_sha256": self.digest(self.source_before),
                    "candidate_source_path": str(self.source_after),
                    "candidate_source_sha256": self.digest(self.source_after),
                    "candidate_source_mirror_path": str(self.source_mirror),
                    "candidate_source_mirror_sha256": self.digest(self.source_mirror),
                    "candidate_mirrors_equal": True,
                    "canonical_source_path": str(self.canonical_source),
                    "canonical_source_sha256": self.digest(self.canonical_source),
                    "canonical_source_modified": False,
                    "candidate_framebuffer_sha256": self.digest(self.source_framebuffer),
                    "new0019_framebuffer_candidate_sha256": self.digest(self.source_framebuffer),
                    "forward_apply_and_byte_compare": "pass; patch applied cleanly to an isolated 0019 candidate copy; build/external mirror matches",
                },
                "patch": {
                    "path": str(self.patch),
                    "sha256": self.digest(self.patch),
                    "target": self.helper.SOURCE_RELATIVE_PATH,
                    "preimage_sha256": self.digest(self.source_before),
                    "postimage_sha256": self.digest(self.source_after),
                    "applies_after": {
                        "name": "new0019-metal-read-target-refresh.patch",
                        "path": str(ROOT / "NativeRuntime/AndroidEngine/patches/new0019-metal-read-target-refresh.patch"),
                        "sha256": self.digest(ROOT / "NativeRuntime/AndroidEngine/patches/new0019-metal-read-target-refresh.patch"),
                        "candidate_framebuffer_sha256": self.digest(self.source_framebuffer),
                    },
                },
                "build": {
                    "architecture": "arm64",
                    "sdk_version": "27.0",
                    "ninja_exit_code": 0,
                    "incremental_rebuild": True,
                    "software_rendering_fallback": False,
                    "old_candidate_artifact": {
                        "path": str(self.root / "old" / "libGLESv2.dylib"),
                        "sha256": base_digest,
                        "size": (self.base / self.artifact_rel).stat().st_size,
                    },
                    "old_candidate_sha256": base_digest,
                    "old_candidate_sha256_from_receipt": base_digest,
                    "old_candidate_mutated": False,
                    "old_candidate_source_target_unchanged": True,
                    "staged_artifact": {
                        "path": str(self.staged),
                        "sha256": staged_digest,
                        "size": self.staged.stat().st_size,
                    },
                },
                "runtime": {
                    "installed": False,
                    "launched": False,
                    "runtime_900_soak": False,
                    "vm_modified": False,
                    "canonical_engine_modified": False,
                    "canonical_source_modified": False,
                    "applications_modified": False,
                    "software_rendering_fallback": False,
                },
                "signing": {
                    "verification": "passed",
                    "identity": "adhoc",
                    "identifier": "org.meomeo.angle.glesv2",
                    "candidate_cdhash_full": staged_digest,
                },
                "abi_check": {
                    "missing_base_exports": 0,
                    "additional_exports": 0,
                    "required_base_exports_preserved": True,
                },
                "regression": {
                    "base_exit_code": 1,
                    "patched_exit_code": 0,
                    "actual_metal_texture": True,
                    "software_rendering_fallback": False,
                    "fix_check": "pass; base reproduces the format loss and candidate source passes direct move plus vector relocation",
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
            "--release-id", "meomeo-angle-new0020-candidate-test",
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
        self.assertFalse(host["derived_angle_0020_layer"]["production_rollout_accepted"])
        self.assertEqual(host["derived_angle_0020_layer"]["artifact_path"], self.artifact_rel)
        self.assertEqual(host["derived_angle_0020_layer"]["parent_angle_layer"], "derived_angle_0019_layer")
        manifest = json.loads((output / "system.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["release_id"], "meomeo-angle-new0020-candidate-test")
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
        receipt["source"]["base_source_sha256"] = "0" * 64
        self.receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "source base file"):
            self.derive(self.root / "stale-output")
        self.assertFalse((self.root / "stale-output").exists())

    def test_parent_0019_patch_hash_mismatch_is_rejected(self) -> None:
        receipt = json.loads(self.receipt.read_text(encoding="utf-8"))
        receipt["patch"]["applies_after"]["sha256"] = "1" * 64
        self.receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "patch parent hash"):
            self.derive(self.root / "unexpected-output")
        self.assertFalse((self.root / "unexpected-output").exists())

    def test_signer_digest_mismatch_is_rejected(self) -> None:
        receipt = json.loads(self.receipt.read_text(encoding="utf-8"))
        receipt["signing"]["candidate_cdhash_full"] = "f" * 64
        self.receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "cdhash_full"):
            self.derive(self.root / "unsigned-output")
        self.assertFalse((self.root / "unsigned-output").exists())

    def test_source_after_tamper_is_rejected(self) -> None:
        self.source_after.write_text("tampered source\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "source candidate file"):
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

    def test_accepted_0019_base_is_rejected_without_rewrite(self) -> None:
        host = json.loads(self.host_path.read_text(encoding="utf-8"))
        host["derived_angle_0019_layer"]["production_rollout_accepted"] = True
        self.host_path.write_text(json.dumps(host, sort_keys=True) + "\n", encoding="utf-8")
        self.refresh_manifest()
        with self.assertRaisesRegex(self.helper.DeriveError, "base ANGLE 0019 layer"):
            self.derive(self.root / "accepted-0019-output")
        self.assertTrue(json.loads(self.host_path.read_text(encoding="utf-8"))["derived_angle_0019_layer"]["production_rollout_accepted"])


if __name__ == "__main__":
    unittest.main()

