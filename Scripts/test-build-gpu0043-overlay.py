#!/usr/bin/env python3
"""Focused regression test for the GPU0043 complete project overlay."""

from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock


BUILDER = Path(__file__).with_name("build-gpu0043-candidate.py")
SPEC = importlib.util.spec_from_file_location("gpu0043_builder", BUILDER)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError(f"could not import builder: {BUILDER}")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class CompleteOverlayTests(unittest.TestCase):
    def test_seed_copy_rejects_source_mutation_during_copy(self) -> None:
        """A source edit between copy and post-copy verification must fail."""

        with tempfile.TemporaryDirectory(prefix="gpu0043-copy-race-test-") as raw:
            root = Path(raw)
            source_project = root / "source/hardware/google/gfxstream"
            destination_project = root / "stage/overlay/hardware/google/gfxstream"
            source_host = source_project / "host"
            source_host.mkdir(parents=True)
            source_file = source_host / "transitive.h"
            source_file.write_text("#define GPU0043_VALUE 1\n")
            original_copytree = shutil.copytree

            def copy_then_mutate(*args, **kwargs):
                result = original_copytree(*args, **kwargs)
                source_file.write_text("#define GPU0043_VALUE 2\n")
                return result

            with mock.patch.object(MODULE.shutil, "copytree", side_effect=copy_then_mutate):
                with self.assertRaises(MODULE.CandidateBuildError):
                    MODULE.materialize_complete_project_overlay(
                        source_project,
                        destination_project,
                    )

    def test_quoted_transitive_include_resolves_to_overlay_postimage(self) -> None:
        """A quoted include must not escape to the canonical preimage tree."""

        clang = None
        developer_dir = os.environ.get(
            "DEVELOPER_DIR", "/Applications/Xcode-beta.app/Contents/Developer"
        )
        xcrun = Path("/usr/bin/xcrun")
        if xcrun.is_file():
            probe = subprocess.run(
                [str(xcrun), "--find", "clang++"],
                env={**os.environ, "DEVELOPER_DIR": developer_dir},
                check=False,
                capture_output=True,
                text=True,
            )
            if probe.returncode == 0 and probe.stdout.strip():
                clang = probe.stdout.strip()
        if clang is None:
            clang = shutil.which("clang++")
        if clang is None:
            self.skipTest("clang++ is required for the staged dependency probe")

        with tempfile.TemporaryDirectory(prefix="gpu0043-overlay-test-") as raw:
            root = Path(raw)
            source_project = root / "source" / "hardware/google/gfxstream"
            baseline_project = root / "baseline-overlay" / "hardware/google/gfxstream"
            destination_project = root / "stage" / "overlay/hardware/google/gfxstream"
            source_host = source_project / "host"
            baseline_host = baseline_project / "host"
            source_host.mkdir(parents=True)
            baseline_host.mkdir(parents=True)

            (source_host / "consumer.cpp").write_text(
                '#include "wrapper.h"\nint value() { return GPU0043_VALUE; }\n'
            )
            (source_host / "wrapper.h").write_text('#include "transitive.h"\n')
            (source_host / "transitive.h").write_text("#define GPU0043_VALUE 1\n")
            (baseline_host / "transitive.h").write_text("#define GPU0043_VALUE 2\n")

            MODULE.materialize_complete_project_overlay(
                source_project,
                destination_project,
            )
            shutil.copytree(baseline_project, destination_project, symlinks=True, dirs_exist_ok=True)

            self.assertEqual(
                (destination_project / "host/transitive.h").read_text(),
                "#define GPU0043_VALUE 2\n",
            )
            object_path = root / "consumer.o"
            depfile = root / "consumer.d"
            result = subprocess.run(
                [
                    clang,
                    "-std=c++17",
                    "-I",
                    str(destination_project / "host"),
                    "-MMD",
                    "-MF",
                    str(depfile),
                    "-c",
                    str(destination_project / "host/consumer.cpp"),
                    "-o",
                    str(object_path),
                ],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            dependencies = MODULE.parse_depfile(depfile)
            self.assertIn((destination_project / "host/transitive.h").resolve(), dependencies)
            self.assertNotIn((source_project / "host/transitive.h").resolve(), dependencies)

    def test_qemu_relative_gfxstream_include_roots_are_rewritten(self) -> None:
        """Legacy qemu/../../hardware spellings must use the same overlay."""

        with tempfile.TemporaryDirectory(prefix="gpu0043-command-test-") as raw:
            root = Path(raw)
            source_project = root / "source/hardware/google/gfxstream"
            overlay_project = root / "stage/overlay/hardware/google/gfxstream"
            source_file = source_project / "host/consumer.cpp"
            source_file.parent.mkdir(parents=True)
            overlay_project.joinpath("host").mkdir(parents=True)
            source_file.write_text("int value();\n")
            command = [
                "clang++",
                f"-I{root}/source/external/qemu/../../hardware/google/gfxstream/host",
                f"-I{source_project}/host",
                "-isystem",
                str(root / "source/external/qemu/../../hardware/google/gfxstream/host"),
                "-iquote",
                str(source_project / "host"),
                "-c",
                str(source_file),
                "-o",
                str(root / "old.o"),
            ]
            rewritten = MODULE.rewrite_compile_command(
                command,
                source=overlay_project / "host/consumer.cpp",
                object_path=root / "new.o",
                depfile=root / "new.d",
                old_source=source_file,
                new_overlay_project=overlay_project,
                canonical_project=source_project,
            )
            self.assertIn(f"-I{overlay_project}/host", rewritten)
            self.assertIn(str(overlay_project / "host"), rewritten)
            self.assertNotIn(
                f"-I{root}/source/external/qemu/../../hardware/google/gfxstream/host",
                rewritten,
            )
            self.assertNotIn(f"-I{source_project}/host", rewritten)


if __name__ == "__main__":
    unittest.main()
