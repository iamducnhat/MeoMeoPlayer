#!/usr/bin/env python3
"""Tests for the create-only GPU composition diagnostics 0021 boundary."""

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
SCRIPT = ROOT / "Scripts" / "derive-gpu-compose-0021-candidate-system.py"
PATCH = ROOT / "NativeRuntime/AndroidEngine/patches/new0021-gpu-compose-blit-diagnostics.patch"


def load_helper():
    spec = importlib.util.spec_from_file_location("derive_gpu_compose_0021_candidate_test", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class DeriveGpuCompose0021CandidateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.helper = load_helper()

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-gpu-compose-0021-test-")
        self.root = Path(self.temp.name)
        self.base = self.root / "base-0020"
        self.base.mkdir(mode=0o700)
        self.angle_rel = self.helper.ANGLE_PATH
        self.gfx_rel = self.helper.GFXSTREAM_PATH
        for rel, payload in {
            self.angle_rel: b"base ANGLE 0020",
            self.gfx_rel: b"base gfxstream 0018r1",
            "emulator/lib64/gles_angle/libEGL.dylib": b"base EGL",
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
                    "artifact_path": self.angle_rel,
                    "production_rollout_accepted": False,
                },
                "derived_angle_0020_layer": {
                    "schema": "meomeoplayer.managed-android-host-angle-0020-reference.v1",
                    "release_id": "meomeo-angle-0020-test",
                    "base_release_id": "meomeo-angle-0019-test",
                    "artifact_path": self.angle_rel,
                    "candidate_receipt_path": "provenance/host/new0020-angle-candidate-receipt.json",
                    "delta_provenance_path": "provenance/host/new0020-angle-candidate-delta.json",
                    "parent_angle_layer": "derived_angle_0019_layer",
                    "production_rollout_accepted": False,
                },
            }, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        for rel, payload in {
            "provenance/host/new0020-angle-candidate-receipt.json": b"0020 receipt",
            "provenance/host/new0020-angle-candidate-delta.json": b"0020 delta",
        }.items():
            path = self.base / rel
            path.write_bytes(payload)
        self.refresh_manifest("meomeo-angle-0020-test")

        self.staged_angle = self.root / "staged-angle.dylib"
        self.staged_angle.write_bytes(b"0021 ANGLE diagnostics")
        self.staged_gfx = self.root / "staged-gfxstream.dylib"
        self.staged_gfx.write_bytes(b"0021 gfxstream diagnostics")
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
print('Identifier=org.meomeo.test.' + ('angle' if 'staged-angle' in path else 'gfxstream'), file=sys.stderr)
print('Format=Mach-O thin (arm64)', file=sys.stderr)
print('CodeDirectory v=20500', file=sys.stderr)
print('CandidateCDHashFull sha256=' + digest, file=sys.stderr)
print('Signature=adhoc', file=sys.stderr)
""",
            encoding="utf-8",
        )
        self.codesign.chmod(self.codesign.stat().st_mode | stat.S_IXUSR)
        self.angle_receipt = self.root / "angle-receipt.json"
        self.gfx_receipt = self.root / "gfxstream-receipt.json"
        self.write_receipts()

    def tearDown(self) -> None:
        self.temp.cleanup()

    @staticmethod
    def digest_bytes(data: bytes) -> str:
        return hashlib.sha256(data).hexdigest()

    def digest(self, path: Path) -> str:
        return self.digest_bytes(path.read_bytes())

    def refresh_manifest(self, release: str) -> None:
        manifest = {
            "schema": self.helper.SYSTEM_SCHEMA,
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "release_id": release,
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
        (self.base / "system.json").write_text(
            json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8"
        )

    def receipt(self, component: str, staged: Path, base: Path) -> dict:
        target_paths = sorted(self.helper.REQUIRED_PATCH_TARGETS[component])
        return {
            "schema": self.helper.RECEIPT_SCHEMA,
            "product": "MeoMeoPlayer",
            "target": "darwin_aarch64",
            "status": "built_candidate_external_incremental",
            "scope_status": "candidate_only_not_installed",
            "component": component,
            "source": {
                "project": "ANGLE" if component == "angle" else "gfxstream",
                "candidate_mirrors_equal": True,
                "canonical_source_modified": False,
            },
            "patch": {
                "path": str(PATCH),
                "sha256": self.digest(PATCH),
                "target_paths": target_paths,
            },
            "build": {
                "architecture": "arm64",
                "sdk_version": "27.0",
                "ninja_exit_code": 0,
                "software_rendering_fallback": False,
                "old_candidate_artifact": {
                    "path": str(base),
                    "sha256": self.digest(base),
                    "mutated": False,
                },
                "staged_artifact": {
                    "path": str(staged),
                    "sha256": self.digest(staged),
                    "size": staged.stat().st_size,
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
                "identifier": "org.meomeo.test." + component,
                "candidate_cdhash_full": self.digest(staged),
            },
        }

    def write_receipts(self) -> None:
        self.angle_receipt.write_text(
            json.dumps(self.receipt("angle", self.staged_angle, self.base / self.angle_rel), sort_keys=True) + "\n",
            encoding="utf-8",
        )
        self.gfx_receipt.write_text(
            json.dumps(self.receipt("gfxstream", self.staged_gfx, self.base / self.gfx_rel), sort_keys=True) + "\n",
            encoding="utf-8",
        )

    def args(self, output: Path) -> list[str]:
        return [
            "--base-system", str(self.base),
            "--staged-angle", str(self.staged_angle),
            "--staged-gfxstream", str(self.staged_gfx),
            "--angle-receipt", str(self.angle_receipt),
            "--gfxstream-receipt", str(self.gfx_receipt),
            "--output", str(output),
            "--release-id", "meomeo-gpu-compose-0021-test",
            "--codesign-tool", str(self.codesign),
        ]

    def derive(self, output: Path) -> dict:
        return self.helper.derive(self.helper.parse_args(self.args(output)))

    def test_positive_derivation_replaces_only_two_host_artifacts(self) -> None:
        output = self.root / "derived-0021"
        result = self.derive(output)
        self.assertEqual(result["status"], "staged_candidate_only")
        self.assertFalse(result["production_rollout_accepted"])
        self.assertFalse(result["software_rendering_fallback"])
        self.assertEqual((output / self.angle_rel).read_bytes(), self.staged_angle.read_bytes())
        self.assertEqual((output / self.gfx_rel).read_bytes(), self.staged_gfx.read_bytes())
        self.assertEqual((output / "provenance/guest/managed-guest-provenance.json").read_bytes(), self.guest_path.read_bytes())
        host = json.loads((output / self.helper.HOST_RELATIVE).read_text(encoding="utf-8"))
        layer = host["derived_gpu_diagnostics_0021_layer"]
        self.assertFalse(layer["production_rollout_accepted"])
        self.assertEqual(layer["parent_angle_layer"], "derived_angle_0020_layer")
        self.assertEqual(layer["artifact_paths"], [self.angle_rel, self.gfx_rel])
        delta = json.loads((output / self.helper.DELTA_RELATIVE).read_text(encoding="utf-8"))
        self.assertTrue(delta["policy"]["diagnostics_opt_in_only"])
        self.assertEqual(set(delta["changed_paths"]), {
            self.angle_rel, self.gfx_rel, self.helper.HOST_RELATIVE,
            self.helper.ANGLE_RECEIPT_RELATIVE, self.helper.GFXSTREAM_RECEIPT_RELATIVE,
            self.helper.DELTA_RELATIVE, "system.json",
        })

    def test_rejects_missing_second_component_receipt(self) -> None:
        self.gfx_receipt.unlink()
        with self.assertRaisesRegex(self.helper.DeriveError, "0021 gfxstream receipt"):
            self.derive(self.root / "missing-receipt")

    def test_rejects_staged_artifact_hash_mismatch(self) -> None:
        receipt = json.loads(self.angle_receipt.read_text(encoding="utf-8"))
        receipt["build"]["staged_artifact"]["sha256"] = "0" * 64
        self.angle_receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "staged 0021 angle artifact differs"):
            self.derive(self.root / "wrong-staged-hash")

    def test_rejects_software_fallback_receipt(self) -> None:
        receipt = json.loads(self.gfx_receipt.read_text(encoding="utf-8"))
        receipt["build"]["software_rendering_fallback"] = True
        self.gfx_receipt.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(self.helper.DeriveError, "build did not pass"):
            self.derive(self.root / "software-fallback")

    def test_rejects_accepted_0020_parent_without_rewriting_it(self) -> None:
        host = json.loads(self.host_path.read_text(encoding="utf-8"))
        host["derived_angle_0020_layer"]["production_rollout_accepted"] = True
        self.host_path.write_text(json.dumps(host) + "\n", encoding="utf-8")
        self.refresh_manifest("meomeo-angle-0020-test")
        with self.assertRaisesRegex(self.helper.DeriveError, "base ANGLE 0020 layer must remain unaccepted"):
            self.derive(self.root / "accepted-parent")
        self.assertTrue(json.loads(self.host_path.read_text(encoding="utf-8"))["derived_angle_0020_layer"]["production_rollout_accepted"])


if __name__ == "__main__":
    unittest.main()
