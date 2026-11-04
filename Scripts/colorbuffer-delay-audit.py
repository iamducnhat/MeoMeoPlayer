#!/usr/bin/env python3
"""Audit the delayed ColorBuffer close path on one disposable GPU guest.

The managed package and AVD are reused from the validated native-shutdown
report.  The only runtime change is the documented AEMU feature override
``-feature -NoDelayCloseColorBuffer``.  This keeps the test isolated while
checking whether the override reaches the gfxstream FeatureSet, whether the
known ColorBuffer diagnostics change, and whether hardware ANGLE rendering and
clean shutdown remain intact.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import sys
import time
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
HOME = Path.home()
CANONICAL_SYSTEM = HOME / "Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem"
VALIDATION_OUTPUT = ROOT / "output/gpu-fix/validation"


def load_repeat_module():
    source = ROOT / "Scripts/repeat-lifecycle-shutdown.py"
    spec = importlib.util.spec_from_file_location("meomeo_colorbuffer_repeat", source)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load lifecycle runner: {source}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


REPEAT = load_repeat_module()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def atomic_write(path: Path, value: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{__import__('os').getpid()}.tmp")
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    temporary.replace(path)


class NoDelayDisabledRunner(REPEAT.LifecycleRunner):
    """Run one lifecycle with an explicit AEMU feature override."""

    def __init__(self, *args: Any, enable_no_delay: bool, disable_refcount_pipe: bool = False,
                 **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self.enable_no_delay = enable_no_delay
        self.disable_refcount_pipe = disable_refcount_pipe

    def launch(self) -> None:
        feature_values = [
            "NoDelayCloseColorBuffer" if self.enable_no_delay else "-NoDelayCloseColorBuffer",
        ]
        if self.disable_refcount_pipe:
            # NoDelay is only consulted by FrameBuffer when RefCountPipe is
            # disabled.  Include this as a separate opt-in so the normal
            # comparison remains a one-feature AEMU override.
            feature_values.append("-RefCountPipe")
        feature_value = ",".join(feature_values)
        args = [
            str(self.engine_path), "-avd", self.avd_name,
            "-gpu", "host", "-no-window", "-no-snapshot", "-no-snapshot-save",
            "-port", str(self.console), "-grpc", str(self.grpc_port), "-grpc-use-token",
            "-idle-grpc-timeout", "300", "-skin", "1600x900", "-no-audio",
            "-no-boot-anim", "-no-metrics", "-vsync-rate", "60",
            "-prop", "qemu.hw.mainkeys=1", "-timezone", "Asia/Ho_Chi_Minh",
            "-feature", feature_value,
            # Make the AEMU feature-control trace visible in this disposable
            # run; this does not change the selected renderer.
            "-verbose",
        ]
        log_path = self.work / "emulator.log"
        self.log_file = log_path.open("w", encoding="utf-8")
        self.engine = __import__("subprocess").Popen(
            args, env=self.env, cwd=str(self.work), stdout=self.log_file,
            stderr=__import__("subprocess").STDOUT, start_new_session=True, text=True,
        )
        self.launch_args = args
        self.log_path = log_path


def feature_log_evidence(log_path: Path, feature_name: str = "NoDelayCloseColorBuffer") -> dict[str, Any]:
    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines() if log_path.is_file() else []
    matches = [line.strip() for line in lines if feature_name in line]
    # The feature-control trace prints both the initial default and the
    # post-override value.  The default line is deliberately not evidence of
    # the effective renderer value: on the virtio path the renderer sets this
    # feature before AEMU applies the CLI override.  Only accept the explicit
    # override result or the gfxstream FeatureSet hand-off below.
    disabled_patterns = (
        rf"gfxstreamFeature:{re.escape(feature_name)}\s*=\s*0\b",
        rf"Feature\s+'{re.escape(feature_name)}'\s+\([^)]*\)\s+is\s+overridden\s+to\s+'disabled'",
    )
    enabled_patterns = (
        rf"gfxstreamFeature:{re.escape(feature_name)}\s*=\s*1\b",
        rf"Feature\s+'{re.escape(feature_name)}'\s+\([^)]*\)\s+is\s+overridden\s+to\s+'enabled'",
    )
    disabled = any(re.search(pattern, line, re.I) for pattern in disabled_patterns for line in matches)
    enabled = any(re.search(pattern, line, re.I) for pattern in enabled_patterns for line in matches)
    return {
        "log_available": log_path.is_file(),
        "matching_lines": matches,
        "resolved_disabled": disabled,
        "resolved_enabled": enabled,
        "resolution": "disabled" if disabled and not enabled else "enabled" if enabled and not disabled else "inconclusive",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prior-report", type=Path, required=True)
    parser.add_argument("--duration", type=float, default=60.0)
    parser.add_argument("--console", type=int, default=5580)
    parser.add_argument("--grpc", type=int, default=8680)
    parser.add_argument("--adb", type=int, default=5080)
    parser.add_argument("--feature-state", choices=("off", "on"), default="off")
    parser.add_argument(
        "--disable-refcount-pipe", action="store_true",
        help="also disable RefCountPipe to exercise FrameBuffer delayed-close logic",
    )
    args = parser.parse_args()
    required_venv = (ROOT / "RuntimeBridge/.runtime-venv").resolve()
    if required_venv.is_dir() and Path(sys.prefix).resolve() != required_venv:
        print(f"run with {required_venv}/bin/python", file=sys.stderr)
        return 2

    prior_report = args.prior_report.resolve()
    prior = json.loads(prior_report.read_text(encoding="utf-8"))
    if not REPEAT.prior_boot_pass(prior):
        print("prior report does not meet the first lifecycle gate", file=sys.stderr)
        return 2
    package = Path(prior["managed_package"]["package"])
    avd = Path(prior["isolated"]["avd"])
    avd_home = avd.parent
    avd_name = prior["isolated"]["avd_name"]
    for port in (args.console, args.console + 1, args.grpc, args.adb):
        if not REPEAT.port_available(port):
            raise RuntimeError(f"private port is in use: {port}")

    timestamp = time.strftime("%Y%m%d-%H%M%S")
    work = (VALIDATION_OUTPUT / f"colorbuffer-delay-audit-{timestamp}").resolve()
    work.mkdir(parents=True, exist_ok=False)
    canonical_paths = {
        "manifest": CANONICAL_SYSTEM / "system.json",
        "qemu": CANONICAL_SYSTEM / "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
        "backend": CANONICAL_SYSTEM / "emulator/lib64/libgfxstream_backend.dylib",
    }
    package_manifest = package / "system.json"
    before = {
        "canonical": {name: sha256(path) for name, path in canonical_paths.items()},
        "package_manifest": sha256(package_manifest),
    }
    runner = NoDelayDisabledRunner(
        package, avd_home, avd_name, work, args.duration, args.console, args.grpc, args.adb,
        enable_no_delay=args.feature_state == "on",
        disable_refcount_pipe=args.disable_refcount_pipe,
    )
    print(
        f"starting isolated NoDelayCloseColorBuffer-{args.feature_state} audit: console={args.console} "
        f"grpc={args.grpc} adb={args.adb} duration={args.duration:.0f}s",
        flush=True,
    )
    result = runner.run()
    after = {
        "canonical": {name: sha256(path) for name, path in canonical_paths.items()},
        "package_manifest": sha256(package_manifest),
    }
    log_path = Path(result["log"]).resolve()
    result["launch_args"] = runner.launch_args
    feature_spec = f"{'NoDelayCloseColorBuffer' if args.feature_state == 'on' else '-NoDelayCloseColorBuffer'}"
    if args.disable_refcount_pipe:
        feature_spec += ",-RefCountPipe"
    result["feature_override"] = {
        "requested": f"-feature {feature_spec}",
        "requested_state": args.feature_state,
        "refcount_pipe_disabled_requested": args.disable_refcount_pipe,
        "source": "AEMU feature-control CLI override",
        "evidence": feature_log_evidence(log_path),
        "refcount_pipe_evidence": feature_log_evidence(log_path, "RefCountPipe"),
    }
    result["graphics_log"] = {
        **result.get("graphics_log", {}),
        "comparison_baseline": str(prior_report),
    }
    report = {
        "schema": "meomeoplayer.colorbuffer-delay-audit.v1",
        "started_at": timestamp,
        "prior_report": str(prior_report),
        "package": str(package),
        "avd": str(avd),
        "requested_duration_seconds": args.duration,
        "before": before,
        "run": result,
        "after": after,
        "canonical_unchanged": before["canonical"] == after["canonical"],
        "package_unchanged": before["package_manifest"] == after["package_manifest"],
        "software_fallback": result.get("guest_assertions", {}).get("renderer", {}).get("swiftshader") is True,
        "hardware_metal_pass": result.get("guest_assertions", {}).get("renderer", {}).get("hardware_metal") is True
        and result.get("guest_assertions", {}).get("renderer", {}).get("swiftshader") is False,
        "conclusion": (
            f"feature override resolved {args.feature_state} and delayed-close audit passed"
            if result.get("feature_override", {}).get("evidence", {}).get("resolution") == args.feature_state
            and (not args.disable_refcount_pipe or result.get("feature_override", {}).get("refcount_pipe_evidence", {}).get("resolution") == "disabled")
            and result.get("passed") is True
            else "audit requires review"
        ),
    }
    output = VALIDATION_OUTPUT / f"colorbuffer-delay-audit-{timestamp}.json"
    atomic_write(output, report)
    print(f"audit report: {output}", flush=True)
    return 0 if result.get("passed") and report["canonical_unchanged"] and report["package_unchanged"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
