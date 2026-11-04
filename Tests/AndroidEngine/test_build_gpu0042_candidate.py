#!/usr/bin/env python3
"""Behavioral contract checks for the GPU0042 candidate driver."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock


SCRIPT = Path(__file__).resolve().parents[2] / "Scripts/build-gpu0042-candidate.py"
SPEC = importlib.util.spec_from_file_location("build_gpu0042_candidate", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class GPU0042CandidateContractTests(unittest.TestCase):
    def _entry(self, relative: str, payload: bytes) -> dict[str, object]:
        digest = hashlib.sha256(payload).hexdigest()
        return {
            "path": relative,
            "postimage_sha256": digest,
            "postimage_size_bytes": len(payload),
            "preimage_present": True,
            "preimage_sha256": digest,
        }

    def test_incomplete_overlay_is_rejected(self) -> None:
        first = b"first postimage"
        second = b"second postimage"
        entries = [self._entry("host/first.h", first), self._entry("host/second.h", second)]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "hardware/google/gfxstream"
            (root / "host").mkdir(parents=True)
            (root / "host/first.h").write_bytes(first)
            with self.assertRaises(MODULE.CandidateBuildError):
                MODULE.verify_overlay_inventory(root, entries)

    def test_overlay_hash_drift_is_rejected(self) -> None:
        payload = b"recorded postimage"
        entries = [self._entry("host/frame_buffer.h", payload)]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "hardware/google/gfxstream"
            target = root / "host/frame_buffer.h"
            target.parent.mkdir(parents=True)
            target.write_bytes(b"drifted postimage")
            with self.assertRaises(MODULE.CandidateBuildError):
                MODULE.verify_overlay_inventory(root, entries)

    def test_archive_member_count_and_order_are_strict(self) -> None:
        expected = ["one.o", "two.o", "three.o"]
        self.assertEqual(
            MODULE.verify_member_order(["__.SYMDEF", *expected], expected), expected
        )
        for actual in (
            ["__.SYMDEF", "one.o", "two.o"],
            ["__.SYMDEF", "one.o", "three.o", "two.o"],
            ["__.SYMDEF", *expected, "unexpected.o"],
        ):
            with self.subTest(actual=actual):
                with self.assertRaises(MODULE.CandidateBuildError):
                    MODULE.verify_member_order(actual, expected)

    def test_codesign_details_parse_adhoc_sha256_cdhash_and_sdk_contract(self) -> None:
        details = MODULE.parse_codesign_details(
            """Executable=/tmp/libgfxstream_backend.dylib
Format=Mach-O thin (arm64)
CodeDirectory v=20400 size=12726 flags=0x2(adhoc) hashes=391+2 location=embedded
VersionPlatform=1
VersionMin=1769472
VersionSDK=1769472
Hash type=sha256 size=32
CandidateCDHashFull sha256=fb36f92a7c2b6cb8a21d6b67bf2597d4639e8942f0c2407243474dbfe06b1439
Page size=16384
Signature=adhoc
"""
        )
        self.assertEqual(details["Signature"], "adhoc")
        self.assertEqual(details["Hash type"], "sha256")
        self.assertEqual(details["Hash size"], "32")
        self.assertEqual(details["VersionSDK"], "1769472")
        self.assertEqual(
            details["CandidateCDHashFull"],
            "fb36f92a7c2b6cb8a21d6b67bf2597d4639e8942f0c2407243474dbfe06b1439",
        )

    def test_macho_load_commands_parse_install_name_rpath_and_signature(self) -> None:
        commands = MODULE.parse_macho_load_commands(
            """Load command 12
          cmd LC_ID_DYLIB
      cmdsize 56
         name @rpath/libgfxstream_backend.dylib (offset 24)
Load command 13
          cmd LC_LOAD_DYLIB
         name @rpath/libemugl_common.dylib (offset 24)
Load command 14
          cmd LC_RPATH
          path @loader_path (offset 12)
Load command 15
          cmd LC_CODE_SIGNATURE
      dataoff 6400768
     datasize 12800
"""
        )
        self.assertEqual(commands["id_dylib"], "@rpath/libgfxstream_backend.dylib")
        self.assertEqual(commands["dylib_loads"], ["@rpath/libemugl_common.dylib"])
        self.assertEqual(commands["rpaths"], ["@loader_path"])
        self.assertEqual(commands["code_signature"], {"dataoff": 6400768, "datasize": 12800})

    def _ten_postimage_fixture(self, root: Path) -> tuple[list[dict[str, object]], list[dict[str, object]]]:
        overlay = root / "hardware/google/gfxstream"
        (overlay / "host").mkdir(parents=True)
        entries: list[dict[str, object]] = []
        dependency_paths: list[Path] = []
        for index in range(10):
            relative = f"host/postimage-{index}.h"
            payload = f"postimage {index}".encode()
            target = overlay / relative
            target.write_bytes(payload)
            entries.append(
                {
                    "path": relative,
                    "postimage_sha256": hashlib.sha256(payload).hexdigest(),
                    "postimage_size_bytes": len(payload),
                    "preimage_present": False,
                    "preimage_sha256": hashlib.sha256(payload).hexdigest(),
                }
            )
            dependency_paths.append(target)
        source = overlay / "host/render_window.cpp"
        source.write_text("int render_window_fixture();\n", encoding="utf-8")
        depfile = root / "render_window.cpp.o.d"
        depfile.write_text(
            str(root / "render_window.cpp.o")
            + ": "
            + " ".join(str(path) for path in dependency_paths)
            + "\n",
            encoding="utf-8",
        )
        records = [
            {
                "member": "render_window.cpp.o",
                "source": str(source),
                "depfile": str(depfile),
            }
        ]
        return entries, records

    def test_compiled_depfiles_bind_all_ten_postimages(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            entries, records = self._ten_postimage_fixture(Path(temporary))
            result = MODULE.verify_compiled_postimage_dependencies(
                records,
                overlay_project=Path(temporary) / "hardware/google/gfxstream",
                entries=entries,
                affected_members={"render_window.cpp.o"},
            )
            self.assertTrue(result["all_10_postimages_used"])
            self.assertEqual(len(result["postimages"]), 10)

    def test_compiled_depfiles_reject_missing_postimage(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            entries, records = self._ten_postimage_fixture(Path(temporary))
            depfile = Path(records[0]["depfile"])
            lines = depfile.read_text(encoding="utf-8").split()
            depfile.write_text(" ".join(lines[:-1]) + "\n", encoding="utf-8")
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "every GPU0042 postimage"):
                MODULE.verify_compiled_postimage_dependencies(
                    records,
                    overlay_project=Path(temporary) / "hardware/google/gfxstream",
                    entries=entries,
                    affected_members={"render_window.cpp.o"},
                )

    def test_compiled_depfiles_reject_postimage_hash_drift(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            entries, records = self._ten_postimage_fixture(Path(temporary))
            drifted = Path(temporary) / "hardware/google/gfxstream/host/postimage-7.h"
            drifted.write_bytes(b"changed after compile")
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "wrong postimage"):
                MODULE.verify_compiled_postimage_dependencies(
                    records,
                    overlay_project=Path(temporary) / "hardware/google/gfxstream",
                    entries=entries,
                    affected_members={"render_window.cpp.o"},
                )

    def test_resource_binding_rejects_unreviewed_fallback_mode(self) -> None:
        incremental = {
            "eligible": True,
        }
        fallback = {
            "eligible": False,
        }
        base = {
            "compile_members": ["changed.cpp.o"],
            "compile_member_count": 1,
            "reused_member_count": 9,
            "overlay_bytes": 10,
            "compile_object_bytes": 20,
            "reused_object_bytes": 30,
            "baseline_archive_bytes": 40,
            "baseline_dylib_bytes": 50,
            "estimated_required_bytes": 60,
            "required_free_bytes_with_headroom": 70,
        }
        fallback_plan = dict(base, compile_members=[f"member-{index}.o" for index in range(23)], compile_member_count=23, reused_member_count=0)
        self.assertNotEqual(
            MODULE.resource_plan_binding(base, incremental)["sha256"],
            MODULE.resource_plan_binding(fallback_plan, fallback)["sha256"],
        )

    def test_resource_plan_counts_stage_and_summary_source_sizes_identically(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "baseline.a"
            archive.write_bytes(b"archive")
            baseline = {
                "expected_members": ["changed.cpp.o"],
                "records": {"changed.cpp.o": {"object_size_bytes": 20}},
                "archive": archive,
                "candidate": root / "baseline-candidate",
            }
            closure = {
                "affected_members": ["changed.cpp.o"],
                "reused_members": [],
            }
            reuse = {"eligible": True}
            # stage_overlay uses size_bytes for a copied source, whereas the
            # pre-stage summary uses source_size_bytes.  These must produce
            # one identical reviewed/build-time estimate.
            stage_overlay = {
                "postimages": [{"size_bytes": 10}],
                "mirrored_affected_sources": [
                    {"source": "/tmp/changed.cpp", "size_bytes": 17}
                ],
            }
            summary_overlay = {
                "postimages": [{"size_bytes": 10}],
                "mirrored_affected_sources": [
                    {"source": "/tmp/changed.cpp", "source_size_bytes": 17}
                ],
            }
            stage_plan = MODULE.resource_plan(
                baseline, closure, reuse, stage_overlay, root / "candidate"
            )
            summary_plan = MODULE.resource_plan(
                baseline, closure, reuse, summary_overlay, root / "candidate"
            )
            self.assertEqual(stage_plan["overlay_bytes"], 27)
            self.assertEqual(stage_plan["overlay_bytes"], summary_plan["overlay_bytes"])

    def test_link_command_binds_exported_symbols_list_and_preserves_token(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "libgfxstream_backend.a"
            export_list = root / "libgfxstream_backend.supported.exports"
            old_output = root / "libgfxstream_backend.dylib"
            archive.write_bytes(b"archive fixture")
            export_list.write_text("_entry\n", encoding="utf-8")
            baseline = {
                "archive": str(archive),
                "link_command": [
                    "ld",
                    "-dynamiclib",
                    f"-Wl,-exported_symbols_list,{export_list}",
                    "-o",
                    str(old_output),
                    str(archive),
                ],
            }
            command, runtime_inputs = MODULE.build_link_command(
                baseline, root / "candidate.a", root / "candidate.dylib"
            )
            self.assertIn(f"-Wl,-exported_symbols_list,{export_list}", command)
            self.assertEqual(len(runtime_inputs), 1)
            self.assertEqual(runtime_inputs[0]["path"], str(export_list))
            self.assertEqual(runtime_inputs[0]["role"], "exported_symbols_list")
            identities = MODULE.link_input_identities(runtime_inputs)
            self.assertEqual(identities[0]["role"], "exported_symbols_list")
            self.assertEqual(
                identities[0]["sha256"], hashlib.sha256(b"_entry\n").hexdigest()
            )

    def test_link_command_supports_split_exported_symbols_list_form(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "backend.a"
            export_list = root / "backend.exports"
            output = root / "backend.dylib"
            archive.write_bytes(b"archive")
            export_list.write_text("_entry\n", encoding="utf-8")
            baseline = {
                "archive": str(archive),
                "link_command": [
                    "ld",
                    "-dynamiclib",
                    "-Wl,-exported_symbols_list",
                    str(export_list),
                    "-o",
                    str(output),
                    str(archive),
                ],
            }
            command, runtime_inputs = MODULE.build_link_command(
                baseline, root / "candidate.a", root / "candidate.dylib"
            )
            self.assertEqual(command[2:4], ["-Wl,-exported_symbols_list", str(export_list)])
            self.assertEqual([item["path"] for item in runtime_inputs], [str(export_list)])

    def test_sdk_directory_identity_fences_content_and_root_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            target = root / "SDK-target"
            nested = target / "nested"
            nested.mkdir(parents=True)
            (target / "a.txt").write_text("one", encoding="utf-8")
            (nested / "b.txt").write_text("two", encoding="utf-8")
            (nested / "alias").symlink_to("b.txt")
            sdk = root / "MacOSX27.0.sdk"
            sdk.symlink_to("SDK-target", target_is_directory=True)

            first = MODULE.directory_identity(sdk, "test SDK")
            second = MODULE.directory_identity(sdk, "test SDK")
            self.assertEqual(first["kind"], "symlink_directory")
            self.assertEqual(first["link_target"], "SDK-target")
            self.assertEqual(first["content_manifest"]["entry_count"], 4)
            self.assertEqual(
                first["content_manifest"]["sha256"],
                second["content_manifest"]["sha256"],
            )

            (target / "a.txt").write_text("changed", encoding="utf-8")
            changed = MODULE.directory_identity(sdk, "test SDK")
            self.assertNotEqual(
                first["content_manifest"]["sha256"],
                changed["content_manifest"]["sha256"],
            )

    def test_rtld_probe_rejects_missing_export_report(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            dylib = root / "libgfxstream_backend.dylib"
            dylib.write_bytes(b"fixture dylib")
            with mock.patch.object(
                MODULE,
                "run_capture_with_environment",
                return_value='{"missing":["_missing"],"found_count":1}',
            ):
                with self.assertRaisesRegex(MODULE.CandidateBuildError, "missed exports"):
                    MODULE.run_rtld_now_probe(
                        dylib,
                        expected_exports=["_present", "_missing"],
                        runtime_inputs=[],
                        work_root=root,
                    )

    def test_support_toolchain_fences_resolved_compiler_and_archive_tools(self) -> None:
        binaries = MODULE._toolchain_binary_identities(
            "xcrun clang++",
            archive_tool=Path("/usr/bin/ar"),
            ranlib_tool=Path("/usr/bin/ranlib"),
            label="test support",
        )
        self.assertEqual(
            [item["role"] for item in binaries],
            ["compiler_launcher", "compiler", "archive_tool", "ranlib_tool"],
        )
        for item in binaries:
            with self.subTest(role=item["role"]):
                path = Path(item["path"])
                actual = MODULE.dependency_identity(path, "toolchain binary")
                self.assertEqual(item["sha256"], actual["sha256"])
                self.assertEqual(item["size_bytes"], actual["size_bytes"])
                self.assertEqual(item["kind"], actual["kind"])
                self.assertEqual(item["resolved_path"], str(path.resolve(strict=True)))
        compiler = next(item for item in binaries if item["role"] == "compiler")
        self.assertEqual(compiler["kind"], "symlink")
        self.assertEqual(compiler["link_target"], "clang")

    def test_support_toolchain_rejects_unpinned_compiler_launcher(self) -> None:
        with self.assertRaisesRegex(MODULE.CandidateBuildError, "must start with xcrun clang"):
            MODULE._toolchain_binary_identities(
                "clang++",
                archive_tool=Path("/usr/bin/ar"),
                ranlib_tool=Path("/usr/bin/ranlib"),
                label="test support",
            )

    def _support_runtime_fixture(self, root: Path) -> dict[str, object]:
        """Build a loaded support object without depending on external receipts."""
        export_list = root / "exports.list"
        export_list.write_text("_entry\n", encoding="utf-8")
        old_archive = root / "old-backend.a"
        old_archive.write_bytes(b"old")
        fresh: dict[str, dict[str, object]] = {}
        for role in MODULE.SUPPORT_ARCHIVE_ROLES:
            archive = root / f"fresh-{role}.a"
            receipt = root / f"fresh-{role}.json"
            archive.write_bytes(f"fresh-{role}".encode())
            receipt.write_text(json.dumps({"role": role}) + "\n", encoding="utf-8")
            fresh[role] = {
                "role": role,
                "historical_path": MODULE.HISTORICAL_SUPPORT_ARCHIVES[role]["historical_path"],
                "historical_sha256": MODULE.HISTORICAL_SUPPORT_ARCHIVES[role]["historical_sha256"],
                "fresh_path": str(archive),
                "fresh_receipt_path": str(receipt),
                "fresh_inputs": [
                    MODULE._support_record_path(archive, label=f"{role} archive"),
                    MODULE._support_record_path(receipt, label=f"{role} receipt"),
                ],
                "gates": {"source": {}, "dependencies": {}, "toolchain": {}, "provenance": {}},
            }
        return {
            "manifest_path": None,
            "manifest_identity": {"kind": "regular", "path": str(root / "manifest.json"), "sha256": "0" * 64, "size_bytes": 0},
            "document": {"schema": MODULE.SCHEMA_SUPPORT_ARCHIVE},
            "replacements": fresh,
            "baseline": {
                "archive": str(old_archive),
                "link_command": [
                    "ld",
                    "-dynamiclib",
                    f"-Wl,-exported_symbols_list,{export_list}",
                    "-o",
                    str(root / "old.dylib"),
                    str(old_archive),
                    MODULE.HISTORICAL_SUPPORT_ARCHIVES["gl_server"]["historical_path"],
                    MODULE.HISTORICAL_SUPPORT_ARCHIVES["gles_v2"]["historical_path"],
                ],
            },
        }

    def test_support_recipe_replaces_only_the_two_explicit_historical_inputs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            support = self._support_runtime_fixture(root)
            baseline = support["baseline"]
            command, runtime_inputs = MODULE.build_link_command(
                baseline,
                root / "candidate.a",
                root / "candidate.dylib",
                support,
            )
            self.assertNotIn(MODULE.HISTORICAL_SUPPORT_ARCHIVES["gl_server"]["historical_path"], command)
            self.assertNotIn(MODULE.HISTORICAL_SUPPORT_ARCHIVES["gles_v2"]["historical_path"], command)
            self.assertIn(str(root / "fresh-gl_server.a"), command)
            self.assertIn(str(root / "fresh-gles_v2.a"), command)
            roles = [item.get("role") for item in runtime_inputs]
            self.assertIn("fresh_support_archive:gl_server", roles)
            self.assertIn("fresh_support_archive:gles_v2", roles)

    def test_support_recipe_does_not_mask_an_unrelated_missing_link_input(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            support = self._support_runtime_fixture(root)
            baseline = support["baseline"]
            baseline["link_command"].append(str(root / "unrelated-missing-input.a"))
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "unrelated linker input disappeared"):
                MODULE.build_link_command(
                    baseline,
                    root / "candidate.a",
                    root / "candidate.dylib",
                    support,
                )

    def test_support_fingerprint_rejects_fresh_input_drift(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            support = self._support_runtime_fixture(root)
            first = MODULE.support_archive_fingerprint(support)
            archive = root / "fresh-gl_server.a"
            archive.write_bytes(b"changed")
            with self.assertRaises(MODULE.CandidateBuildError):
                MODULE.support_archive_fingerprint(support)
            self.assertNotEqual(first["replacements"][0]["fresh_archive"]["sha256"], hashlib.sha256(b"changed").hexdigest())

    def test_support_manifest_rejects_unknown_schema_and_nonexact_replacement_set(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            unknown = root / "unknown.json"
            unknown.write_text(json.dumps({"schema": "legacy"}), encoding="utf-8")
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "unexpected GPU0042 support archive manifest schema"):
                MODULE.load_support_archive_manifest(unknown)
            legacy_v1 = root / "legacy-v1.json"
            legacy_v1.write_text(
                json.dumps(
                    {
                        "schema": "meomeoplayer.android-engine.gpu0042-support-archive-manifest.v1"
                    }
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "unexpected GPU0042 support archive manifest schema"):
                MODULE.load_support_archive_manifest(legacy_v1)
            malformed = root / "malformed.json"
            malformed.write_text(
                json.dumps(
                    {
                        "schema": MODULE.SCHEMA_SUPPORT_ARCHIVE,
                        "status": "fresh_support_recipe_verified",
                        "candidate": "GPU0042",
                        "replacement_not_historical_restoration": True,
                        "replacements": [],
                    }
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "exactly two replacements"):
                MODULE.load_support_archive_manifest(malformed)

    def test_create_only_support_receipt_refuses_existing_and_dangling_paths(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            existing = root / "existing.json"
            existing.write_text("{}", encoding="utf-8")
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "refusing to overwrite"):
                MODULE.atomic_create_json(existing, {"schema": MODULE.SCHEMA_SUPPORT_ARCHIVE})
            dangling = root / "dangling.json"
            dangling.symlink_to(root / "missing.json")
            with self.assertRaisesRegex(MODULE.CandidateBuildError, "refusing to overwrite"):
                MODULE.atomic_create_json(dangling, {"schema": MODULE.SCHEMA_SUPPORT_ARCHIVE})


if __name__ == "__main__":
    unittest.main()
