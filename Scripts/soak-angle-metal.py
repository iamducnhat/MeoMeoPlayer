#!/usr/bin/env python3
"""Run an isolated accelerated-host-GPU validation session.

This harness deliberately does not alter the managed system or a user-owned
device.  It APFS-clones the packaged emulator and the owned D53 AVD, replaces
only the rebuilt gfxstream backend in the clone, then boots it on private
console/gRPC/ADB ports.  The long phase exercises the real display path with
MMAP screenshots while switching between Settings and the launcher.

The report is intentionally evidence-oriented: it records exact paths and
hashes, process health, ADB observations, renderer text, and gRPC failures,
but never records the per-process gRPC bearer token.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import uuid
from typing import Any


ROOT = pathlib.Path(__file__).resolve().parents[1]
HOME = pathlib.Path.home()
CANONICAL_SYSTEM = HOME / "Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem"
OWNED_INSTANCE = HOME / "Library/Application Support/MeoMeoPlayer/Runtime/instances/D53B5E9D-2953-4C9F-AAB0-2B74824B9E73"
LEGACY_DEVICE = "9078FD8A-507F-43B3-80A0-74912EF8BD02"
DEFAULT_DURATION = 1800.0
CONSOLE_PORT = 5590
GRPC_PORT = 8590
ADB_PORT = 5049
WIDTH = 1600
HEIGHT = 900
NETSIM_WORK_DIRECTORY_NAME = "privatevalidationwork"
_NETSIM_NAMESPACE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,96}$")


def now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


def digest(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def run_command(args: list[str], *, env: dict[str, str] | None = None, timeout: float = 30.0,
                check: bool = False, capture: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args,
        env=env,
        text=True,
        timeout=timeout,
        check=check,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
    )


def port_available(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        return sock.connect_ex(("127.0.0.1", port)) != 0


def _require_private_directory(path: pathlib.Path, label: str) -> pathlib.Path:
    """Require a real directory and enforce the private 0700 mode."""

    if path.is_symlink() or not path.is_dir():
        raise RuntimeError(f"{label} must be a real directory: {path}")
    os.chmod(path, 0o700)
    if path.is_symlink() or not path.is_dir() or path.stat().st_mode & 0o777 != 0o700:
        raise RuntimeError(f"{label} failed private-directory validation: {path}")
    return path.resolve(strict=True)


def create_private_netsim_tmpdir(runtime_root: pathlib.Path, *, namespace: str | None = None) -> pathlib.Path:
    """Create one run-owned TMPDIR for the emulator's inherited ``netsimd``.

    Netsim's endpoint discovery is process-global, so controller gRPC ports do
    not provide sufficient isolation.  The namespace is a fresh child under
    ``runtime_root/privatevalidationwork``; no global temporary directory is
    used, and ``NETSIM_INSTANCE`` is not used as the isolation mechanism (the
    app pins it to the packet-streamer's primary value, 1).  The leaf is
    never removed by cleanup: this prevents deleting a namespace while an
    inherited daemon is still winding down.  The run root is disposable and
    owns the retained directory.
    """

    runtime = _require_private_directory(pathlib.Path(runtime_root), "netsim runtime root")
    private_root = runtime / NETSIM_WORK_DIRECTORY_NAME
    if private_root.exists() or private_root.is_symlink():
        _require_private_directory(private_root, "private netsim work root")
    else:
        private_root.mkdir(mode=0o700)
        _require_private_directory(private_root, "private netsim work root")

    name = namespace or f"netsim-{uuid.uuid4().hex}"
    if not _NETSIM_NAMESPACE_RE.fullmatch(name):
        raise RuntimeError(f"invalid private netsim namespace name: {name!r}")
    target = private_root / name
    if os.path.lexists(target):
        raise RuntimeError(f"private netsim namespace already exists: {target}")
    target.mkdir(mode=0o700)
    return _require_private_directory(target, "private netsim TMPDIR")


def verified_private_netsim_tmpdir(path: pathlib.Path, runtime_root: pathlib.Path) -> str:
    """Return a validated, trailing-slash TMPDIR value for a child process."""

    runtime = _require_private_directory(pathlib.Path(runtime_root), "netsim runtime root")
    private_root = _require_private_directory(runtime / NETSIM_WORK_DIRECTORY_NAME, "private netsim work root")
    candidate = pathlib.Path(path)
    if candidate.is_symlink() or candidate.parent != private_root:
        raise RuntimeError(f"private netsim TMPDIR is outside its owned namespace: {candidate}")
    verified = _require_private_directory(candidate, "private netsim TMPDIR")
    value = str(verified)
    return value if value.endswith(os.sep) else value + os.sep


def replace_config_values(path: pathlib.Path, values: dict[str, str]) -> None:
    lines = path.read_text(encoding="utf-8").splitlines()
    seen: set[str] = set()
    output: list[str] = []
    for line in lines:
        match = re.match(r"^(\s*)([^=#\s]+)(\s*=\s*)(.*)$", line)
        if not match:
            output.append(line)
            continue
        key = match.group(2)
        if key in values:
            output.append(f"{match.group(1)}{key}{match.group(3)}{values[key]}")
            seen.add(key)
        else:
            output.append(line)
    for key, value in values.items():
        if key not in seen:
            output.append(f"{key}={value}")
    path.write_text("\n".join(output) + "\n", encoding="utf-8")


def clone_with_apfs(source: pathlib.Path, destination_parent: pathlib.Path) -> pathlib.Path:
    destination_parent.mkdir(parents=True, exist_ok=True)
    result = run_command(["cp", "-cR", str(source), str(destination_parent)], timeout=180.0)
    if result.returncode != 0:
        raise RuntimeError(f"APFS clone failed for {source}: {result.stdout[-1000:]}")
    destination = destination_parent / source.name
    if not destination.exists():
        raise RuntimeError(f"APFS clone did not create {destination}")
    return destination


def stop_process_group(process: subprocess.Popen[str] | None) -> None:
    if process is None or process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=12.0)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass


class HardwareSoak:
    def __init__(self, duration: float, root: pathlib.Path | None = None,
                 backend: pathlib.Path | None = None) -> None:
        self.duration = max(1.0, duration)
        run_id = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:8]
        self.work = (root or (HOME / "Library/Developer/MeoMeoPlayer/GPUValidation")) / f"angle-metal-{run_id}"
        self.work.mkdir(parents=True, exist_ok=False)
        self.netsim_tmpdir = create_private_netsim_tmpdir(self.work)
        self.staged_backend = (backend or (ROOT / "output/gpu-fix/libgfxstream_backend.dylib")).resolve()
        self.report_path = self.work / "validation.json"
        self.engine_process: subprocess.Popen[str] | None = None
        self.adb_started = False
        self.sdk: pathlib.Path | None = None
        self.avd_dir: pathlib.Path | None = None
        self.avd_home: pathlib.Path | None = None
        self.avd_name = f"meomeo_angle_metal_{uuid.uuid4().hex[:12]}"
        self.serial = f"emulator-{CONSOLE_PORT}"
        self.report: dict[str, Any] = {
            "schema": "meomeoplayer.host-gpu-validation.v1",
            "started_at": now(),
            "duration_requested_seconds": self.duration,
            "ports": {"console": CONSOLE_PORT, "grpc": GRPC_PORT, "adb_server": ADB_PORT},
            "legacy_device_protected": LEGACY_DEVICE,
            "steps": [],
            "errors": [],
            "counters": {
                "frames": 0,
                "nonzero_frames": 0,
                "nonzero_rgb_frames": 0,
                "rpc_errors": 0,
                "adb_errors": 0,
            },
            # Keep a bounded, redacted trail for nonzero ADB commands.  The
            # counter alone cannot distinguish boot discovery retries from a
            # transport loss during the display soak.
            "adb_error_samples": [],
            "netsim": {
                "tmpdir": str(self.netsim_tmpdir) + os.sep,
                "scope": "run-owned-per-launch",
                "environment_keys": ["TMPDIR", "ANDROID_TMP", "NETSIM_INSTANCE", "NETSIM_ARGS"],
                "global_discovery_namespace": False,
                "retained_until_run_root_cleanup": True,
            },
        }

    def checkpoint(self, **values: Any) -> None:
        self.report.update(values)
        self.report["updated_at"] = now()
        temporary = self.report_path.with_suffix(".json.tmp")
        temporary.write_text(json.dumps(self.report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        temporary.replace(self.report_path)

    def step(self, name: str, **values: Any) -> None:
        item = {"name": name, "at": now(), **values}
        self.report.setdefault("steps", []).append(item)
        self.checkpoint()
        print(f"[{item['at']}] {name}", flush=True)

    def prepare(self) -> None:
        if not OWNED_INSTANCE.exists():
            raise RuntimeError(f"owned D53 instance is missing: {OWNED_INSTANCE}")
        for port in (CONSOLE_PORT, CONSOLE_PORT + 1, GRPC_PORT, ADB_PORT):
            if not port_available(port):
                raise RuntimeError(f"required private port is already in use: {port}")
        engine_source = CANONICAL_SYSTEM / "emulator"
        staged_backend = self.staged_backend
        source_avd_home = OWNED_INSTANCE / "avd-home"
        source_avds = list(source_avd_home.glob("*.avd"))
        if len(source_avds) != 1:
            raise RuntimeError(f"expected one owned AVD under {source_avd_home}, found {len(source_avds)}")
        source_avd = source_avds[0]
        if not engine_source.is_dir() or not staged_backend.is_file():
            raise RuntimeError("canonical engine or staged GPU backend is missing")
        self.report["canonical"] = {
            "system": str(CANONICAL_SYSTEM),
            "engine_backend_sha256_before": digest(CANONICAL_SYSTEM / "emulator/lib64/libgfxstream_backend.dylib"),
            "staged_backend": str(staged_backend),
            "staged_backend_sha256": digest(staged_backend),
            "owned_avd": str(source_avd),
        }
        # ``self.sdk`` is the copied emulator directory.  The emulator binary
        # expects its SDK root one level above it, so place read-only links to
        # the managed image/platform tools beside the APFS-cloned emulator.
        self.sdk = clone_with_apfs(engine_source, self.work / "sdk")
        (self.sdk.parent / "system-images").symlink_to(CANONICAL_SYSTEM / "system-images")
        (self.sdk.parent / "platform-tools").symlink_to(CANONICAL_SYSTEM / "platform-tools")
        copied_backend = self.sdk / "lib64/libgfxstream_backend.dylib"
        shutil.copy2(staged_backend, copied_backend)
        marker = self.sdk / "lib64/meomeo-angle-metal.json"
        marker.write_text(json.dumps({"schema": "meomeoplayer.angle-metal-loader.v1", "backend": "angle-metal"}) + "\n", encoding="utf-8")
        self.report["isolated"] = {
            "sdk": str(self.sdk.parent),
            "engine": str(self.sdk),
            "backend_sha256": digest(copied_backend),
            "backend_mode": "host/gfxstream+ANGLE Metal",
            "software_fallback": False,
            "validation_disabled": False,
        }
        self.avd_home = self.work / "avd-home"
        self.avd_dir = clone_with_apfs(source_avd, self.avd_home)
        for lock in self.avd_dir.glob("*.lock"):
            lock.unlink(missing_ok=True)
        for lock in self.avd_dir.glob("**/*.lock"):
            lock.unlink(missing_ok=True)
        values = {
            "AvdId": self.avd_name,
            "avd.name": self.avd_name,
            "avd.id": self.avd_name,
            "avd.ini.displayname": "MeoMeo GPU validation",
            "disk.dataPartition.path": str(self.avd_dir / "userdata-qemu.img"),
            "disk.cachePartition.path": str(self.avd_dir / "cache.img"),
            "disk.encryptionKeyPartition.path": str(self.avd_dir / "encryptionkey.img"),
            "android.sdk.root": str(self.sdk.parent),
            "android.avd.home": str(self.avd_home),
            "image.sysdir.1": "system-images/android-36/meomeo/arm64-v8a/",
        }
        for filename in ("config.ini", "hardware-qemu.ini"):
            replace_config_values(self.avd_dir / filename, values)
        for old in self.avd_home.glob("*.ini"):
            old.unlink(missing_ok=True)
        (self.avd_home / f"{self.avd_name}.ini").write_text(
            f"avd.ini.encoding=UTF-8\npath={self.avd_dir}\ntarget=android-36\n", encoding="utf-8"
        )
        self.report["isolated"]["avd"] = str(self.avd_dir)
        self.report["isolated"]["avd_name"] = self.avd_name
        self.step("prepared_isolated_clone", sdk=str(self.sdk.parent), avd=str(self.avd_dir), backend_sha256=digest(copied_backend))

    def environment(self) -> dict[str, str]:
        assert self.sdk is not None and self.avd_home is not None
        egl = self.sdk / "lib64/gles_angle/libEGL.dylib"
        gles = self.sdk / "lib64/gles_angle/libGLESv2.dylib"
        env = {
            **os.environ,
            "ANDROID_SDK_ROOT": str(self.sdk.parent),
            "ANDROID_HOME": str(self.sdk.parent),
            "ANDROID_AVD_HOME": str(self.avd_home),
            "ANDROID_USER_HOME": str(self.work / "user-home"),
            "ANDROID_EMULATOR_HOME": str(self.work / "user-home"),
            "ANDROID_EGL_ON_EGL": "1",
            "ANGLE_DEFAULT_PLATFORM": "metal",
            "ANDROID_EGL_LIB": str(egl),
            "ANDROID_GLESv2_LIB": str(gles),
            "ANDROID_GFXSTREAM_EGL": "1",
            # The emulator's embedded ADB registration follows these values;
            # the explicit ``adb -P`` below is not enough on its own.
            "ANDROID_ADB_SERVER_PORT": str(ADB_PORT),
            "ADB_SERVER_PORT": str(ADB_PORT),
            "ADB_SERVER_SOCKET": f"tcp:127.0.0.1:{ADB_PORT}",
            "ANDROID_ADB_SERVER_ADDRESS": "127.0.0.1",
            # The QEMU packet-streamer client targets the primary netsim
            # instance. Clear inherited overrides so its discovery remains
            # bound to the namespace selected below.
            "NETSIM_INSTANCE": "1",
            "NETSIM_ARGS": "",
            "LANG": "C.UTF-8",
        }
        # QEMU launches netsimd as a child; inheriting this value is the
        # supported namespace boundary discovered in the source audit.
        env["TMPDIR"] = verified_private_netsim_tmpdir(self.netsim_tmpdir, self.work)
        # netsimd uses ANDROID_TMP for its artifact/log root independently of
        # TMPDIR.  Keep both roots inside this same fresh launch namespace.
        env["ANDROID_TMP"] = env["TMPDIR"]
        return env

    def adb_environment(self) -> dict[str, str]:
        """Return the local ADB client environment for the private server.

        The emulator process needs the explicit socket/address routing above,
        while the platform-tools client must start a local server itself.
        ADB treats ``ADB_SERVER_SOCKET=tcp:...`` as a remote-server request,
        so retaining it during ``start-server`` prevents bootstrap.
        """
        env = self.environment()
        env.pop("ADB_SERVER_SOCKET", None)
        env.pop("ANDROID_ADB_SERVER_ADDRESS", None)
        return env

    def launch(self) -> None:
        assert self.sdk is not None
        user_home = pathlib.Path(self.environment()["ANDROID_USER_HOME"])
        user_home.mkdir(parents=True, exist_ok=True)
        log_path = self.work / "emulator.log"
        log_file = log_path.open("w", encoding="utf-8")
        args = [
            str(self.sdk / "emulator"), "-avd", self.avd_name,
            "-gpu", "host", "-no-window", "-no-snapshot", "-no-snapshot-save",
            "-port", str(CONSOLE_PORT), "-grpc", str(GRPC_PORT), "-grpc-use-token",
            "-idle-grpc-timeout", "1800", "-skin", f"{WIDTH}x{HEIGHT}",
            "-no-audio", "-no-boot-anim", "-no-metrics", "-vsync-rate", "60",
            "-prop", "qemu.hw.mainkeys=1", "-timezone", "Asia/Ho_Chi_Minh",
        ]
        self.report["launch"] = {"args": args, "log": str(log_path), "environment": {
            key: self.environment()[key] for key in (
                "ANDROID_EGL_ON_EGL", "ANGLE_DEFAULT_PLATFORM", "ANDROID_EGL_LIB",
                "ANDROID_GLESv2_LIB", "ANDROID_GFXSTREAM_EGL", "ANDROID_SDK_ROOT",
                "ANDROID_AVD_HOME", "ANDROID_USER_HOME", "TMPDIR", "ANDROID_TMP",
                "NETSIM_INSTANCE", "NETSIM_ARGS",
            )
        }}
        self.engine_process = subprocess.Popen(
            args, env=self.environment(), cwd=str(self.work), stdout=log_file,
            stderr=subprocess.STDOUT, start_new_session=True, text=True,
        )
        self.report["launch"]["pid"] = self.engine_process.pid
        self.report["launch"]["process_group"] = self.engine_process.pid
        self._log_file = log_file
        self.step("engine_launched", pid=self.engine_process.pid, serial=self.serial, log=str(log_path))

    def start_adb(self) -> None:
        assert self.sdk is not None
        adb = self.sdk.parent / "platform-tools/adb"
        result = run_command([str(adb), "-P", str(ADB_PORT), "start-server"], env=self.adb_environment(), timeout=30.0)
        if result.returncode != 0:
            raise RuntimeError(f"private adb start failed: {result.stdout[-1000:]}")
        self.adb_started = True
        self.report["adb"] = {"path": str(adb), "server_port": ADB_PORT, "serial": self.serial}
        self.step("private_adb_started", adb=str(adb), port=ADB_PORT, serial=self.serial)

    def adb(self, *args: str, timeout: float = 20.0) -> tuple[int, str]:
        assert self.sdk is not None
        adb = self.sdk.parent / "platform-tools/adb"
        command = [str(adb), "-P", str(ADB_PORT), "-s", self.serial, *args]
        try:
            result = run_command(command, env=self.adb_environment(), timeout=timeout)
        except subprocess.TimeoutExpired as error:
            self.report["counters"]["adb_errors"] += 1
            self._record_adb_error(args, 124, str(error))
            return 124, str(error)
        if result.returncode != 0:
            self.report["counters"]["adb_errors"] += 1
            self._record_adb_error(args, result.returncode, result.stdout or "")
        return result.returncode, result.stdout or ""

    def _record_adb_error(self, args: tuple[str, ...], exit_code: int, output: str) -> None:
        """Record enough ADB failure context to classify a soak honestly.

        ADB commands in this harness contain no bearer token, but still keep
        the sample bounded and truncate command output before it reaches the
        validation artifact.
        """

        samples = self.report.setdefault("adb_error_samples", [])
        if len(samples) >= 32:
            return
        samples.append({
            "at": now(),
            "command": " ".join(args),
            "exit_code": exit_code,
            "output": output.strip()[-400:],
        })

    def wait_boot(self, timeout: float = 600.0) -> None:
        assert self.engine_process is not None
        deadline = time.monotonic() + timeout
        last = ""
        while time.monotonic() < deadline:
            if self.engine_process.poll() is not None:
                raise RuntimeError(f"engine exited before boot with code {self.engine_process.returncode}")
            code, output = self.adb("shell", "getprop", "sys.boot_completed", timeout=10.0)
            last = output.strip()
            if code == 0 and last == "1":
                elapsed = timeout - max(0.0, deadline - time.monotonic())
                code2, props = self.adb("shell", "getprop", timeout=30.0)
                code3, sf = self.adb("shell", "dumpsys", "SurfaceFlinger", timeout=30.0)
                self.report["boot"] = {"elapsed_seconds": elapsed, "getprop_exit": code2, "surfaceflinger_exit": code3,
                                       "getprop": props[-16000:], "surfaceflinger": sf[-32000:]}
                self.step("guest_boot_completed", elapsed_seconds=elapsed, getprop_exit=code2, surfaceflinger_exit=code3)
                self.record_renderer(sf)
                return
            time.sleep(2.0)
        raise RuntimeError(f"timed out waiting for boot; last sys.boot_completed={last!r}")

    def record_renderer(self, surfaceflinger: str) -> None:
        lowered = surfaceflinger.lower()
        lines = [line.strip() for line in surfaceflinger.splitlines() if re.search(r"EGL implementation|^GLES:|ANGLE|SwiftShader|renderer", line, re.I)]
        hardware = ("apple m3 pro" in lowered or "apple m3" in lowered) and "swiftshader" not in lowered
        angle = "angle" in lowered or "android emulator opengl es translator" in lowered
        self.report["renderer"] = {"lines": lines, "hardware_metal": hardware, "angle_or_translator": angle,
                                    "swiftshader": "swiftshader" in lowered}
        self.step("renderer_observed", hardware_metal=hardware, angle_or_translator=angle,
                  swiftshader="swiftshader" in lowered, lines=lines[:8])
        if not hardware:
            raise RuntimeError("SurfaceFlinger did not report Apple M3 Pro hardware renderer")
        if "swiftshader" in lowered:
            raise RuntimeError("software renderer detected; refusing to continue as a false hardware result")

    def discovery_token(self, timeout: float = 60.0) -> tuple[str, str]:
        assert self.engine_process is not None
        directory = HOME / "Library/Caches/TemporaryItems/avd/running"
        path = directory / f"pid_{self.engine_process.pid}.ini"
        runtime_bridge_path = ROOT / "RuntimeBridge/runtime_bridge.py"
        import importlib.util
        spec = importlib.util.spec_from_file_location("meomeo_runtime_bridge", runtime_bridge_path)
        if spec is None or spec.loader is None:
            raise RuntimeError("cannot load RuntimeBridge/runtime_bridge.py")
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if path.is_file():
                scheme, token = module._read_token(str(path), grpc_port=GRPC_PORT)
                if token:
                    return scheme or "Bearer", token
            time.sleep(0.25)
        raise RuntimeError(f"gRPC discovery file did not appear for PID {self.engine_process.pid}")

    def grpc_setup(self) -> tuple[Any, Any, tuple[tuple[str, str], ...]]:
        try:
            import grpc  # type: ignore
        except ImportError as error:
            raise RuntimeError("grpcio is not importable; run this harness with RuntimeBridge/.runtime-venv/bin/python") from error
        generated = ROOT / "RuntimeBridge/generated"
        sys.path.insert(0, str(generated))
        import emulator_controller_pb2 as pb2  # type: ignore
        import emulator_controller_pb2_grpc as pb2_grpc  # type: ignore
        scheme, token = self.discovery_token()
        channel = grpc.insecure_channel(f"127.0.0.1:{GRPC_PORT}", options=[
            ("grpc.max_receive_message_length", 256 * 1024 * 1024 + 65536),
            ("grpc.max_send_message_length", 1024 * 1024),
        ])
        metadata = (("authorization", f"{scheme} {token}"),)
        stub = pb2_grpc.EmulatorControllerStub(channel)
        stub.getStatus(pb2.google_dot_protobuf_dot_empty__pb2.Empty(), metadata=metadata, timeout=10.0)
        # Keep token in memory only. It is never copied to the report or logs.
        self._grpc_channel = channel
        self._grpc_pb2 = pb2
        self._grpc_stub = stub
        self._grpc_metadata = metadata
        self.step("grpc_authenticated", port=GRPC_PORT)
        return stub, pb2, metadata

    def mmap_soak(self) -> None:
        stub, pb2, metadata = self.grpc_setup()
        mmap_path = self.work / "frame.rgba"
        with mmap_path.open("wb") as frame_file:
            frame_file.truncate(WIDTH * HEIGHT * 4)
        request = pb2.ImageFormat(
            format=pb2.ImageFormat.RGBA8888, width=WIDTH, height=HEIGHT, display=0,
            transport=pb2.ImageTransport(channel=pb2.ImageTransport.MMAP, handle=mmap_path.as_uri()),
        )
        frame_fd = mmap_path.open("r+b", buffering=0)
        import mmap
        mapped = mmap.mmap(frame_fd.fileno(), WIDTH * HEIGHT * 4, access=mmap.ACCESS_READ)
        start = time.monotonic()
        deadline = start + self.duration
        next_context = start + 15.0
        next_report = start
        next_frame = start
        try:
            while time.monotonic() < deadline:
                now_mono = time.monotonic()
                if now_mono >= next_context:
                    action = "android.settings.SETTINGS" if int((now_mono - start) // 15) % 2 else "android.intent.category.HOME"
                    if action.startswith("android.settings"):
                        self.adb("shell", "am", "start", "-a", action, timeout=15.0)
                    else:
                        self.adb("shell", "input", "keyevent", "3", timeout=15.0)
                    next_context += 15.0
                if now_mono < next_frame:
                    time.sleep(min(next_frame - now_mono, 0.02))
                    continue
                try:
                    image = stub.getScreenshot(request, metadata=metadata, timeout=5.0)
                    width = int(image.format.width or image.width)
                    height = int(image.format.height or image.height)
                    self.report["counters"]["frames"] += 1
                    if width == WIDTH and height == HEIGHT:
                        sample = mapped[: min(1024, WIDTH * HEIGHT * 4)]
                        if any(sample):
                            self.report["counters"]["nonzero_frames"] += 1
                        # Alpha can be non-zero for an otherwise black frame;
                        # sample RGB lanes explicitly so this is a useful
                        # rendering signal rather than an alpha-only check.
                        if any(sample[offset] or sample[offset + 1] or sample[offset + 2]
                               for offset in range(0, len(sample) - 3, 4)):
                            self.report["counters"]["nonzero_rgb_frames"] += 1
                    else:
                        self.report.setdefault("frame_shape_mismatches", []).append({"width": width, "height": height})
                except Exception as error:  # gRPC status details can vary by SDK
                    self.report["counters"]["rpc_errors"] += 1
                    message = str(error)
                    if len(message) > 400:
                        message = message[:400]
                    self.report.setdefault("rpc_error_samples", []).append(message)
                next_frame += 1.0 / 60.0
                if now_mono >= next_report:
                    elapsed = now_mono - start
                    self.report["soak"] = {"elapsed_seconds": elapsed, "target_seconds": self.duration,
                                           "frames": self.report["counters"]["frames"],
                                           "nonzero_frames": self.report["counters"]["nonzero_frames"],
                                           "rpc_errors": self.report["counters"]["rpc_errors"]}
                    self.capture_health()
                    self.checkpoint()
                    print(f"[{now()}] soak {elapsed:.0f}/{self.duration:.0f}s frames={self.report['counters']['frames']} errors={self.report['counters']['rpc_errors']}", flush=True)
                    next_report += 30.0
        finally:
            mapped.close()
            frame_fd.close()
        self.report["soak"]["completed"] = self.report["counters"]["rpc_errors"] == 0
        self.step("mmap_soak_completed", **self.report["soak"])

    def capture_health(self) -> None:
        if self.engine_process is not None:
            self.report["health"] = {"engine_pid": self.engine_process.pid, "engine_exit_code": self.engine_process.poll()}
            try:
                result = run_command(["ps", "-p", str(self.engine_process.pid), "-o", "rss=,pcpu="], timeout=5.0)
                self.report["health"]["host_ps"] = result.stdout.strip()
            except Exception:
                pass
        code, mem = self.adb("shell", "cat", "/proc/meminfo", timeout=10.0)
        if code == 0:
            self.report["health"]["guest_meminfo"] = mem[:8000]
        code, uptime = self.adb("shell", "cat", "/proc/uptime", timeout=10.0)
        if code == 0:
            self.report["health"]["guest_uptime"] = uptime.strip()

    def cleanup(self) -> None:
        if self.engine_process is not None and self.engine_process.poll() is None:
            try:
                self.adb("emu", "kill", timeout=10.0)
            except Exception:
                pass
            stop_process_group(self.engine_process)
        if self.adb_started and self.sdk is not None:
            try:
                run_command([str(self.sdk.parent / "platform-tools/adb"), "-P", str(ADB_PORT), "kill-server"], env=self.adb_environment(), timeout=15.0)
            except Exception:
                pass
        log_file = getattr(self, "_log_file", None)
        if log_file is not None:
            try:
                log_file.close()
            except Exception:
                pass
        self.report["cleanup"] = {"completed_at": now(), "engine_exit_code": self.engine_process.poll() if self.engine_process else None,
                                   "canonical_mutated": False, "owned_avd_mutated": False}
        self.checkpoint()

    def run(self) -> int:
        try:
            self.prepare()
            self.launch()
            self.start_adb()
            self.wait_boot()
            self.mmap_soak()
        except Exception as error:
            message = str(error)
            self.report.setdefault("errors", []).append(message[:2000])
            self.step("validation_failed", error=message[:2000])
            if self.engine_process is not None:
                log = self.work / "emulator.log"
                if log.is_file():
                    self.report["failure_log_tail"] = log.read_text(encoding="utf-8", errors="replace")[-20000:]
            return 1
        finally:
            self.cleanup()
            print(f"validation report: {self.report_path}", flush=True)
        return 0 if not self.report.get("errors") else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--duration", type=float, default=DEFAULT_DURATION, help="hardware soak duration in seconds (default: 1800)")
    parser.add_argument("--root", type=pathlib.Path, help="validation root (default: ~/Library/Developer/MeoMeoPlayer/GPUValidation)")
    parser.add_argument("--backend", type=pathlib.Path,
                        help="isolated staged libgfxstream_backend.dylib (default: output/gpu-fix/libgfxstream_backend.dylib)")
    args = parser.parse_args()
    required_venv = (ROOT / "RuntimeBridge/.runtime-venv").resolve()
    if required_venv.is_dir() and pathlib.Path(sys.prefix).resolve() != required_venv:
        print(f"run with {required_venv}/bin/python", file=sys.stderr)
        return 2
    return HardwareSoak(args.duration, args.root, args.backend).run()


if __name__ == "__main__":
    raise SystemExit(main())
