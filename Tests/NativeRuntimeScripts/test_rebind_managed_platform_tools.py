#!/usr/bin/env python3
"""Offline contract tests for the GPU0045 platform-tools rebind deriver."""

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
SCRIPT = ROOT / "Scripts" / "rebind-managed-platform-tools.py"
SPEC = importlib.util.spec_from_file_location("rebind_platform_tools", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

GPU46_SCRIPT = ROOT / "Scripts" / "derive-gpu0046-candidate-system.py"
GPU46_SPEC = importlib.util.spec_from_file_location("derive_gpu0046_for_rebind", GPU46_SCRIPT)
assert GPU46_SPEC and GPU46_SPEC.loader
GPU46 = importlib.util.module_from_spec(GPU46_SPEC)
GPU46_SPEC.loader.exec_module(GPU46)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class PlatformToolsRebindTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-platform-tools-rebind-")
        self.root = Path(self.temp.name)
        self.base = self.root / "gpu0045-base.meomeosystem"
        self.platform = self.root / "platform-tools"
        self.build_receipt = self.root / "adb-build-receipt.json"
        self.source_archive = self.root / "ADBSourceRelease-test-source-notices.tar.gz"
        self.output = self.root / "gpu0045-rebound.meomeosystem"
        self._make_base()
        self._make_platform_tools()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _write(self, root: Path, relative: str, data: bytes, *, executable: bool = False) -> Path:
        path = root / relative
        path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        path.write_bytes(data)
        if executable:
            path.chmod(0o755)
        return path

    def _base_inventory(self) -> list[dict[str, object]]:
        entries = []
        for path in sorted(self.base.rglob("*")):
            if path.name == "system.json" or path.is_dir():
                continue
            relative = path.relative_to(self.base).as_posix()
            data = path.read_bytes()
            entries.append({
                "path": relative,
                "kind": "regular",
                "size": len(data),
                "sha256": digest(data),
                "target": None,
            })
        return entries

    def _write_manifest(self, release_id: str = "gpu0045-test-old") -> None:
        entries = self._base_inventory()
        entry_map = {str(entry["path"]): entry for entry in entries}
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
                "path": "provenance/guest/managed-guest-provenance.json",
                "sha256": entry_map["provenance/guest/managed-guest-provenance.json"]["sha256"],
            },
            "host_source_provenance": {
                "path": "provenance/host/managed-host-provenance.json",
                "sha256": entry_map["provenance/host/managed-host-provenance.json"]["sha256"],
            },
            "files": entries,
        }
        (self.base / "system.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    def _make_base(self) -> None:
        backend = b"gpu0045-backend"
        self._write(self.base, "emulator/emulator", b"engine")
        self._write(self.base, "platform-tools/adb", b"old-sdk-adb", executable=True)
        self._write(self.base, "platform-tools/lib64/libc++.dylib", b"old-sdk-lib")
        self._write(self.base, "platform-tools/source.properties", b"Pkg.Path=platform-tools\n")
        self._write(self.base, "emulator/lib64/libgfxstream_backend.dylib", backend)
        image = self._write(self.base, "system-images/android-36/meomeo/arm64-v8a/system.img", b"guest-system")
        self._write(self.base, "system-images/android-36/meomeo/arm64-v8a/vendor.img", b"guest-vendor")
        marker = {
            "schema": "meomeoplayer.gpu-model.v1",
            "backend": "gfxstream",
            "library": {"path": "lib64/libgfxstream_backend.dylib", "sha256": digest(backend)},
        }
        scope = {
            "schema": "meomeoplayer.gpu-model-scope.v1",
            "backend": "gfxstream",
            "scope": "android-package-list",
            "library": {"path": "lib64/libgfxstream_backend.dylib", "sha256": digest(backend)},
        }
        self._write(self.base, "emulator/lib64/meomeo-gpu-model.json", json.dumps(marker, sort_keys=True).encode() + b"\n")
        self._write(self.base, "emulator/lib64/meomeo-gpu-model-scope.json", json.dumps(scope, sort_keys=True).encode() + b"\n")
        self._write(self.base, "provenance/host/new0043-gpu-model-candidate-receipt.json", b"gpu0043 receipt\n")
        self._write(self.base, "provenance/host/new0043-gpu-model-candidate-delta.json", b"gpu0043 delta\n")
        gpu0045_receipt = self._write(self.base, "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json", b"gpu0045 receipt\n")
        self._write(self.base, "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json", b"gpu0045 delta\n")

        guest = {
            "schema": "meomeoplayer.managed-android-guest-provenance.v1",
            "images": {
                "system": {
                    "package_path": "system-images/android-36/meomeo/arm64-v8a/system.img",
                    "sha256": digest(image.read_bytes()),
                },
                "vendor": {
                    "package_path": "system-images/android-36/meomeo/arm64-v8a/vendor.img",
                    "sha256": digest((self.base / "system-images/android-36/meomeo/arm64-v8a/vendor.img").read_bytes()),
                },
            },
        }
        self._write(self.base, "provenance/guest/managed-guest-provenance.json", json.dumps(guest, sort_keys=True).encode() + b"\n")
        host = {
            "schema": "meomeoplayer.managed-android-host-provenance.v1",
            "engine_path": "emulator/emulator",
            "engine_sha256": digest(b"engine"),
            "derived_gpu_model_0043_layer": {
                "schema": "meomeoplayer.managed-android-host-gpu0043-candidate-reference.v1",
                "release_id": "gpu0043-test",
                "base_release_id": "gpu0042-test",
                "base_manifest_sha256": "0" * 64,
                "base_host_provenance_sha256": "1" * 64,
                "base_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                # The GPU0043 layer is historical lineage.  GPU0045 may have
                # replaced the package backend while preserving this old
                # digest; the current marker below is bound to `backend`.
                "derived_backend_sha256": digest(b"gpu0043-backend"),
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
                "release_id": "gpu0045-test-old",
                "base_release_id": "gpu0043-test",
                "base_manifest_sha256": "2" * 64,
                "base_host_provenance_sha256": "3" * 64,
                "base_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "base_backend_sha256": digest(backend),
                "derived_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
                "derived_backend_sha256": digest(backend),
                "preserved_gpu_model_marker_path": "emulator/lib64/meomeo-gpu-model.json",
                "preserved_gpu_model_marker_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model.json").read_bytes()),
                "candidate_gpu_model_marker_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model.json").read_bytes()),
                "preserved_gpu_model_scope_path": "emulator/lib64/meomeo-gpu-model-scope.json",
                "preserved_gpu_model_scope_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model-scope.json").read_bytes()),
                "candidate_gpu_model_scope_sha256": digest((self.base / "emulator/lib64/meomeo-gpu-model-scope.json").read_bytes()),
                "candidate_receipt_path": "provenance/host/new0045-cached-gfxstream-backend-candidate-receipt.json",
                "delta_provenance_path": "provenance/host/new0045-cached-gfxstream-backend-candidate-delta.json",
                "candidate_receipt_sha256": digest(gpu0045_receipt.read_bytes()),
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
        self._write(self.base, "provenance/host/managed-host-provenance.json", json.dumps(host, sort_keys=True).encode() + b"\n")
        self._write_manifest()

    def _make_platform_tools(self) -> None:
        self._write(self.platform, "adb", b"new-static-adb", executable=True)
        dylib = self._write(self.platform, "lib/libusb-1.0.0.dylib", b"new-libusb")
        self._write(self.platform, "NOTICES/SOURCE-ADB-BUILD-RECIPE.sh", b"#!/bin/zsh\n# pinned recipe\n")
        self.source_archive.write_bytes(b"corresponding source archive")
        source_sha = digest(self.source_archive.read_bytes())
        self._write(
            self.platform,
            "NOTICES/SOURCE-ADB-test.md",
            f"Corresponding-source asset: `{self.source_archive.name}`\nCorresponding-source SHA-256: `{source_sha}`\n".encode(),
        )
        self._write(
            self.platform,
            "NOTICES/SOURCE-ADB-test.sha256",
            f"{source_sha}  {self.source_archive.name}\n".encode(),
        )
        closure = {
            "bad_load_names": [],
            "bad_rpaths": [],
            "bundled_edges": 1,
            "direct_bundled_from_adb": ["@executable_path/lib/libusb-1.0.0.dylib"],
            "dylibs": 1,
            "layout": "platform-tools-root-adb",
            "mach_o_nodes": 2,
            "reachable_dylibs": 1,
            "root_binary": "adb",
            "rpath_changes": [],
            "symlinks": [],
            "system_edges": 0,
            "unreachable_dylibs": [],
            "unresolved_edges": [],
        }
        self._write(self.platform, "closure-report.json", json.dumps(closure, sort_keys=True).encode() + b"\n")
        self._write(self.platform, "load-name-changes.json", b"[]\n")
        self._write(self.platform, "rpath-changes.json", b"[]\n")
        recipe_sha = digest((self.platform / "NOTICES/SOURCE-ADB-BUILD-RECIPE.sh").read_bytes())
        manifest = {
            "binary": {"path": "adb", "sha256": digest((self.platform / "adb").read_bytes()), "version": "test"},
            "closure": closure,
            "corresponding_build_recipe": {
                "path": "NOTICES/SOURCE-ADB-BUILD-RECIPE.sh",
                "sha256": recipe_sha,
            },
            "corresponding_source": {
                "archive": self.source_archive.name,
                "sha256": source_sha,
            },
            "dylibs": [{"path": "lib/libusb-1.0.0.dylib", "sha256": digest(dylib.read_bytes())}],
            "load_name_changes": [],
            "rpath_changes": [],
            "schema": "meomeoplayer.source-adb-platform-tools.v1",
        }
        manifest_path = self._write(self.platform, "manifest.json", json.dumps(manifest, sort_keys=True).encode() + b"\n")
        receipt = {
            "schema": 1,
            "status": "PASSED",
            "adb_sha256": manifest["binary"]["sha256"],
            "manifest_sha256": digest(manifest_path.read_bytes()),
            "recipe_sha256": recipe_sha,
            "runtime_dylibs": 1,
            "full_source_archive_rebuild": True,
            "fresh_path_not_filesystem_cache_flush": True,
            "port_5037_untouched": True,
        }
        self.build_receipt.write_text(json.dumps(receipt, sort_keys=True) + "\n", encoding="utf-8")

    def _run(self, *, output: Path | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--base-system",
                str(self.base),
                "--platform-tools",
                str(self.platform),
                "--build-receipt",
                str(self.build_receipt),
                "--source-archive",
                str(self.source_archive),
                "--output",
                str(output or self.output),
                "--release-id",
                "gpu0045-rebind-test",
            ],
            text=True,
            capture_output=True,
            check=False,
        )

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rebind_preserves_gpu0045_lineage_and_passes_gpu0046_base_validation(self) -> None:
        base_manifest_before = (self.base / "system.json").read_bytes()
        base_host_before = json.loads((self.base / MODULE.HOST_RELATIVE).read_text(encoding="utf-8"))
        result = self._run()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.output.is_dir())
        self.assertEqual((self.base / "system.json").read_bytes(), base_manifest_before)
        self.assertEqual((self.base / "platform-tools/adb").read_bytes(), b"old-sdk-adb")
        self.assertEqual((self.output / "platform-tools/adb").read_bytes(), b"new-static-adb")

        preserved_paths = {
            path.relative_to(self.base).as_posix()
            for path in self.base.rglob("*")
            if path.is_file()
            and not path.relative_to(self.base).as_posix().startswith("platform-tools/")
            and path.relative_to(self.base).as_posix()
            not in {
                MODULE.HOST_RELATIVE,
                MODULE.REBIND_RECEIPT_RELATIVE,
                MODULE.REBIND_DELTA_RELATIVE,
                "system.json",
            }
        }
        for relative in preserved_paths:
            self.assertEqual((self.base / relative).read_bytes(), (self.output / relative).read_bytes(), relative)
        self.assertEqual(
            (self.output / MODULE.BACKEND_RELATIVE).read_bytes(),
            (self.base / MODULE.BACKEND_RELATIVE).read_bytes(),
        )
        self.assertEqual(
            (self.output / "system-images/android-36/meomeo/arm64-v8a/system.img").read_bytes(),
            b"guest-system",
        )

        output_host = json.loads((self.output / MODULE.HOST_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(output_host[MODULE.GPU0045_LAYER_KEY], base_host_before[MODULE.GPU0045_LAYER_KEY])
        self.assertEqual(output_host[MODULE.GPU0043_LAYER_KEY], base_host_before[MODULE.GPU0043_LAYER_KEY])
        self.assertEqual(output_host["platform_tools_rebind"]["base_adb_sha256"], digest(b"old-sdk-adb"))
        self.assertEqual(output_host["platform_tools_rebind"]["candidate_adb_sha256"], digest(b"new-static-adb"))
        self.assertEqual(
            output_host["platform_tools_rebind"]["candidate_source_archive"]["sha256"],
            digest(self.source_archive.read_bytes()),
        )
        self.assertEqual(
            output_host["platform_tools_rebind"]["candidate_build_recipe_sha256"],
            digest((self.platform / "NOTICES/SOURCE-ADB-BUILD-RECIPE.sh").read_bytes()),
        )

        receipt = json.loads((self.output / MODULE.REBIND_RECEIPT_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(receipt["candidate_platform_tools"]["adb_sha256"], digest(b"new-static-adb"))
        self.assertEqual(receipt["candidate_platform_tools"]["source_archive"]["sha256"], digest(self.source_archive.read_bytes()))
        delta = json.loads((self.output / MODULE.REBIND_DELTA_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(delta["candidate_system"]["backend_sha256"], digest(b"gpu0045-backend"))
        self.assertEqual(delta["candidate_system"]["guest_provenance_sha256"], digest((self.output / MODULE.GUEST_RELATIVE).read_bytes()))
        self.assertTrue(all(path.startswith("platform-tools/") for path in delta["platform_tools"]["changed_paths"]))

        GPU46.validate_base(self.output)

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_unknown_platform_tools_file(self) -> None:
        self._write(self.platform, "unknown.txt", b"unreviewed")
        result = self._run()
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown files", result.stderr)
        self.assertFalse(self.output.exists())

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_wrong_platform_manifest(self) -> None:
        manifest_path = self.platform / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["binary"]["sha256"] = "0" * 64
        manifest_path.write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")
        result = self._run()
        self.assertEqual(result.returncode, 2)
        self.assertIn("manifest ADB hash", result.stderr)
        self.assertFalse(self.output.exists())

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_changed_source_archive(self) -> None:
        original = self.source_archive.read_bytes()
        self.source_archive.write_bytes(original + b" changed")
        try:
            result = self._run()
            self.assertEqual(result.returncode, 2)
            self.assertIn("source archive hash", result.stderr)
            self.assertFalse(self.output.exists())
        finally:
            self.source_archive.write_bytes(original)

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_changed_backend_image_and_gpu0045_receipt(self) -> None:
        mutations = (
            ("backend", self.base / MODULE.BACKEND_RELATIVE, b"changed-backend"),
            ("image", self.base / "system-images/android-36/meomeo/arm64-v8a/system.img", b"changed-image"),
            ("receipt", self.base / MODULE.GPU0045_RECEIPT_RELATIVE, b"changed-gpu0045-receipt\n"),
        )
        for name, path, data in mutations:
            with self.subTest(name=name):
                original = path.read_bytes()
                path.write_bytes(data)
                try:
                    output = self.root / f"rejected-{name}.meomeosystem"
                    result = self._run(output=output)
                    self.assertEqual(result.returncode, 2)
                    self.assertFalse(output.exists())
                finally:
                    path.write_bytes(original)

    @unittest.skipUnless(sys.platform == "darwin", "APFS clone contract requires macOS")
    def test_rejects_changed_static_build_receipt(self) -> None:
        receipt = json.loads(self.build_receipt.read_text(encoding="utf-8"))
        receipt["adb_sha256"] = "f" * 64
        self.build_receipt.write_text(json.dumps(receipt, sort_keys=True) + "\n", encoding="utf-8")
        result = self._run()
        self.assertEqual(result.returncode, 2)
        self.assertIn("build receipt ADB hash", result.stderr)
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
