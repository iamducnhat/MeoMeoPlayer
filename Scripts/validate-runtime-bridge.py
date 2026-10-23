#!/usr/bin/env python3
"""Validate the self-contained RuntimeBridge payload used by MeoMeoPlayer.

The packaged instance app resolves both ``runtime_bridge.py`` and its Python
interpreter through the manager bundle.  A host Python installation is not a
valid substitute: it may have no gRPC dependencies and it may be unavailable
to a signed app.  This validator therefore probes the exact standalone
interpreter from an isolated environment and imports the generated bindings
from the candidate payload itself.

The command is intentionally usable before app assembly (``--source``) and
after assembly (``--app``).  It writes a credential-free JSON receipt when
``--json-out`` is supplied and exits nonzero for an incomplete payload.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import subprocess
from typing import Any


SCHEMA = "meomeoplayer.runtime-bridge-validation.v1"
PYTHON_RELATIVE = Path("python/bin/python3.13")
BRIDGE_RELATIVE = Path("runtime_bridge.py")
GENERATED_RELATIVES = (
    Path("generated/emulator_controller_pb2.py"),
    Path("generated/emulator_controller_pb2_grpc.py"),
)
LAUNCHER_RELATIVE = Path("run-runtime-bridge.sh")


class RuntimeBridgeValidationError(RuntimeError):
    """A RuntimeBridge packaging invariant failed."""


def _absolute(path: str | os.PathLike[str], label: str) -> Path:
    candidate = Path(path).expanduser()
    if not candidate.is_absolute():
        raise RuntimeBridgeValidationError(f"{label} must be absolute: {candidate}")
    if "\x00" in os.fspath(candidate) or "\\" in os.fspath(candidate):
        raise RuntimeBridgeValidationError(f"{label} contains an unsafe path: {candidate}")
    return Path(os.path.abspath(os.fspath(candidate)))


def _regular_file(path: Path, label: str) -> None:
    if path.is_symlink():
        raise RuntimeBridgeValidationError(f"{label} must not be a symlink: {path}")
    if not path.is_file():
        raise RuntimeBridgeValidationError(f"{label} is missing: {path}")


def _executable_file(path: Path, label: str) -> None:
    _regular_file(path, label)
    if not os.access(path, os.X_OK):
        raise RuntimeBridgeValidationError(f"{label} is not executable: {path}")


def _is_within(path: Path, parent: Path) -> bool:
    try:
        path.resolve(strict=False).relative_to(parent.resolve(strict=False))
    except ValueError:
        return False
    return True


def _check_symlinks(root: Path) -> int:
    count = 0
    for candidate in root.rglob("*"):
        if not candidate.is_symlink():
            continue
        count += 1
        if not candidate.exists():
            raise RuntimeBridgeValidationError(f"RuntimeBridge contains a dangling symlink: {candidate}")
        if not _is_within(candidate, root):
            raise RuntimeBridgeValidationError(
                f"RuntimeBridge symlink resolves outside the bundled payload: {candidate}"
            )
    return count


def _probe_interpreter(interpreter: Path, runtime_root: Path) -> dict[str, Any]:
    """Import the exact runtime dependencies in a clean child process."""

    generated = runtime_root / "generated"
    probe = r'''
import importlib
import json
import sys


def module_info(name):
    module = importlib.import_module(name)
    return {
        "file": getattr(module, "__file__", None),
        "version": getattr(module, "__version__", None),
    }


modules = {
    "grpc": module_info("grpc"),
    "google.protobuf": module_info("google.protobuf"),
    "emulator_controller_pb2": module_info("emulator_controller_pb2"),
    "emulator_controller_pb2_grpc": module_info("emulator_controller_pb2_grpc"),
}
import emulator_controller_pb2 as pb2
service = pb2.DESCRIPTOR.services_by_name.get("EmulatorController")
if service is None:
    raise RuntimeError("generated bindings do not expose EmulatorController")
print(json.dumps({
    "python_executable": sys.executable,
    "python_version": list(sys.version_info[:3]),
    "modules": modules,
    "service": service.full_name,
}, sort_keys=True))
'''

    # Remove inherited interpreter selection and package paths.  The bundled
    # interpreter must supply grpc/protobuf itself; importing a host package
    # would make an incomplete app appear valid.
    environment = dict(os.environ)
    for key in ("PYTHONHOME", "PYTHONPATH", "PYTHONUSERBASE", "VIRTUAL_ENV"):
        environment.pop(key, None)
    environment.update(
        {
            "PYTHONNOUSERSITE": "1",
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONPATH": str(generated),
        }
    )
    try:
        completed = subprocess.run(
            [str(interpreter), "-B", "-c", probe],
            cwd=str(runtime_root),
            env=environment,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise RuntimeBridgeValidationError(f"standalone Python probe failed: {error}") from error

    if completed.returncode != 0:
        detail = (completed.stderr or completed.stdout).strip().replace("\n", " ")
        if len(detail) > 800:
            detail = detail[:800] + "..."
        raise RuntimeBridgeValidationError(
            f"standalone Python dependency probe exited {completed.returncode}: {detail or 'no diagnostic'}"
        )
    try:
        result = json.loads(completed.stdout)
    except json.JSONDecodeError as error:
        raise RuntimeBridgeValidationError("standalone Python dependency probe returned invalid JSON") from error
    if not isinstance(result, dict):
        raise RuntimeBridgeValidationError("standalone Python dependency probe returned a non-object")

    version = result.get("python_version")
    if not isinstance(version, list) or len(version) < 2 or version[:2] != [3, 13]:
        raise RuntimeBridgeValidationError(f"bundled Python must be 3.13, got {version!r}")
    reported_executable = result.get("python_executable")
    if not isinstance(reported_executable, str) or not reported_executable:
        raise RuntimeBridgeValidationError("standalone Python probe omitted its executable path")
    reported_executable_path = Path(reported_executable).resolve(strict=False)
    if reported_executable_path != interpreter.resolve(strict=False):
        raise RuntimeBridgeValidationError(
            "standalone Python probe used a different interpreter: "
            f"{reported_executable_path} (expected {interpreter.resolve(strict=False)})"
        )
    modules = result.get("modules")
    if not isinstance(modules, dict):
        raise RuntimeBridgeValidationError("standalone Python probe omitted module evidence")
    for name in ("grpc", "google.protobuf", "emulator_controller_pb2", "emulator_controller_pb2_grpc"):
        evidence = modules.get(name)
        if not isinstance(evidence, dict) or not evidence.get("file"):
            raise RuntimeBridgeValidationError(f"standalone Python could not import {name}")
        module_path = Path(str(evidence["file"])).resolve(strict=False)
        expected_root = generated if name.startswith("emulator_controller_") else runtime_root
        if not _is_within(module_path, expected_root):
            raise RuntimeBridgeValidationError(
                f"{name} resolved outside the bundled RuntimeBridge payload: {module_path}"
            )
    if result.get("service") != "android.emulation.control.EmulatorController":
        raise RuntimeBridgeValidationError("generated bindings exposed an unexpected EmulatorController service")
    return result


def _load_build_info(app: Path) -> dict[str, Any] | None:
    path = app / "Contents/Resources/MeoMeoPlayerBuildInfo.json"
    if not path.exists():
        return None
    _regular_file(path, "MeoMeoPlayerBuildInfo.json")
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise RuntimeBridgeValidationError(f"could not read MeoMeoPlayerBuildInfo.json: {error}") from error
    if not isinstance(value, dict):
        raise RuntimeBridgeValidationError("MeoMeoPlayerBuildInfo.json must contain an object")
    return value


def validate_runtime(
    runtime_root: Path,
    *,
    mode: str,
    app: Path | None = None,
    require_installable: bool = False,
) -> dict[str, Any]:
    """Return a JSON-compatible validation receipt without mutating inputs."""

    report: dict[str, Any] = {
        "schema": SCHEMA,
        "status": "failed",
        "installable": False,
        "mode": mode,
        "runtime_root": str(runtime_root),
        "checks": {},
        "errors": [],
    }

    def error(message: str) -> None:
        report["errors"].append(message)

    if not runtime_root.exists() or not runtime_root.is_dir():
        error(f"RuntimeBridge directory is missing: {runtime_root}")
        return report

    required = [BRIDGE_RELATIVE, *GENERATED_RELATIVES, PYTHON_RELATIVE]
    for relative in required:
        path = runtime_root / relative
        try:
            if relative == PYTHON_RELATIVE:
                _executable_file(path, f"RuntimeBridge {relative}")
            else:
                _regular_file(path, f"RuntimeBridge {relative}")
        except RuntimeBridgeValidationError as failure:
            error(str(failure))
    if mode == "app":
        launcher = runtime_root / LAUNCHER_RELATIVE
        try:
            _executable_file(launcher, "RuntimeBridge launcher")
        except RuntimeBridgeValidationError as failure:
            error(str(failure))

    try:
        report["checks"]["symlink_count"] = _check_symlinks(runtime_root / "python")
    except RuntimeBridgeValidationError as failure:
        error(str(failure))

    interpreter = runtime_root / PYTHON_RELATIVE
    if interpreter.is_file() and not interpreter.is_symlink() and os.access(interpreter, os.X_OK):
        report["interpreter"] = str(interpreter)
        try:
            probe = _probe_interpreter(interpreter, runtime_root)
            report["python"] = probe
        except RuntimeBridgeValidationError as failure:
            error(str(failure))

    if app is not None:
        try:
            build_info = _load_build_info(app)
        except RuntimeBridgeValidationError as failure:
            error(str(failure))
            build_info = None
        if build_info is not None:
            report["build_info"] = build_info
            if build_info.get("runtime_installable") is False:
                error("build receipt marks the RuntimeBridge payload as not installable")
            if build_info.get("runtime_validation_status") in {"failed", "diagnostic_incomplete", "incomplete"}:
                error(
                    "build receipt marks RuntimeBridge validation as "
                    f"{build_info['runtime_validation_status']}"
                )
            for field in ("runtime_bridge_bundled", "runtime_python_bundled", "runtime_python_self_contained"):
                if field in build_info and build_info[field] is not True:
                    error(f"build receipt field {field} is not true")
            if "runtime_python_mode" in build_info and build_info["runtime_python_mode"] != "standalone_python_build_standalone":
                error("build receipt does not identify the standalone Python runtime mode")
        elif require_installable:
            error("installable app is missing MeoMeoPlayerBuildInfo.json")

    if report["errors"]:
        return report
    report["status"] = "passed"
    report["installable"] = True
    return report


def _write_report(path: Path, report: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp")
    temporary.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--source", metavar="RUNTIME_BRIDGE_DIR")
    group.add_argument("--app", metavar="MEOMEOPLAYER_APP")
    parser.add_argument("--json-out", metavar="PATH", help="write a credential-free validation receipt")
    parser.add_argument(
        "--require-installable",
        action="store_true",
        help="require app build metadata and reject diagnostic/incomplete receipts",
    )
    args = parser.parse_args(argv)

    try:
        if args.source:
            runtime_root = _absolute(args.source, "RuntimeBridge source")
            report = validate_runtime(runtime_root, mode="source")
        else:
            app = _absolute(args.app, "app")
            runtime_root = app / "Contents/Resources/RuntimeBridge"
            report = validate_runtime(
                runtime_root,
                mode="app",
                app=app,
                require_installable=args.require_installable,
            )
    except RuntimeBridgeValidationError as error:
        report = {
            "schema": SCHEMA,
            "status": "failed",
            "installable": False,
            "mode": "source" if args.source else "app",
            "errors": [str(error)],
        }

    if args.json_out:
        _write_report(_absolute(args.json_out, "JSON receipt"), report)
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0 if report.get("installable") is True else 1


if __name__ == "__main__":
    raise SystemExit(main())
