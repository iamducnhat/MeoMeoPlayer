#!/usr/bin/env python3
"""Offline contract tests for the GPU0045 -> GPU0046 host-only deriver."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "derive-gpu0046-candidate-system.py"
SPEC = importlib.util.spec_from_file_location("derive_gpu0046", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class GPU0046DeriveTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-gpu0046-")
        self.root = Path(self.temp.name)
        self.base = self.root / "base.meomeosystem"
        self.backend = self.root / "cached-libgfxstream_backend.dylib"
        self.receipt = self.root / "gpu0046-build-receipt.json"
        self.output = self.root / "candidate.meomeosystem"
        self._make_base()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _write(self, relative: str, data: bytes) -> None:
        path = self.base / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def _make_base(self) -> None:
        base_backend = b"host073-gfxstream-backend"
        self._write("emulator/emulator", b"engine")
        self._write("platform-tools/adb", b"adb")
        self._write("emulator/lib64/libgfxstream_backend.dylib", base_backend)
        self._write("system-images/android-36/meomeo/arm64-v8a/system.img", b"android-guest")
        self._write("system-images/android-36/meomeo/arm64-v8a/source.properties", b"Pkg.Path=system-images;android-36;meomeo;arm64-v8a\n")
        self._write("provenance/guest/managed-guest-provenance.json", b'{"guest":"host073"}\n')
        marker = {
            "schema": "meomeoplayer.gpu-model.v1",
            "backend": "gfxstream",
            "overrides": ["GL_RENDERER", "GL_VENDOR"],
            "library": {
                "path": "lib64/libgfxstream_backend.dylib",
                "sha256": digest(base_backend),
            },
        }
        scope = {
            "schema": "meomeoplayer.gpu-model-scope.v1",
            "backend": "gfxstream",
            "scope": "android-package-list",
            "library": {
                "path": "lib64/libgfxstream_backend.dylib",
                "sha256": digest(base_backend),
            },
        }
        self._write("emulator/lib64/meomeo-gpu-model.json", json.dumps(marker, sort_keys=True).encode() + b"\n")
        self._write("emulator/lib64/meomeo-gpu-model-scope.json", json.dumps(scope, sort_keys=True).encode() + b"\n")
        self._write("provenance/host/new0043-gpu-model-candidate-receipt.json", b"gpu0043 receipt\n")
        self._write("provenance/host/new0043-gpu-model-candidate-delta.json", b"gpu0043 delta\n")
        # The donor package is already a GPU0045 host candidate.  Its receipt
        # and delta must remain byte-for-byte unchanged in the GPU0046 clone.
        self._write("provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json", b"gpu0045 receipt\n")
        self._write("provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json", b"gpu0045 delta\n")
        host = {
            "schema": "meomeoplayer.managed-android-host-provenance.v1",
            "engine_path": "emulator/emulator",
            "engine_sha256": digest(b"engine"),
            "derived_gpu_model_0043_layer": {
                "schema": "meomeoplayer.managed-android-host-gpu0043-candidate-reference.v1",
                "release_id": "gpu0043-host074",
                "base_release_id": "gpu0042-host066",
                "base_manifest_sha256": "0" * 64,
                "base_host_provenance_sha256": "1" * 64,
                "base_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_sha256": digest(base_backend),
                "candidate_receipt_path": "provenance/host/new0043-gpu-model-candidate-receipt.json",
                "delta_provenance_path": "provenance/host/new0043-gpu-model-candidate-delta.json",
                "guest_preserved": True,
                "host_gpu_required": True,
                "qa_only": True,
                "software_rendering_fallback": False,
                "runtime_verified": False,
                "installation_performed": False,
                "runtime_launch": False,
                "production_rollout_accepted": False,
            },
            "derived_gpu_model_0045_layer": {
                "schema": "meomeoplayer.managed-android-host-gpu0045-candidate-reference.v1",
                "release_id": "gpu0045-host073",
                "base_release_id": "gpu0043-host074",
                "base_manifest_sha256": "2" * 64,
                "base_host_provenance_sha256": "3" * 64,
                "base_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "base_backend_sha256": digest(base_backend),
                "derived_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_sha256": digest(base_backend),
                "preserved_gpu_model_marker_path": "emulator/lib64/meomeo-gpu-model.json",
                "preserved_gpu_model_marker_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model.json").read_bytes()),
                "candidate_gpu_model_marker_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model.json").read_bytes()),
                "preserved_gpu_model_scope_path": "emulator/lib64/meomeo-gpu-model-scope.json",
                "preserved_gpu_model_scope_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model-scope.json").read_bytes()),
                "candidate_gpu_model_scope_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model-scope.json").read_bytes()),
                "candidate_receipt_path": "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json",
                "delta_provenance_path": "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json",
                "candidate_receipt_sha256": digest((self.base / "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json").read_bytes()),
                "input_fingerprint_sha256": "4" * 64,
                "host_gpu_required": True,
                "software_rendering_fallback": False,
                "runtime_verified": False,
                "installation_performed": False,
                "runtime_launch": False,
                "guest_preserved": True,
                "qa_only": True,
                "production_rollout_accepted": False,
            },
        }
        self._write("provenance/host/managed-host-provenance.json", json.dumps(host, sort_keys=True).encode() + b"\n")
        self._write_manifest("gpu0045-host073")

        self.backend.write_bytes(b"gpu0046-cached-gfxstream-backend")
        backend_sha = digest(self.backend.read_bytes())
        members = ["gfxstream_backend.o", "renderer_impl.o"]
        self.receipt.write_text(json.dumps({
            "schema": "meomeoplayer.android-engine.gpu0046-candidate-build.v1",
            "candidate": "GPU0046",
            "status": "built_candidate_external_incremental",
            "scope_status": "candidate_only_not_installed",
            "installed": False,
            "installation_performed": False,
            "runtime_launch": False,
            "vm_modified": False,
            "adb_performed": False,
            "gui_performed": False,
            "production_rollout_accepted": False,
            "software_rendering_fallback": False,
            "input_fingerprint_sha256": "1" * 64,
            "baseline": {"backend_sha256": digest(base_backend)},
            "link": {
                "status": "verified",
                "path": str(self.backend),
                "sha256": backend_sha,
                "size_bytes": self.backend.stat().st_size,
            },
            "build": {
                "source_project": "hardware/google/gfxstream",
                "source_revision": "worker-freeze-0045",
            },
            "dependency_closure": {
                "member_count": len(members),
                "affected_members": [members[0]],
                "reused_members": [members[1]],
            },
            "archive": {
                "status": "verified",
                "member_count": len(members),
                "members": members,
            },
            "compile_results": [
                {
                    "member": member,
                    "status": "compiled" if index == 0 else "reused_verified",
                    "object_sha256": str(index + 2) * 64,
                    "depfile_sha256": str(index + 3) * 64,
                }
                for index, member in enumerate(members)
            ],
            "verification": {
                "dynamic_dependency_closure": True,
                "software_rendering_fallback": False,
                "vm_adb_gui_performed": False,
            },
        }, indent=2, sort_keys=True) + "\n")

    def _inventory(self, root: Path) -> list[dict[str, object]]:
        entries = []
        for path in sorted(root.rglob("*")):
            if path.name == "system.json" or path.is_dir():
                continue
            relative = path.relative_to(root).as_posix()
            data = path.read_bytes()
            entries.append({
                "path": relative,
                "kind": "regular",
                "size": len(data),
                "sha256": digest(data),
                "target": None,
            })
        return entries

    def _write_manifest(self, release_id: str) -> None:
        guest_path = "provenance/guest/managed-guest-provenance.json"
        host_path = "provenance/host/managed-host-provenance.json"
        entries = self._inventory(self.base)
        entry_map = {entry["path"]: entry for entry in entries}
        manifest = {
            "schema": "meomeoplayer.managed-android-system.v1",
            "release_id": release_id,
            "display_name": "MeoMeo Android",
            "package_id": "meomeoplayer;android-16;arm64-v8a",
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "guest_source_provenance": {
                "path": guest_path,
                "sha256": entry_map[guest_path]["sha256"],
            },
            "host_source_provenance": {
                "path": host_path,
                "sha256": entry_map[host_path]["sha256"],
            },
            "files": entries,
        }
        (self.base / "system.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")

    def _run(self, *extra: str, release_id: str = "gpu0046-host074-test") -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--base-system", str(self.base), "--backend", str(self.backend), "--build-receipt", str(self.receipt), "--output", str(self.output), "--release-id", release_id, *extra],
            text=True,
            capture_output=True,
            check=False,
        )

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_derives_host_only_candidate_and_preserves_guest(self) -> None:
        base_manifest_before = (self.base / "system.json").read_bytes()
        guest_before = (self.base / "system-images/android-36/meomeo/arm64-v8a/system.img").read_bytes()
        result = self._run()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.output.is_dir())
        self.assertEqual((self.base / "system.json").read_bytes(), base_manifest_before)
        self.assertEqual((self.output / "system-images/android-36/meomeo/arm64-v8a/system.img").read_bytes(), guest_before)
        allowed = {
            "emulator/lib64/libgfxstream_backend.dylib",
            "emulator/lib64/meomeo-gpu-model.json",
            "emulator/lib64/meomeo-gpu-model-scope.json",
            "provenance/host/managed-host-provenance.json",
            "provenance/host/new0046-empty-invalidation-candidate-receipt.json",
            "provenance/host/new0046-empty-invalidation-candidate-delta.json",
            "system.json",
        }
        base_files = {
            path.relative_to(self.base).as_posix()
            for path in self.base.rglob("*")
            if path.is_file() and path.relative_to(self.base).as_posix() not in allowed
        }
        candidate_files = {
            path.relative_to(self.output).as_posix()
            for path in self.output.rglob("*")
            if path.is_file() and path.relative_to(self.output).as_posix() not in allowed
        }
        self.assertEqual(base_files, candidate_files)
        for relative in base_files:
            self.assertEqual(
                (self.base / relative).read_bytes(),
                (self.output / relative).read_bytes(),
                relative,
            )
        delta = json.loads((self.output / MODULE.DELTA_RELATIVE).read_text())
        self.assertEqual(set(delta["changed_paths"]), {
            MODULE.BACKEND_RELATIVE,
            MODULE.GPU0043_MARKER_RELATIVE,
            MODULE.GPU0043_SCOPE_RELATIVE,
            MODULE.HOST_RELATIVE,
            MODULE.RECEIPT_RELATIVE,
            MODULE.DELTA_RELATIVE,
            "system.json",
        })
        host = json.loads((self.output / MODULE.HOST_RELATIVE).read_text())
        self.assertTrue(host[MODULE.GPU0046_LAYER_KEY]["guest_preserved"])
        self.assertFalse(host[MODULE.GPU0046_LAYER_KEY]["production_rollout_accepted"])
        layer = host[MODULE.GPU0046_LAYER_KEY]
        candidate_backend_sha = digest(self.backend.read_bytes())
        self.assertEqual(layer["preserved_gpu_model_marker_sha256"], digest((self.base / MODULE.GPU0043_MARKER_RELATIVE).read_bytes()))
        self.assertEqual(layer["preserved_gpu_model_scope_sha256"], digest((self.base / MODULE.GPU0043_SCOPE_RELATIVE).read_bytes()))
        self.assertEqual(layer["candidate_gpu_model_marker_sha256"], digest((self.output / MODULE.GPU0043_MARKER_RELATIVE).read_bytes()))
        self.assertEqual(layer["candidate_gpu_model_scope_sha256"], digest((self.output / MODULE.GPU0043_SCOPE_RELATIVE).read_bytes()))
        for relative in (MODULE.GPU0043_MARKER_RELATIVE, MODULE.GPU0043_SCOPE_RELATIVE):
            base_marker = json.loads((self.base / relative).read_text())
            candidate_marker = json.loads((self.output / relative).read_text())
            self.assertEqual(candidate_marker["library"]["sha256"], candidate_backend_sha)
            candidate_marker["library"].pop("sha256")
            base_marker["library"].pop("sha256")
            self.assertEqual(candidate_marker, base_marker)

        self.assertEqual(
            delta["updated_gpu0045_marker_bindings"][MODULE.GPU0043_MARKER_RELATIVE]["base_sha256"],
            digest((self.base / MODULE.GPU0043_MARKER_RELATIVE).read_bytes()),
        )
        self.assertEqual(
            delta["updated_gpu0045_marker_bindings"][MODULE.GPU0043_MARKER_RELATIVE]["candidate_sha256"],
            digest((self.output / MODULE.GPU0043_MARKER_RELATIVE).read_bytes()),
        )
        self.assertEqual(
            delta["preserved_gpu0045_lineage"]["candidate_marker_sha256"],
            digest((self.output / MODULE.GPU0043_MARKER_RELATIVE).read_bytes()),
        )
        self.assertEqual(
            delta["preserved_gpu0045_lineage"]["candidate_scope_sha256"],
            digest((self.output / MODULE.GPU0043_SCOPE_RELATIVE).read_bytes()),
        )

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_non_binding_marker_change(self) -> None:
        result = self._run()
        self.assertEqual(result.returncode, 0, result.stderr)
        marker_path = self.output / MODULE.GPU0043_MARKER_RELATIVE
        marker = json.loads(marker_path.read_text())
        marker["overrides"].append("UNREVIEWED")
        marker_path.write_text(json.dumps(marker, indent=2, sort_keys=True) + "\n")
        # The package inventory is intentionally not rewritten.  The deriver's
        # marker contract still rejects this mutation before migration.
        with self.assertRaisesRegex(MODULE.DeriveError, "non-binding fields"):
            MODULE.validate_marker_binding_update(
                self.base,
                self.output,
                MODULE.GPU0043_MARKER_RELATIVE,
                digest((self.base / MODULE.GPU0043_MARKER_RELATIVE).read_bytes()),
                digest(marker_path.read_bytes()),
                digest(self.backend.read_bytes()),
            )

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_guest_provenance_record_that_does_not_match_inventory(self) -> None:
        manifest_path = self.base / "system.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["guest_source_provenance"]["sha256"] = "f" * 64
        manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")

        result = self._run()
        self.assertEqual(result.returncode, 2)
        self.assertIn("base guest provenance hash drifted", result.stderr)
        self.assertFalse(self.output.exists())

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_backend_hash_reuse(self) -> None:
        base_backend = self.base / MODULE.BACKEND_RELATIVE
        self.backend.write_bytes(base_backend.read_bytes())
        receipt = json.loads(self.receipt.read_text())
        receipt["link"]["sha256"] = digest(self.backend.read_bytes())
        receipt["link"]["size_bytes"] = self.backend.stat().st_size
        receipt["baseline"]["backend_sha256"] = digest(self.backend.read_bytes())
        self.receipt.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
        result = self._run()
        self.assertEqual(result.returncode, 2)
        self.assertIn("must differ", result.stderr)
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
