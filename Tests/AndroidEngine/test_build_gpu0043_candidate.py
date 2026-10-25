#!/usr/bin/env python3
"""Focused contract tests for the bounded GPU0043 builder."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "build-gpu0043-candidate.py"
SPEC = importlib.util.spec_from_file_location("build_gpu0043_candidate", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class GPU0043BuilderTests(unittest.TestCase):
    def test_receipt_artifact_paths_publish_final_locator_and_retain_staging_trace(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-receipt-paths-") as temporary:
            root = Path(temporary)
            stage = root / ".new0043-process-scoped-identity.staging"
            candidate = root / "new0043-process-scoped-identity"

            backend = MODULE.receipt_artifact_paths(
                stage, candidate, MODULE.BACKEND_RELATIVE
            )
            archive = MODULE.receipt_artifact_paths(
                stage, candidate, MODULE.STATIC_RELATIVE
            )

            self.assertEqual(
                backend["path"], str(candidate / MODULE.BACKEND_RELATIVE)
            )
            self.assertEqual(
                backend["staging_path"], str(stage / MODULE.BACKEND_RELATIVE)
            )
            self.assertEqual(
                archive["path"], str(candidate / MODULE.STATIC_RELATIVE)
            )
            self.assertEqual(
                archive["staging_path"], str(stage / MODULE.STATIC_RELATIVE)
            )
            self.assertNotEqual(backend["path"], backend["staging_path"])

    def test_patch_paths_are_normalized_to_project_relative_paths(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-patch-") as temporary:
            patch = Path(temporary) / "identity.patch"
            patch.write_text(
                "--- a/hardware/google/gfxstream/host/render_control.cpp\n"
                "+++ b/hardware/google/gfxstream/host/render_control.cpp\n"
                "@@ -1 +1 @@\n"
                "-old\n+new\n",
                encoding="utf-8",
            )
            self.assertEqual(MODULE.parse_patch_paths(patch), {"host/render_control.cpp"})

    def test_patch_rename_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-rename-") as temporary:
            patch = Path(temporary) / "rename.patch"
            patch.write_text(
                "--- a/hardware/google/gfxstream/host/old.h\n"
                "+++ b/hardware/google/gfxstream/host/new.h\n",
                encoding="utf-8",
            )
            with self.assertRaises(MODULE.CandidateBuildError):
                MODULE.parse_patch_paths(patch)

    def test_dependency_closure_is_dynamic_and_reuse_stays_bounded(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-closure-") as temporary:
            root = Path(temporary)
            baseline = root / "gpu0042"
            overlay_project = baseline / "overlay" / MODULE.PROJECT
            source_root = root / "source"
            source_project = source_root / MODULE.PROJECT
            overlay_project.joinpath("host").mkdir(parents=True)
            source_project.joinpath("host").mkdir(parents=True)

            members = ["a.cpp.o", "b.cpp.o", "c.cpp.o"]
            records: dict[str, dict[str, object]] = {}
            for name, header, reaches_patch in (
                ("a.cpp.o", "patched.h", True),
                ("b.cpp.o", "stable.h", False),
                ("c.cpp.o", "stable.h", False),
            ):
                source_rel = f"host/{name.removesuffix('.o')}"
                source = overlay_project / source_rel
                source.write_text(f"int {name};\n", encoding="utf-8")
                header_path = overlay_project / "host" / header
                header_path.write_text(header + "\n", encoding="utf-8")
                object_path = baseline / "objects" / name
                depfile_path = baseline / "objects" / f"{name}.d"
                object_path.parent.mkdir(parents=True, exist_ok=True)
                object_path.write_bytes(name.encode())
                depfile_path.write_text(
                    f"{object_path}: {source} {header_path}\n", encoding="utf-8"
                )
                records[name] = {
                    "member": name,
                    "source_rel": source_rel,
                    "source": source,
                    "object": object_path,
                    "depfile": depfile_path,
                    "object_sha256": MODULE.sha256_file(object_path),
                    "depfile_sha256": MODULE.sha256_file(depfile_path),
                    "source_sha256": MODULE.sha256_file(source),
                    "expected_object_sha256": MODULE.sha256_file(object_path),
                    "expected_depfile_sha256": MODULE.sha256_file(depfile_path),
                    "expected_source_sha256": MODULE.sha256_file(source),
                    "command": None,
                }

            for record in records.values():
                record["persisted_dependencies"] = [
                    MODULE.dependency_identity(dependency)
                    for dependency in MODULE.parse_depfile(record["depfile"])
                ]

            baseline_record = {
                "candidate": baseline,
                "members": members,
                "records": records,
                "source_root": source_root,
            }
            closure = MODULE.dependency_closure(baseline_record, {"host/patched.h"})
            self.assertEqual(closure["affected_members"], ["a.cpp.o"])
            self.assertEqual(closure["reused_members"], ["b.cpp.o", "c.cpp.o"])
            reuse = MODULE.reuse_proof(baseline_record, closure, {"host/patched.h"})
            self.assertTrue(reuse["eligible"])
            self.assertFalse(reuse["full_engine_build"])

    def test_identity_lineage_is_required_only_when_identity_sources_are_touched(self) -> None:
        with self.assertRaises(MODULE.CandidateBuildError):
            MODULE.validate_identity_lineage({}, {"host/render_control.cpp"})
        identity = MODULE.validate_identity_lineage(
            {
                "native_identity_lineage": {
                    "scope": "android-package-list",
                    "target_packages_environment": "MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES",
                    "scope_environment": "MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE",
                }
            },
            {"host/render_control.cpp"},
        )
        self.assertEqual(identity["scope"], "android-package-list")

    def test_non_identity_metadata_patch_does_not_need_native_identity_record(self) -> None:
        self.assertIsNone(
            MODULE.validate_identity_lineage({}, {"host/vulkan_profile.json"})
        )

    def test_reuse_proof_uses_receipt_expected_hashes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-hash-") as temporary:
            root = Path(temporary)
            baseline = root / "gpu0042"
            project = baseline / "overlay" / MODULE.PROJECT
            source_root = root / "source"
            source = project / "host" / "stable.cpp"
            header = project / "host" / "stable.h"
            source.parent.mkdir(parents=True)
            source.write_text("int stable;\n", encoding="utf-8")
            header.write_text("#define STABLE 1\n", encoding="utf-8")
            object_path = baseline / "objects" / "stable.cpp.o"
            depfile_path = baseline / "objects" / "stable.cpp.o.d"
            object_path.parent.mkdir(parents=True)
            object_path.write_bytes(b"accepted-object")
            depfile_path.write_text(
                f"{object_path}: {source} {header}\n", encoding="utf-8"
            )
            dependency_records = [
                MODULE.dependency_identity(dependency)
                for dependency in MODULE.parse_depfile(depfile_path)
            ]
            record = {
                "source": source,
                "object": object_path,
                "depfile": depfile_path,
                "source_rel": "host/stable.cpp",
                "source_sha256": MODULE.sha256_file(source),
                "object_sha256": MODULE.sha256_file(object_path),
                "depfile_sha256": MODULE.sha256_file(depfile_path),
                "expected_source_sha256": MODULE.sha256_file(source),
                "expected_object_sha256": MODULE.sha256_file(object_path),
                "expected_depfile_sha256": MODULE.sha256_file(depfile_path),
                "persisted_dependencies": dependency_records,
            }
            baseline_record = {
                "candidate": baseline,
                "members": ["stable.cpp.o"],
                "records": {"stable.cpp.o": record},
                "source_root": source_root,
            }
            closure = {"affected_members": [], "reused_members": ["stable.cpp.o"]}
            object_path.write_bytes(b"tampered-object")
            reuse = MODULE.reuse_proof(baseline_record, closure, {"host/changed.h"})
            self.assertFalse(reuse["eligible"])
            self.assertIn("object_sha256", reuse["failures"][0]["reasons"])

    def test_dependency_identity_key_ignores_overlay_and_sdk_symlink_spellings(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-identity-") as temporary:
            root = Path(temporary)
            baseline = root / "gpu0042"
            source_root = root / "source"
            overlay_file = baseline / "overlay" / MODULE.PROJECT / "host" / "same.h"
            source_file = source_root / MODULE.PROJECT / "host" / "same.h"
            overlay_file.parent.mkdir(parents=True)
            source_file.parent.mkdir(parents=True)
            overlay_file.write_text("same\n", encoding="utf-8")
            source_file.write_text("same\n", encoding="utf-8")
            overlay_identity = MODULE.dependency_identity(overlay_file)
            source_identity = MODULE.dependency_identity(source_file)
            self.assertEqual(
                MODULE.dependency_identity_key(
                    overlay_identity,
                    source_root=source_root,
                    baseline=baseline,
                ),
                MODULE.dependency_identity_key(
                    source_identity,
                    source_root=source_root,
                    baseline=baseline,
                ),
            )

    def test_deleted_staging_dependency_maps_to_reviewed_overlay_origin(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-origin-") as temporary:
            root = Path(temporary)
            baseline = root / "gpu0042"
            source_root = root / "source"
            current = baseline / "overlay" / MODULE.PROJECT / "host" / "guest_gpu_identity.h"
            current.parent.mkdir(parents=True)
            current.write_text("#define IDENTITY 1\n", encoding="utf-8")
            deleted_staging = Path(temporary) / "deleted-staging" / "overlay" / MODULE.PROJECT / "host" / "guest_gpu_identity.h"
            normalized = MODULE.normalize_dependency_path(
                deleted_staging,
                source_root=source_root,
                baseline=baseline,
            )
            self.assertEqual(normalized, current)

    def test_rewrite_compile_command_prioritizes_new_overlay_headers(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-gpu0043-command-") as temporary:
            root = Path(temporary)
            old_overlay = root / "old" / "overlay" / MODULE.PROJECT
            new_overlay = root / "new" / "overlay" / MODULE.PROJECT
            old_source = old_overlay / "host" / "render_control.cpp"
            new_source = new_overlay / "host" / "render_control.cpp"
            output = root / "render_control.cpp.o"
            depfile = root / "render_control.cpp.o.d"
            command = [
                "clang++",
                f"-I{old_overlay}",
                f"-I{old_overlay / 'host/include'}",
                "-c",
                str(old_source),
                "-o",
                str(root / "old.o"),
                "-MF",
                str(root / "old.d"),
            ]
            rewritten = MODULE.rewrite_compile_command(
                command,
                source=new_source,
                object_path=output,
                depfile=depfile,
                old_source=old_source,
                new_overlay_project=new_overlay,
            )
            self.assertEqual(rewritten[1:3], [f"-I{new_overlay}", f"-I{new_overlay / 'host/include'}"])
            self.assertEqual(rewritten[rewritten.index("-c") + 1], str(new_source))
            self.assertEqual(rewritten[rewritten.index("-o") + 1], str(output))
            self.assertEqual(rewritten[rewritten.index("-MF") + 1], str(depfile))


if __name__ == "__main__":
    unittest.main()
