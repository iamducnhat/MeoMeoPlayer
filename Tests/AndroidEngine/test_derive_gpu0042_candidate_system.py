#!/usr/bin/env python3
"""Focused create-only contract tests for the GPU0042 package derivation."""

from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "derive-gpu0042-candidate-system.py"
SPEC = importlib.util.spec_from_file_location("derive_gpu0042_candidate_system", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class GPU0042CandidateSystemTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-gpu0042-derive-")
        self.root = Path(self.temp.name)
        self.base = self.root / "donor.meomeosystem"
        self.base.mkdir(mode=0o700)

        self.baseline = self.root / "gpu0041-candidate"
        baseline_backend = self.baseline / "build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib"
        baseline_backend.parent.mkdir(parents=True)
        baseline_backend.write_bytes(b"accepted GPU0041 backend")
        baseline_render = self.baseline / "source/hardware/google/gfxstream/host/render_control.cpp"
        baseline_render.parent.mkdir(parents=True)
        baseline_render.write_text(
            '#include "gfxstream/host/guest_gpu_identity.h"\n'
            "const char* render_control_identity = \"guest_gpu_identity\";\n",
            encoding="utf-8",
        )
        baseline_identity = self.baseline / "source/hardware/google/gfxstream/host/include/gfxstream/host/guest_gpu_identity.h"
        baseline_identity.parent.mkdir(parents=True)
        baseline_identity.write_text(
            "#pragma once\nnamespace guest_gpu_identity {}\n",
            encoding="utf-8",
        )

        self.backend = self.root / "gpu0042-backend.dylib"
        self.backend.write_bytes(b"GPU0042 relinked backend")

        self._write_package_fixture()
        self.receipt_path = self.root / "gpu0042-receipt.json"
        self._write_receipt()

    def tearDown(self) -> None:
        self.temp.cleanup()

    @staticmethod
    def digest(path: Path) -> str:
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def _write_package_fixture(self) -> None:
        backend = self.base / MODULE.BACKEND_RELATIVE
        backend.parent.mkdir(parents=True)
        backend.write_bytes(self.baseline_backend_bytes)
        marker = self.base / MODULE.GPU_MODEL_MARKER_RELATIVE
        marker.write_text(
            json.dumps(
                {
                    "schema": MODULE.GPU_MODEL_SCHEMA,
                    "backend": MODULE.GPU_MODEL_BACKEND,
                    "overrides": list(MODULE.GPU_MODEL_OVERRIDES),
                    "library": {
                        "path": MODULE.GPU_MODEL_LIBRARY_RELATIVE,
                        "sha256": self.digest(backend),
                    },
                },
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )

        untouched = self.base / "emulator/emulator"
        untouched.parent.mkdir(parents=True, exist_ok=True)
        untouched.write_bytes(b"host emulator")
        guest = self.base / "provenance/guest/managed-guest-provenance.json"
        guest.parent.mkdir(parents=True, exist_ok=True)
        guest.write_text(json.dumps({"schema": "guest", "source": "fixture"}) + "\n", encoding="utf-8")
        host = self.base / MODULE.HOST_RELATIVE
        host.parent.mkdir(parents=True, exist_ok=True)
        host.write_text(
            json.dumps(
                {
                    "schema": MODULE.HOST_SCHEMA,
                    "engine_path": "emulator/emulator",
                    "derived_gpu_model_0041_layer": {
                        "schema": "meomeoplayer.gpu-model-candidate-reference.v1",
                        "backend_sha256": self.digest(backend),
                        "production_rollout_accepted": False,
                    },
                },
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        self._refresh_manifest()

    @property
    def baseline_backend_bytes(self) -> bytes:
        return b"accepted GPU0041 backend"

    def _refresh_manifest(self) -> None:
        entries = MODULE.inventory(self.base)
        host = self.base / MODULE.HOST_RELATIVE
        manifest = {
            "schema": MODULE.SYSTEM_SCHEMA,
            "product": "MeoMeoPlayer",
            "product_id": "meomeo_arm64",
            "package_id": "fixture;android-16;arm64-v8a",
            "variant": "userdebug",
            "abi": "arm64-v8a",
            "api_level": 36,
            "release_id": "gpu0041-fixture",
            "host_source_provenance": {
                "path": MODULE.HOST_RELATIVE,
                "sha256": self.digest(host),
            },
            "guest_source_provenance": {
                "path": "provenance/guest/managed-guest-provenance.json",
                "sha256": self.digest(self.base / "provenance/guest/managed-guest-provenance.json"),
            },
            "files": entries,
        }
        (self.base / "system.json").write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")

    def _write_receipt(self) -> None:
        candidate_hash = self.digest(self.backend)
        baseline_hash = self.digest(self.baseline / "build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib")
        fence_hash = hashlib.sha256(b"GPU0042 input contract").hexdigest()
        exports = [f"_export_{index}" for index in range(27)]
        self.receipt = {
            "schema": MODULE.RECEIPT_SCHEMA,
            "status": "built_candidate_external_incremental",
            "scope_status": "candidate_only_not_installed",
            "candidate": "GPU0042",
            "source_inputs": {
                "baseline_candidate": str(self.baseline),
                "source_root": str(self.root / "source"),
            },
            "overlay": {
                "mirrored_affected_sources": [
                    {
                        "member": "render_control.cpp.o",
                        "path": "host/render_control.cpp",
                        "source": str(self.baseline / "source/hardware/google/gfxstream/host/render_control.cpp"),
                        "sha256": self.digest(self.baseline / "source/hardware/google/gfxstream/host/render_control.cpp"),
                        "size_bytes": (self.baseline / "source/hardware/google/gfxstream/host/render_control.cpp").stat().st_size,
                    }
                ]
            },
            "compile_results": [
                {
                    "member": "render_control.cpp.o",
                    "status": "compiled",
                    "architecture": "arm64",
                    "object_sha256": "1" * 64,
                    "object_size_bytes": 1,
                    "depfile_sha256": "2" * 64,
                    "depfile_size_bytes": 1,
                }
            ],
            "depfile_contract": {
                "all_10_postimages_used": True,
                "compiled_member_count": 14,
                "depfiles": [
                    {
                        "member": "render_control.cpp.o",
                        "source": "host/render_control.cpp",
                        "sha256": "3" * 64,
                    }
                ],
            },
            "input_fence": {
                "plan_sha256": fence_hash,
                "before_build_sha256": fence_hash,
                "after_staging_sha256": fence_hash,
                "after_compile_sha256": fence_hash,
                "before_relink_sha256": fence_hash,
                "postlink_sha256": fence_hash,
                "all_equal": True,
                "contract": {
                    "schema": "meomeoplayer.android-engine.gpu0042-input-fingerprint.v1",
                    "baseline_commit": "fixture",
                    "source_root": str(self.root / "source"),
                    "source_commit": "fixture-source",
                    "inventory": [],
                    "preimages": [],
                    "members": [],
                    "link": {},
                    "support_archive": {
                        "schema": MODULE.SUPPORT_ARCHIVE_SCHEMA,
                        "replacement_not_historical_restoration": True,
                    },
                },
            },
            "support_archive": {
                "schema": MODULE.SUPPORT_ARCHIVE_SCHEMA,
                "manifest": {
                    "kind": "regular",
                    "path": str(self.root / "support-manifest.json"),
                    "role": "manifest",
                    "sha256": "b" * 64,
                    "size_bytes": 1,
                },
                "replacement_not_historical_restoration": True,
                "replacements": [
                    {
                        "role": "gl_server",
                        "fresh_archive": {
                            "kind": "regular",
                            "path": str(self.root / "gl-server.a"),
                            "role": "fresh_archive",
                            "sha256": "c" * 64,
                            "size_bytes": 1,
                        },
                        "fresh_receipt": {
                            "kind": "regular",
                            "path": str(self.root / "gl-server-receipt.json"),
                            "role": "fresh_receipt",
                            "sha256": "d" * 64,
                            "size_bytes": 1,
                        },
                    },
                    {
                        "role": "gles_v2",
                        "fresh_archive": {
                            "kind": "regular",
                            "path": str(self.root / "gles-v2.a"),
                            "role": "fresh_archive",
                            "sha256": "e" * 64,
                            "size_bytes": 1,
                        },
                        "fresh_receipt": {
                            "kind": "regular",
                            "path": str(self.root / "gles-v2-receipt.json"),
                            "role": "fresh_receipt",
                            "sha256": "f" * 64,
                            "size_bytes": 1,
                        },
                    },
                ],
            },
            "link": {
                "path": str(self.backend),
                "sha256": candidate_hash,
                "status": "verified",
                "signature": {
                    "strict_verify": True,
                    "signing": "adhoc",
                    "architecture": "arm64",
                    "exports": exports,
                    "signature": {
                        "Signature": "adhoc",
                        "VersionSDK": "1769472",
                        "CandidateCDHashFull": "a" * 64,
                    },
                    "load_commands": {
                        "id_dylib": "@rpath/libgfxstream_backend.dylib",
                        "code_signature": {"dataoff": 1, "datasize": 2},
                    },
                },
                "rtld_now_probe": {
                    "status": "pass",
                    "load": "RTLD_NOW",
                    "scope": "RTLD_LOCAL",
                    "missing": [],
                    "found_count": 27,
                },
            },
            "toolchain": {"sdk": "/Applications/Xcode-beta.app/Contents/Developer"},
            "verification": {
                "adhoc_codesign_strict_verify": True,
                "macho_load_command_contract": True,
                "rtld_now_dlsym": True,
                "input_fence_all_equal": True,
                "full_engine_build": False,
                "vm_adb_gui_performed": False,
                "installed": False,
                "software_rendering_fallback": False,
            },
            "baseline_backend_sha256": baseline_hash,
        }
        self.receipt_path.write_text(json.dumps(self.receipt, sort_keys=True) + "\n", encoding="utf-8")

    def args(self, output: Path) -> object:
        return MODULE.parse_args(
            [
                "--base-system",
                str(self.base),
                "--candidate-receipt",
                str(self.receipt_path),
                "--output",
                str(output),
                "--release-id",
                "gpu0042-fixture-candidate",
            ]
        )

    def derive(self, output: Path) -> dict[str, object]:
        return MODULE.derive(self.args(output))

    def test_positive_derivation_is_qa_only_and_replaces_one_backend(self) -> None:
        output = self.root / "derived.meomeosystem"
        result = self.derive(output)
        self.assertEqual(result["status"], "staged_candidate_only_not_installed")
        self.assertFalse(result["production_rollout_accepted"])
        self.assertEqual((output / MODULE.BACKEND_RELATIVE).read_bytes(), self.backend.read_bytes())
        marker = json.loads((output / MODULE.GPU_MODEL_MARKER_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(marker["library"]["sha256"], self.digest(self.backend))
        self.assertNotEqual(marker["library"]["sha256"], self.digest(self.base / MODULE.BACKEND_RELATIVE))
        donor_marker = json.loads((self.base / MODULE.GPU_MODEL_MARKER_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(donor_marker["library"]["sha256"], self.digest(self.base / MODULE.BACKEND_RELATIVE))
        self.assertEqual(
            (output / "emulator/emulator").read_bytes(),
            (self.base / "emulator/emulator").read_bytes(),
        )
        host = json.loads((output / MODULE.HOST_RELATIVE).read_text(encoding="utf-8"))
        self.assertFalse(host["derived_gpu_model_0042_layer"]["production_rollout_accepted"])
        self.assertEqual(
            host["derived_gpu_model_0042_layer"]["diagnostics_environment"],
            MODULE.IOSURFACE_ENVIRONMENT,
        )
        delta = json.loads((output / MODULE.CANDIDATE_DELTA_RELATIVE).read_text(encoding="utf-8"))
        self.assertEqual(delta["qa_gate"]["override"], "MEOMEOPLAYER_IOSURFACE=1")
        self.assertEqual(
            set(delta["changed_paths"]),
            {
                MODULE.BACKEND_RELATIVE,
                MODULE.GPU_MODEL_MARKER_RELATIVE,
                MODULE.HOST_RELATIVE,
                MODULE.CANDIDATE_RECEIPT_RELATIVE,
                MODULE.CANDIDATE_DELTA_RELATIVE,
                "system.json",
            },
        )
        self.assertEqual(
            delta["candidate_gpu_model_marker"]["library_sha256"],
            self.digest(self.backend),
        )
        self.assertEqual(
            delta["native_identity_lineage"]["identity_header_sha256"],
            self.digest(self.baseline / "source/hardware/google/gfxstream/host/include/gfxstream/host/guest_gpu_identity.h"),
        )

    def test_rejects_wrong_baseline_without_publishing(self) -> None:
        baseline_backend = self.baseline / "build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib"
        baseline_backend.write_bytes(b"wrong baseline")
        output = self.root / "wrong-baseline.meomeosystem"
        with self.assertRaisesRegex(MODULE.DeriveError, "baseline backend differs"):
            self.derive(output)
        self.assertFalse(output.exists())

    def test_rejects_old_iosurface_receipt_schema(self) -> None:
        receipt = copy.deepcopy(self.receipt)
        receipt["schema"] = "meomeoplayer.android-engine.iosurface-new0017-candidate-build.v1"
        self.receipt_path.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(MODULE.DeriveError, "receipt schema"):
            self.derive(self.root / "old-schema.meomeosystem")

    def test_rejects_tampered_candidate_after_receipt(self) -> None:
        self.backend.write_bytes(b"tampered after receipt")
        with self.assertRaisesRegex(MODULE.DeriveError, "differs from receipt"):
            self.derive(self.root / "tampered.meomeosystem")

    def test_rejects_symlink_candidate_backend(self) -> None:
        real = self.root / "real-backend.dylib"
        real.write_bytes(self.backend.read_bytes())
        self.backend.unlink()
        self.backend.symlink_to(real)
        with self.assertRaisesRegex(MODULE.DeriveError, "regular non-symlink"):
            self.derive(self.root / "symlink.meomeosystem")

    def test_rejects_member_drift_after_clone(self) -> None:
        original = MODULE.apfs_clone

        def drift(base: Path, staging: Path) -> None:
            original(base, staging)
            (staging / "emulator/emulator").write_bytes(b"drift after clone")

        with mock.patch.object(MODULE, "apfs_clone", side_effect=drift):
            with self.assertRaisesRegex(MODULE.DeriveError, "changed the donor inventory"):
                self.derive(self.root / "member-drift.meomeosystem")

    def test_rejects_existing_output_without_overwrite(self) -> None:
        output = self.root / "existing.meomeosystem"
        output.mkdir()
        marker = output / "marker"
        marker.write_bytes(b"preserve")
        with self.assertRaisesRegex(MODULE.DeriveError, "already exists"):
            self.derive(output)
        self.assertEqual(marker.read_bytes(), b"preserve")

    def test_changed_path_guard_rejects_unapproved_added_member(self) -> None:
        base_entries = MODULE.inventory(self.base)
        candidate_entries = list(base_entries) + [
            {"path": "emulator/unapproved", "kind": "regular", "size": 1, "sha256": "0" * 64}
        ]
        with self.assertRaisesRegex(MODULE.DeriveError, "unexpected new inventory"):
            MODULE.verify_changed_paths(base_entries, candidate_entries)

    def test_rejects_missing_input_fingerprint_gate(self) -> None:
        receipt = copy.deepcopy(self.receipt)
        del receipt["input_fence"]
        self.receipt_path.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(MODULE.DeriveError, "input fingerprint"):
            self.derive(self.root / "missing-fingerprint.meomeosystem")

    def test_rejects_missing_native_identity_lineage(self) -> None:
        receipt = copy.deepcopy(self.receipt)
        del receipt["overlay"]
        self.receipt_path.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(MODULE.DeriveError, "native identity overlay"):
            self.derive(self.root / "missing-native-identity.meomeosystem")

    def test_rejects_missing_support_archive_v2_gate(self) -> None:
        receipt = copy.deepcopy(self.receipt)
        receipt["support_archive"]["schema"] = "meomeoplayer.android-engine.gpu0042-support-archive.v1"
        self.receipt_path.write_text(json.dumps(receipt) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(MODULE.DeriveError, "support archive v2"):
            self.derive(self.root / "missing-support-v2.meomeosystem")


if __name__ == "__main__":
    unittest.main()
