#!/usr/bin/env python3
"""Focused tests for the self-contained RuntimeBridge packaging contract."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/validate-runtime-bridge.py"
MODULE_SPEC = importlib.util.spec_from_file_location("validate_runtime_bridge", SCRIPT)
assert MODULE_SPEC is not None and MODULE_SPEC.loader is not None
MODULE = importlib.util.module_from_spec(MODULE_SPEC)
MODULE_SPEC.loader.exec_module(MODULE)


DONOR_APP_ENV = os.environ.get("MEOMEOPLAYER_TEST_RUNTIME_APP")


class RuntimeBridgePackagingTests(unittest.TestCase):
    def _minimal_source(self, root: Path) -> None:
        (root / "generated").mkdir(parents=True)
        (root / "runtime_bridge.py").write_text("# test fixture\n", encoding="utf-8")
        for relative in MODULE.GENERATED_RELATIVES:
            (root / relative).write_text("# test fixture\n", encoding="utf-8")

    def _minimal_app(self, root: Path) -> tuple[Path, Path]:
        app = root / "MeoMeoPlayer.app"
        runtime = app / "Contents/Resources/RuntimeBridge"
        self._minimal_source(runtime)
        launcher = runtime / MODULE.LAUNCHER_RELATIVE
        launcher.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        launcher.chmod(0o755)
        interpreter = runtime / MODULE.PYTHON_RELATIVE
        interpreter.parent.mkdir(parents=True)
        interpreter.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        interpreter.chmod(0o755)
        return app, interpreter

    def test_known_standalone_donor_passes_source_and_app_validation(self) -> None:
        if DONOR_APP_ENV is None:
            self.skipTest("set MEOMEOPLAYER_TEST_RUNTIME_APP for the optional donor integration check")
        donor_app = Path(DONOR_APP_ENV).expanduser().resolve()
        donor_runtime = donor_app / "Contents/Resources/RuntimeBridge"
        if not donor_runtime.is_dir():
            self.skipTest(f"configured donor runtime is unavailable: {donor_runtime}")

        source_report = MODULE.validate_runtime(donor_runtime, mode="source")
        self.assertEqual(source_report["status"], "passed")
        self.assertTrue(source_report["installable"])
        self.assertEqual(source_report["python"]["python_version"][:2], [3, 13])
        self.assertEqual(
            source_report["python"]["service"],
            "android.emulation.control.EmulatorController",
        )
        self.assertIn("grpc", source_report["python"]["modules"])
        self.assertIn("google.protobuf", source_report["python"]["modules"])

        app_report = MODULE.validate_runtime(
            donor_runtime,
            mode="app",
            app=donor_app,
            require_installable=True,
        )
        self.assertEqual(app_report["status"], "passed")
        self.assertTrue(app_report["installable"])

    def test_require_installable_rejects_diagnostic_build_metadata(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-runtime-diagnostic-") as temporary:
            app, interpreter = self._minimal_app(Path(temporary))
            (app / "Contents/Resources/MeoMeoPlayerBuildInfo.json").write_text(
                json.dumps(
                    {
                        "runtime_bridge_bundled": True,
                        "runtime_python_bundled": True,
                        "runtime_python_self_contained": True,
                        "runtime_python_mode": "standalone_python_build_standalone",
                        "runtime_validation_status": "diagnostic_incomplete",
                        "runtime_installable": False,
                    }
                ),
                encoding="utf-8",
            )
            grpc_module = app / "Contents/Resources/RuntimeBridge/grpc.py"
            protobuf_module = app / "Contents/Resources/RuntimeBridge/google/protobuf.py"
            grpc_module.parent.mkdir(parents=True, exist_ok=True)
            protobuf_module.parent.mkdir(parents=True, exist_ok=True)
            grpc_module.write_text("# test fixture\n", encoding="utf-8")
            protobuf_module.write_text("# test fixture\n", encoding="utf-8")
            probe = {
                "python_executable": str(interpreter),
                "python_version": [3, 13, 16],
                "modules": {
                    "grpc": {"file": str(grpc_module)},
                    "google.protobuf": {"file": str(protobuf_module)},
                    "emulator_controller_pb2": {
                        "file": str(app / "Contents/Resources/RuntimeBridge/generated/emulator_controller_pb2.py")
                    },
                    "emulator_controller_pb2_grpc": {
                        "file": str(app / "Contents/Resources/RuntimeBridge/generated/emulator_controller_pb2_grpc.py")
                    },
                },
                "service": "android.emulation.control.EmulatorController",
            }
            interpreter.write_text(
                "#!/bin/sh\n"
                "cat <<'EOF'\n"
                f"{json.dumps(probe)}\n"
                "EOF\n",
                encoding="utf-8",
            )
            report = MODULE.validate_runtime(
                app / "Contents/Resources/RuntimeBridge",
                mode="app",
                app=app,
                require_installable=True,
            )

        self.assertEqual(report["status"], "failed")
        self.assertFalse(report["installable"])
        self.assertTrue(any("not installable" in error for error in report["errors"]), report)
        self.assertTrue(any("diagnostic_incomplete" in error for error in report["errors"]), report)

    def test_missing_standalone_interpreter_is_not_installable(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-runtime-missing-python-") as temporary:
            runtime = Path(temporary)
            self._minimal_source(runtime)
            report = MODULE.validate_runtime(runtime, mode="source")

        self.assertEqual(report["status"], "failed")
        self.assertFalse(report["installable"])
        self.assertTrue(
            any("python/bin/python3.13" in error for error in report["errors"]),
            report,
        )

    def test_dependency_probe_failure_is_not_installable(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-runtime-missing-deps-") as temporary:
            runtime = Path(temporary)
            self._minimal_source(runtime)
            interpreter = runtime / "python/bin/python3.13"
            interpreter.parent.mkdir(parents=True)
            interpreter.write_text(
                "#!/bin/sh\n"
                "echo 'ModuleNotFoundError: No module named grpc' >&2\n"
                "exit 1\n",
                encoding="utf-8",
            )
            interpreter.chmod(0o755)
            report = MODULE.validate_runtime(runtime, mode="source")

        self.assertEqual(report["status"], "failed")
        self.assertFalse(report["installable"])
        self.assertTrue(
            any("dependency probe exited" in error for error in report["errors"]),
            report,
        )


if __name__ == "__main__":
    unittest.main()
