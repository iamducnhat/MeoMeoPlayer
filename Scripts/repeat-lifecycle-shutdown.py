#!/usr/bin/env python3
"""Run additional boot/frame/shutdown cycles on an existing disposable clone.

This deliberately reuses a previously validated APFS-cloned managed package
and its disposable AVD.  It does not copy the 4.4 GiB package again and never
touches the canonical system or the production D53 guest.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import mmap
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import time
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
HOME = Path.home()
CANONICAL_SYSTEM = HOME / "Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem"
VALIDATION_OUTPUT = ROOT / "output/gpu-fix/validation"


def load_soak_module():
    source = ROOT / "Scripts/soak-angle-metal.py"
    spec = importlib.util.spec_from_file_location("meomeo_repeat_soak", source)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load shared soak harness: {source}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


SOAK = load_soak_module()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def port_available(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        return sock.connect_ex(("127.0.0.1", port)) != 0


def run_command(args: list[str], *, env: dict[str, str], timeout: float = 20.0) -> tuple[int, str]:
    try:
        result = subprocess.run(args, env=env, text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        return 124, str(error)
    return result.returncode, result.stdout or ""


def ips_snapshot() -> set[str]:
    directory = HOME / "Library/Logs/DiagnosticReports"
    return {str(path) for path in directory.glob("*.ips")} if directory.is_dir() else set()


def graphics_log_summary(log_path: Path) -> dict[str, Any]:
    """Keep known emulator graphics diagnostics visible in lifecycle reports.

    These ColorBuffer messages have appeared in the validated ANGLE/Metal run
    without causing frame/RPC loss or a renderer fallback.  They remain
    diagnostics, so the report must retain them instead of treating the log as
    error-free.  Any other ERROR line is surfaced separately for review.
    """
    if not log_path.is_file():
        return {
            "log_available": False,
            "known_nonfatal_colorbuffer_errors": [],
            "known_nonfatal_colorbuffer_error_count": 0,
            "other_error_lines": [],
            "error_free": False,
            "does_not_change_renderer_verdict": False,
        }
    lines = [line.strip() for line in log_path.read_text(encoding="utf-8", errors="replace").splitlines()]
    known = [
        line for line in lines
        if "Failed to find ColorBuffer" in line or "Failed to bind to texture: invalid color buffer" in line
    ]
    error_lines = [line for line in lines if re.search(r"(?:^|\s)ERROR\s+\|", line, re.I)]
    other = [line for line in error_lines if line not in known]
    return {
        "log_available": True,
        "known_nonfatal_colorbuffer_errors": known,
        "known_nonfatal_colorbuffer_error_count": len(known),
        "other_error_lines": other,
        "error_free": not error_lines,
        "does_not_change_renderer_verdict": not other,
    }


def process_group_stop(process: subprocess.Popen[str] | None) -> None:
    if process is None or process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=15.0)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass


def prior_boot_pass(report: dict[str, Any]) -> bool:
    guest = report.get("guest_assertions", {})
    renderer = report.get("renderer", {})
    soak = report.get("soak", {})
    shutdown = report.get("shutdown", {})
    return (
        not report.get("errors")
        and guest.get("boot_completed") is True
        and guest.get("uid0") is True
        and guest.get("play_store_present") is True
        and renderer.get("hardware_metal") is True
        and renderer.get("angle_or_translator") is True
        and renderer.get("swiftshader") is False
        and soak.get("completed") is True
        and soak.get("three_context_cycles_pass") is True
        and shutdown.get("clean_exit_zero") is True
        and shutdown.get("no_new_ips") is True
    )


class LifecycleRunner:
    def __init__(self, package: Path, avd_home: Path, avd_name: str, work: Path,
                 duration: float, console: int, grpc_port: int, adb_port: int) -> None:
        self.package = package
        self.avd_home = avd_home
        self.avd_name = avd_name
        self.work = work
        self.duration = duration
        self.console = console
        self.grpc_port = grpc_port
        self.adb_port = adb_port
        self.serial = f"emulator-{console}"
        self.adb_path = package / "platform-tools/adb"
        self.engine_path = package / "emulator/emulator"
        self.engine: subprocess.Popen[str] | None = None
        self.log_file = None
        self.env: dict[str, str] = {}
        self.adb_env: dict[str, str] = {}
        self.context_actions: list[str] = []

    def prepare_environment(self) -> None:
        user_home = self.work / "user-home"
        user_home.mkdir(parents=True, exist_ok=True)
        self.env = {
            **os.environ,
            "ANDROID_SDK_ROOT": str(self.package),
            "ANDROID_HOME": str(self.package),
            "ANDROID_AVD_HOME": str(self.avd_home),
            "ANDROID_USER_HOME": str(user_home),
            "ANDROID_EMULATOR_HOME": str(user_home),
            "ANDROID_EGL_ON_EGL": "1",
            "ANGLE_DEFAULT_PLATFORM": "metal",
            "ANDROID_EGL_LIB": str(self.package / "emulator/lib64/gles_angle/libEGL.dylib"),
            "ANDROID_GLESv2_LIB": str(self.package / "emulator/lib64/gles_angle/libGLESv2.dylib"),
            "ANDROID_GFXSTREAM_EGL": "1",
            "ANDROID_ADB_SERVER_PORT": str(self.adb_port),
            "ADB_SERVER_PORT": str(self.adb_port),
            "ADB_SERVER_SOCKET": f"tcp:127.0.0.1:{self.adb_port}",
            "ANDROID_ADB_SERVER_ADDRESS": "127.0.0.1",
            "LANG": "C.UTF-8",
        }
        self.adb_env = dict(self.env)
        self.adb_env.pop("ADB_SERVER_SOCKET", None)
        self.adb_env.pop("ANDROID_ADB_SERVER_ADDRESS", None)

    def adb(self, *args: str, timeout: float = 15.0) -> tuple[int, str]:
        command = [str(self.adb_path), "-P", str(self.adb_port), "-s", self.serial, *args]
        code, output = run_command(command, env=self.adb_env, timeout=timeout)
        joined = " ".join(args)
        if "android.settings.SETTINGS" in joined:
            self.context_actions.append("settings")
        elif args[:3] == ("shell", "input", "keyevent") and args[-1:] == ("3",):
            self.context_actions.append("home")
        return code, output

    def launch(self) -> None:
        args = [
            str(self.engine_path), "-avd", self.avd_name,
            "-gpu", "host", "-no-window", "-no-snapshot", "-no-snapshot-save",
            "-port", str(self.console), "-grpc", str(self.grpc_port), "-grpc-use-token",
            "-idle-grpc-timeout", "300", "-skin", "1600x900", "-no-audio",
            "-no-boot-anim", "-no-metrics", "-vsync-rate", "60",
            "-prop", "qemu.hw.mainkeys=1", "-timezone", "Asia/Ho_Chi_Minh",
        ]
        log_path = self.work / "emulator.log"
        self.log_file = log_path.open("w", encoding="utf-8")
        self.engine = subprocess.Popen(args, env=self.env, cwd=str(self.work),
                                       stdout=self.log_file, stderr=subprocess.STDOUT,
                                       start_new_session=True, text=True)
        self.launch_args = args
        self.log_path = log_path

    def wait_boot_and_assert(self) -> dict[str, Any]:
        if self.engine is None:
            raise RuntimeError("engine was not launched")
        deadline = time.monotonic() + 300.0
        last = ""
        started = time.monotonic()
        while time.monotonic() < deadline:
            if self.engine.poll() is not None:
                raise RuntimeError(f"engine exited before boot: {self.engine.returncode}")
            code, output = self.adb("shell", "getprop", "sys.boot_completed", timeout=10.0)
            last = output.strip()
            if code == 0 and last == "1":
                break
            time.sleep(2.0)
        else:
            raise RuntimeError(f"timed out waiting for boot, last={last!r}")

        root_code, root_output = self.adb("root", timeout=25.0)
        identity = ""
        identity_code = 1
        identity_deadline = time.monotonic() + 30.0
        while time.monotonic() < identity_deadline:
            identity_code, identity = self.adb("shell", "id", timeout=10.0)
            if identity_code == 0 and "uid=0(root)" in identity:
                break
            time.sleep(1.0)
        store_code, store = self.adb("shell", "pm", "path", "com.android.vending", timeout=25.0)
        log = self.log_path.read_text(encoding="utf-8", errors="replace") if self.log_path.is_file() else ""
        lowered = log.lower()
        renderer_lines = [
            line.strip() for line in log.splitlines()
            if re.search(r"Apple M3|ANGLE|Graphics Adapter|Graphics API|SwiftShader|Metal", line, re.I)
            and "featurecontrol" not in line.lower()
        ]
        actual_swiftshader = any("swiftshader" in line.lower() for line in renderer_lines)
        renderer = {
            "hardware_metal": ("apple m3 pro" in lowered or "apple m3" in lowered) and not actual_swiftshader and "metal" in lowered,
            "angle_or_translator": "angle" in lowered or "android emulator opengl es translator" in lowered,
            "swiftshader": actual_swiftshader,
            "lines": renderer_lines,
        }
        guest = {
            "boot_completed": True,
            "boot_elapsed_seconds": time.monotonic() - started,
            "adb_root_exit": root_code,
            "adb_root_output": root_output.strip(),
            "uid0": identity_code == 0 and "uid=0(root)" in identity,
            "id": identity.strip(),
            "play_store_present": store_code == 0 and "package:/" in store and "com.android.vending" in store,
            "play_store_paths": store.strip(),
            "renderer": renderer,
        }
        if not guest["uid0"]:
            raise RuntimeError(f"root assertion failed: {identity.strip()!r}")
        if not guest["play_store_present"]:
            raise RuntimeError(f"Play Store assertion failed: {store.strip()!r}")
        if not renderer["hardware_metal"] or not renderer["angle_or_translator"] or renderer["swiftshader"]:
            raise RuntimeError("ANGLE Metal renderer assertion failed")
        return guest

    def discovery_token(self, timeout: float = 60.0) -> tuple[str, str]:
        assert self.engine is not None
        runtime_path = ROOT / "RuntimeBridge/runtime_bridge.py"
        spec = importlib.util.spec_from_file_location("meomeo_repeat_runtime_bridge", runtime_path)
        if spec is None or spec.loader is None:
            raise RuntimeError("cannot load RuntimeBridge token helper")
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        path = HOME / "Library/Caches/TemporaryItems/avd/running" / f"pid_{self.engine.pid}.ini"
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if path.is_file():
                scheme, token = module._read_token(str(path), grpc_port=self.grpc_port)
                if token:
                    return scheme or "Bearer", token
            time.sleep(0.25)
        raise RuntimeError(f"gRPC discovery file missing for pid {self.engine.pid}")

    def frame_soak(self) -> dict[str, Any]:
        try:
            import grpc  # type: ignore
        except ImportError as error:
            raise RuntimeError("grpcio is not importable in RuntimeBridge/.runtime-venv") from error
        generated = ROOT / "RuntimeBridge/generated"
        sys.path.insert(0, str(generated))
        import emulator_controller_pb2 as pb2  # type: ignore
        import emulator_controller_pb2_grpc as pb2_grpc  # type: ignore
        scheme, token = self.discovery_token()
        channel = grpc.insecure_channel(f"127.0.0.1:{self.grpc_port}", options=[
            ("grpc.max_receive_message_length", 256 * 1024 * 1024 + 65536),
            ("grpc.max_send_message_length", 1024 * 1024),
        ])
        metadata = (("authorization", f"{scheme} {token}"),)
        stub = pb2_grpc.EmulatorControllerStub(channel)
        stub.getStatus(pb2.google_dot_protobuf_dot_empty__pb2.Empty(), metadata=metadata, timeout=10.0)
        frame_path = self.work / "frame.rgba"
        frame_bytes = 1600 * 900 * 4
        with frame_path.open("wb") as output:
            output.truncate(frame_bytes)
        fd = frame_path.open("r+b", buffering=0)
        mapped = mmap.mmap(fd.fileno(), frame_bytes, access=mmap.ACCESS_READ)
        request = pb2.ImageFormat(
            format=pb2.ImageFormat.RGBA8888, width=1600, height=900, display=0,
            transport=pb2.ImageTransport(channel=pb2.ImageTransport.MMAP, handle=frame_path.as_uri()),
        )
        started = time.monotonic()
        deadline = started + self.duration
        next_context = started + 10.0
        next_frame = started
        frames = 0
        rgb_frames = 0
        rpc_errors = 0
        digests: set[str] = set()
        try:
            while time.monotonic() < deadline:
                now = time.monotonic()
                if now >= next_context:
                    if len(self.context_actions) % 2 == 0:
                        self.adb("shell", "am", "start", "-a", "android.settings.SETTINGS", timeout=5.0)
                    else:
                        self.adb("shell", "input", "keyevent", "3", timeout=5.0)
                    while next_context <= now:
                        next_context += 10.0
                if now < next_frame:
                    time.sleep(min(next_frame - now, 0.01))
                    continue
                try:
                    image = stub.getScreenshot(request, metadata=metadata, timeout=5.0)
                    if int(image.format.width or image.width) == 1600 and int(image.format.height or image.height) == 900:
                        frames += 1
                        sample = bytes(mapped[:65536])
                        if any(sample[offset] or sample[offset + 1] or sample[offset + 2] for offset in range(0, len(sample) - 3, 4)):
                            rgb_frames += 1
                        if frames % 30 == 0:
                            digests.add(hashlib.sha256(sample).hexdigest())
                except Exception:
                    rpc_errors += 1
                next_frame += 1.0 / 60.0
                if next_frame < time.monotonic() - 0.25:
                    next_frame = time.monotonic() + 1.0 / 60.0
        finally:
            mapped.close()
            fd.close()
            channel.close()
        elapsed = time.monotonic() - started
        result = {
            "elapsed_seconds": elapsed,
            "target_seconds": self.duration,
            "frames": frames,
            "rgb_frames": rgb_frames,
            "rpc_errors": rpc_errors,
            "measured_fps": frames / elapsed if elapsed else 0.0,
            "sample_digest_count": len(digests),
            "context_actions": list(self.context_actions),
            "completed": elapsed >= self.duration - 1.0 and frames > 0 and rgb_frames == frames and rpc_errors == 0,
        }
        if not result["completed"]:
            raise RuntimeError(f"frame soak did not complete: {result}")
        return result

    def shutdown(self) -> dict[str, Any]:
        if self.engine is None:
            return {"engine_exit_code": None, "clean_exit_zero": False}
        kill_code, kill_output = self.adb("emu", "kill", timeout=15.0)
        try:
            self.engine.wait(timeout=30.0)
        except subprocess.TimeoutExpired:
            process_group_stop(self.engine)
        exit_code = self.engine.poll()
        if self.log_file is not None:
            self.log_file.close()
            self.log_file = None
        run_command([str(self.adb_path), "-P", str(self.adb_port), "kill-server"], env=self.adb_env, timeout=15.0)
        return {
            "adb_emu_kill_exit": kill_code,
            "adb_emu_kill_output": kill_output.strip(),
            "engine_exit_code": exit_code,
            "clean_exit_zero": exit_code == 0,
        }

    def run(self) -> dict[str, Any]:
        if not all(path.exists() for path in (self.package, self.avd_home, self.engine_path, self.adb_path)):
            raise RuntimeError("reused package/AVD path is missing")
        self.prepare_environment()
        before_ips = ips_snapshot()
        result: dict[str, Any] = {
            "ports": {"console": self.console, "grpc": self.grpc_port, "adb_server": self.adb_port},
            "avd_name": self.avd_name,
            "package": str(self.package),
            "environment": {key: self.env[key] for key in (
                "ANDROID_EGL_ON_EGL", "ANGLE_DEFAULT_PLATFORM", "ANDROID_EGL_LIB",
                "ANDROID_GLESv2_LIB", "ANDROID_GFXSTREAM_EGL", "ANDROID_SDK_ROOT",
                "ANDROID_AVD_HOME", "ANDROID_USER_HOME",
            )},
        }
        failure: str | None = None
        try:
            self.launch()
            result["pid"] = self.engine.pid if self.engine else None
            code, output = run_command([str(self.adb_path), "-P", str(self.adb_port), "start-server"], env=self.adb_env, timeout=30.0)
            if code != 0:
                raise RuntimeError(f"private ADB start failed: {output[-1000:]}")
            result["guest_assertions"] = self.wait_boot_and_assert()
            result["frames"] = self.frame_soak()
        except Exception as error:
            failure = str(error)
            result["error"] = failure
        finally:
            result["shutdown"] = self.shutdown()
            after_ips = ips_snapshot()
            result["shutdown"]["new_diagnostic_reports"] = sorted(after_ips - before_ips)
            result["shutdown"]["no_new_ips"] = not result["shutdown"]["new_diagnostic_reports"]
            result["log"] = str(self.log_path)
            result["graphics_log"] = graphics_log_summary(self.log_path)
            if failure is not None:
                result["passed"] = False
            else:
                result["passed"] = result.get("guest_assertions", {}).get("uid0") is True and result.get("guest_assertions", {}).get("play_store_present") is True and result.get("frames", {}).get("completed") is True and result["shutdown"].get("clean_exit_zero") is True and result["shutdown"].get("no_new_ips") is True
        return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prior-report", type=Path, required=True)
    parser.add_argument("--duration", type=float, default=45.0)
    parser.add_argument("--console-base", type=int, default=5580)
    parser.add_argument("--grpc-base", type=int, default=8680)
    parser.add_argument("--adb-base", type=int, default=5080)
    args = parser.parse_args()
    required_venv = (ROOT / "RuntimeBridge/.runtime-venv").resolve()
    if required_venv.is_dir() and Path(sys.prefix).resolve() != required_venv:
        print(f"run with {required_venv}/bin/python", file=sys.stderr)
        return 2
    prior_report = args.prior_report.resolve()
    prior = json.loads(prior_report.read_text(encoding="utf-8"))
    if not prior_boot_pass(prior):
        print("prior report does not meet the first lifecycle gate", file=sys.stderr)
        return 2
    package = Path(prior["managed_package"]["package"])
    avd = Path(prior["isolated"]["avd"])
    avd_home = avd.parent
    avd_name = prior["isolated"]["avd_name"]
    root = prior_report.parent.resolve() / f"lifecycle-aggregate-{time.strftime('%Y%m%d-%H%M%S')}"
    root.mkdir(parents=True, exist_ok=False)
    canonical_before = {
        "manifest": sha256(CANONICAL_SYSTEM / "system.json"),
        "qemu": sha256(CANONICAL_SYSTEM / "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"),
        "backend": sha256(CANONICAL_SYSTEM / "emulator/lib64/libgfxstream_backend.dylib"),
    }
    package_before = sha256(package / "system.json")
    cycles: list[dict[str, Any]] = []
    for index in range(2):
        console = args.console_base + index * 2
        grpc_port = args.grpc_base + index * 2
        adb_port = args.adb_base + index * 2
        ports = (console, console + 1, grpc_port, adb_port)
        if not all(port_available(port) for port in ports):
            raise RuntimeError(f"cycle {index + 2} private port is in use: {ports}")
        cycle_dir = root / f"cycle-{index + 2}"
        cycle_dir.mkdir()
        print(f"cycle {index + 2}: booting on console={console} grpc={grpc_port} adb={adb_port}", flush=True)
        cycle = LifecycleRunner(package, avd_home, avd_name, cycle_dir, args.duration, console, grpc_port, adb_port).run()
        cycles.append(cycle)
        print(f"cycle {index + 2}: passed={cycle.get('passed')} exit={cycle.get('shutdown', {}).get('engine_exit_code')}", flush=True)

    canonical_after = {
        "manifest": sha256(CANONICAL_SYSTEM / "system.json"),
        "qemu": sha256(CANONICAL_SYSTEM / "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"),
        "backend": sha256(CANONICAL_SYSTEM / "emulator/lib64/libgfxstream_backend.dylib"),
    }
    package_after = sha256(package / "system.json")
    aggregate = {
        "schema": "meomeoplayer.lifecycle-shutdown-regression.v1",
        "prior_lifecycle": {
            "report": str(prior_report),
            "pass": prior_boot_pass(prior),
            "boot_shutdown_count": 1,
        },
        "additional_cycles": cycles,
        "boot_shutdown_count": 1 + len(cycles),
        "three_lifecycle_cycles_pass": prior_boot_pass(prior) and len(cycles) == 2 and all(cycle.get("passed") for cycle in cycles),
        "reused_package_without_copy": True,
        "package": str(package),
        "package_manifest_sha256_before": package_before,
        "package_manifest_sha256_after": package_after,
        "package_unchanged_during_reuse": package_before == package_after,
        "canonical_before": canonical_before,
        "canonical_after": canonical_after,
        "canonical_unchanged": canonical_before == canonical_after,
        "graphics_log": {
            "additional_cycles": [cycle.get("graphics_log", {}) for cycle in cycles],
            "known_nonfatal_colorbuffer_error_count": sum(
                cycle.get("graphics_log", {}).get("known_nonfatal_colorbuffer_error_count", 0)
                for cycle in cycles
            ),
            "other_error_lines": [
                line
                for cycle in cycles
                for line in cycle.get("graphics_log", {}).get("other_error_lines", [])
            ],
            "error_free": all(cycle.get("graphics_log", {}).get("error_free") is True for cycle in cycles),
            "does_not_change_renderer_verdict": all(
                cycle.get("graphics_log", {}).get("does_not_change_renderer_verdict") is True
                for cycle in cycles
            ),
        },
        "output_root": str(root),
    }
    output = VALIDATION_OUTPUT / f"lifecycle-shutdown-aggregate-{root.name.removeprefix('lifecycle-aggregate-')}.json"
    output.write_text(json.dumps(aggregate, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"aggregate report: {output}", flush=True)
    return 0 if aggregate["three_lifecycle_cycles_pass"] and aggregate["canonical_unchanged"] and aggregate["package_unchanged_during_reuse"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
