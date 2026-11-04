#!/usr/bin/env python3
"""Bounded, session-fenced Android PerformanceProbe workload runner.

The default invocation prints a plan and performs no ADB operation. A live run
requires --live. The runner targets only the owned probe package/activity,
never starts/stops/reconfigures the VM, and never contacts online services.

The Android worker receipt is schema_version 1 (android_perf_workload.v1):
status complete, matching run/mode/iterations/timing fields, a positive render
size, a positive mode-appropriate measured frame/draw count, and explicit
telemetry scope. GPU runs require exact RGBA8/no-MSAA color attributes and
record the observed depth attachment; an exact depth can be requested with
--gpu-depth-size when the workload contract needs it. FrameMetrics and host
display-bridge FPS remain observational; the runner never judges a performance
threshold. An optional --target-fps 30..240 request is passed only to GPU
workloads when supplied. Its additive Display mode and GLSurfaceView
onDrawFrame-entry telemetry is validated as callback/draw throughput, never as
SurfaceFlinger presentation, game FPS, or physical scanout. The optional
--target-fps-strategy selects the unchanged initial request or the bounded
reapply policy after the second GLSurfaceView draw callback and later
display-change events. Display-change reapply is coalesced and lifecycle
fenced; it is only sent when explicitly requested. These are request-lifecycle
diagnostics, not evidence of engine/game performance or physical scanout.
"""
from __future__ import annotations

import argparse
import dataclasses
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import tempfile
import time
from typing import Any, Mapping, Sequence
from urllib.parse import unquote, urlparse
import uuid

SCHEMA = "meomeoplayer.android-performance-workloads.v1"
PROBE_PACKAGE = "dev.meomeoplayer.performanceprobe"
PROBE_COMPONENT = PROBE_PACKAGE + "/.MainActivity"
PROBE_RESULT_AUTHORITY = PROBE_PACKAGE + ".results"
PROBE_CAPABILITY_URI = "content://" + PROBE_RESULT_AUTHORITY + "/capability"
PRIVATE_READER_ROOT = "root-exec-out"
PRIVATE_READER_RUN_AS = "run-as"
PRIVATE_READER_PROVIDER = "content-provider"
TARGET_FPS_STRATEGIES = ("initial", "reapply-after-first-swap")
DISPLAY_CHANGE_REAPPLY_BUDGET = 4
DEFAULT_SESSION = Path(os.path.expanduser(
    "~/Library/Application Support/MeoMeoPlayer/Runtime/instances/"
    "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73/runtime/session.json"
))
DEFAULT_OUTPUT = Path(os.path.expanduser(
    "~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/"
    "performance-workloads.json"
))
PRIVATE_ADB_PORT_MIN = 5038
UID_MIN = 10_000
UID_MAX = 2_147_483_647
MAX_APK_BYTES = 128 * 1024 * 1024
MAX_COMMAND_OUTPUT_BYTES = 16 * 1024 * 1024
MAX_RESULT_BYTES = 16 * 1024 * 1024
MAX_TRACE_BYTES = 512 * 1024 * 1024
POLL_INTERVAL = 0.5
POLL_GRACE = 30.0
PRIVATE_FILE_GRACE = 15.0
UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-"
    r"[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$"
)
RUN_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}$")
# Android package paths may contain base64-like `=` padding in split/install
# directory names (for example `~~...==`). Keep the path grammar absolute and
# shell-free while allowing that documented filesystem character.
REMOTE_PATH_RE = re.compile(r"^/[A-Za-z0-9_./@+~=-]+$")


class RunnerError(RuntimeError):
    pass


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds").replace(
        "+00:00", "Z"
    )


def clip(value: str, limit: int = 32_768) -> str:
    raw = value.encode("utf-8", errors="replace")
    if len(raw) <= limit:
        return value
    suffix = b"\n[output truncated]"
    return (raw[: max(0, limit - len(suffix))] + suffix).decode(
        "utf-8", errors="replace"
    )


def redact(value: str) -> str:
    value = str(value)
    value = re.sub(
        r"(?i)(authorization\s*[:=]\s*(?:bearer|basic)\s+)[^\s,;]+",
        r"\1<redacted>", value,
    )
    value = re.sub(r"(?i)(grpc\.token\s*[=:]\s*)[^\s\r\n]+", r"\1<redacted>", value)
    value = re.sub(
        r"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}",
        "<redacted>", value,
    )
    return clip(value)


def atomic_write(path: Path, payload: bytes, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        os.chmod(path.parent, 0o700)
    except OSError:
        pass
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        try:
            os.chmod(path, mode)
        except OSError:
            pass
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def write_json(path: Path, value: Mapping[str, Any]) -> None:
    atomic_write(path, (json.dumps(value, indent=2, ensure_ascii=False, sort_keys=True) + "\n").encode())


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as error:
        raise RunnerError(f"could not read file: {path}") from error
    return digest.hexdigest()


def decode_file_url(value: Any, label: str) -> Path:
    if not isinstance(value, str) or not value:
        raise RunnerError(f"session {label} is missing")
    parsed = urlparse(value)
    if parsed.scheme:
        if parsed.scheme != "file" or parsed.netloc not in ("", "localhost"):
            raise RunnerError(f"session {label} is not a local file URL")
        raw_path = unquote(parsed.path)
    else:
        raw_path = value
    path = Path(raw_path)
    if not path.is_absolute():
        raise RunnerError(f"session {label} is not absolute")
    try:
        return path.resolve(strict=True)
    except OSError as error:
        raise RunnerError(f"session {label} does not exist") from error


@dataclasses.dataclass(frozen=True)
class SessionIdentity:
    session_file: Path
    adb_path: Path
    sdk_root: Path | None
    adb_server_port: int
    adb_serial: str
    device_id: str
    session_id: str
    epoch: str
    process_id: int
    avd_name: str
    process_executable_path: Path | None

    def fingerprint(self) -> tuple[Any, ...]:
        return (
            str(self.session_file), str(self.adb_path), str(self.sdk_root) if self.sdk_root else None,
            self.adb_server_port,
            self.adb_serial, self.device_id, self.session_id, self.epoch,
            self.process_id, self.avd_name,
            str(self.process_executable_path) if self.process_executable_path else None,
        )

    def public_dict(self) -> dict[str, Any]:
        return {
            "session_file": str(self.session_file),
            "adb_path": str(self.adb_path),
            "sdk_root": str(self.sdk_root) if self.sdk_root else None,
            "adb_server_port": self.adb_server_port,
            "adb_serial": self.adb_serial,
            "device_id": self.device_id,
            "session_id": self.session_id,
            "epoch": self.epoch,
            "process_id": self.process_id,
            "avd_name": self.avd_name,
            "process_executable_path": (
                str(self.process_executable_path) if self.process_executable_path else None
            ),
        }


PLAYER_BUNDLE_NAME = "MeoMeo Android Device.app"
PLAYER_EXECUTABLE_NAME = "MeoMeoPlayer"


@dataclasses.dataclass(frozen=True)
class PlayerIdentity:
    """Host identity for one per-instance Android display process.

    The process path is deliberately derived from the selected D53 instance,
    rather than from a process name alone.  ``start_time`` distinguishes a
    replacement process that reused the same PID.  During the render window
    the runner compares the inexpensive identity fields without rereading the
    executable; the hash is captured before and after the run.
    """

    bundle_path: Path
    executable_path: Path
    executable_sha256: str | None
    pid: int
    parent_pid: int
    start_time: str
    command: str
    observed_at_utc: str

    def identity_key(self) -> tuple[Any, ...]:
        return (str(self.executable_path), self.pid, self.start_time)

    def matches(self, other: "PlayerIdentity") -> bool:
        if self.identity_key() != other.identity_key():
            return False
        if self.executable_sha256 and other.executable_sha256:
            return self.executable_sha256 == other.executable_sha256
        return True

    def public_dict(self) -> dict[str, Any]:
        return {
            "bundle_path": str(self.bundle_path),
            "executable_path": str(self.executable_path),
            "executable_sha256": self.executable_sha256,
            "pid": self.pid,
            "parent_pid": self.parent_pid,
            "start_time": self.start_time,
            "command": self.command,
            "observed_at_utc": self.observed_at_utc,
            "presence_source": "host_ps_exact_canonical_executable",
        }


def player_paths(
    session: SessionIdentity, player_bundle: Path | None = None,
) -> tuple[Path, Path]:
    """Return the selected bundle and its exact MeoMeoPlayer executable.

    With no override this retains the original per-instance lookup under
    ``~/Library/Application Support/MeoMeoPlayer/Instances``.  An explicit
    bundle is only an alternate root for a caller-owned disposable fixture;
    the executable name and ``Contents/MacOS`` relationship remain fixed so
    process discovery still uses the exact executable identity fence.
    """
    if player_bundle is None:
        instance_root = (
            Path.home() / "Library/Application Support/MeoMeoPlayer/Instances"
            / session.device_id.lower()
        )
        try:
            instance_root = instance_root.resolve(strict=True)
            bundle_path = (instance_root / PLAYER_BUNDLE_NAME).resolve(strict=True)
        except OSError as error:
            raise RunnerError("selected instance display bundle is unavailable") from error
    else:
        if not isinstance(player_bundle, Path):
            raise RunnerError("--player-bundle is not a filesystem path")
        if not player_bundle.is_absolute():
            raise RunnerError("--player-bundle must be an absolute path")
        if player_bundle.suffix != ".app":
            raise RunnerError("--player-bundle must point to a .app bundle")
        try:
            bundle_path = player_bundle.resolve(strict=True)
        except OSError as error:
            raise RunnerError("--player-bundle does not exist") from error
        if not bundle_path.is_dir():
            raise RunnerError("--player-bundle is not a directory bundle")
        if bundle_path.suffix != ".app":
            raise RunnerError("--player-bundle resolves outside a .app bundle")

    executable_candidate = bundle_path / "Contents" / "MacOS" / PLAYER_EXECUTABLE_NAME
    try:
        executable_path = executable_candidate.resolve(strict=True)
    except OSError as error:
        if player_bundle is None:
            raise RunnerError("selected instance display executable is unavailable") from error
        raise RunnerError(
            "--player-bundle path mismatch: expected "
            f"Contents/MacOS/{PLAYER_EXECUTABLE_NAME}"
        ) from error
    if player_bundle is not None:
        try:
            executable_path.relative_to(bundle_path)
        except ValueError as error:
            raise RunnerError(
                "--player-bundle path mismatch: executable resolves outside the bundle"
            ) from error
    if not executable_path.is_file() or not os.access(executable_path, os.X_OK):
        if player_bundle is None:
            raise RunnerError("selected instance display executable is unavailable")
        raise RunnerError(
            "--player-bundle path mismatch: expected an executable "
            f"at Contents/MacOS/{PLAYER_EXECUTABLE_NAME}"
        )
    return bundle_path, executable_path


def parse_player_process_rows(payload: str, executable_path: Path) -> list[PlayerIdentity]:
    """Parse ``ps`` rows and retain only the exact canonical executable."""
    expected = str(executable_path)
    matches: list[PlayerIdentity] = []
    for raw_line in payload.splitlines():
        fields = raw_line.strip().split(maxsplit=7)
        # pid, ppid, weekday, month, day, time, year, command
        if len(fields) != 8:
            continue
        try:
            pid, parent_pid = int(fields[0]), int(fields[1])
        except ValueError:
            continue
        command = fields[7].strip()
        if command != expected and not command.startswith(expected + " "):
            continue
        matches.append(PlayerIdentity(
            bundle_path=executable_path.parent.parent.parent,
            executable_path=executable_path,
            executable_sha256=None,
            pid=pid,
            parent_pid=parent_pid,
            start_time=" ".join(fields[2:7]),
            command=command,
            observed_at_utc=utc_now(),
        ))
    return matches


def parse_player_process_payload(
    payload: bytes | str, executable_path: Path,
) -> list[PlayerIdentity]:
    """Parse ``ps`` output without letting an unrelated command poison UTF-8.

    ``ps`` can expose arbitrary command arguments from unrelated processes.
    Read its output as bytes, decode each row strictly, and discard only rows
    that are both unrelated to the selected executable and not valid UTF-8. If
    the raw row identifies the selected executable but cannot be decoded, fail
    closed so an invalid command line can never satisfy the identity fence.
    """
    if isinstance(payload, str):
        return parse_player_process_rows(payload, executable_path)
    if not isinstance(payload, (bytes, bytearray)):
        raise RunnerError("ps process output has an unsupported type")
    expected = os.fsencode(str(executable_path))
    safe_rows: list[str] = []
    for raw_line in bytes(payload).splitlines(keepends=True):
        raw_fields = raw_line.strip().split(maxsplit=7)
        if len(raw_fields) != 8:
            continue
        raw_command = raw_fields[7].strip()
        selected = raw_command == expected or raw_command.startswith(expected + b" ")
        try:
            decoded = raw_line.decode("utf-8")
        except UnicodeDecodeError as error:
            if selected:
                raise RunnerError(
                    "selected instance display process row is not valid UTF-8"
                ) from error
            # An unrelated process can put arbitrary bytes in its command
            # line. It cannot satisfy the exact raw executable comparison, so
            # dropping just that row is safe and keeps discovery bounded.
            continue
        safe_rows.append(decoded)
    return parse_player_process_rows("".join(safe_rows), executable_path)


def discover_player(
    session: SessionIdentity, *, include_hash: bool = True,
    player_bundle: Path | None = None,
) -> PlayerIdentity:
    """Discover the exact per-instance child process using host-only checks."""
    _bundle_path, executable_path = player_paths(session, player_bundle)
    try:
        result = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,lstart=,command="],
            capture_output=True, text=False, timeout=5, check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise RunnerError("could not inspect selected instance display process") from error
    if result.returncode:
        raise RunnerError("could not inspect selected instance display process")
    matches = parse_player_process_payload(result.stdout, executable_path)
    if not matches:
        raise RunnerError("selected instance display process is not alive")
    if len(matches) != 1:
        raise RunnerError("selected instance display process is ambiguous")
    identity = matches[0]
    try:
        os.kill(identity.pid, 0)
    except OSError as error:
        raise RunnerError("selected instance display process is not alive") from error
    executable_sha256 = sha256_file(executable_path) if include_hash else None
    return dataclasses.replace(identity, executable_sha256=executable_sha256)


def required_int(value: Any, label: str) -> int:
    if isinstance(value, bool):
        raise RunnerError(f"session {label} is not an integer")
    try:
        return int(value)
    except (TypeError, ValueError) as error:
        raise RunnerError(f"session {label} is not an integer") from error


def load_session(path: Path) -> SessionIdentity:
    try:
        session_file = path.expanduser().resolve(strict=True)
        root = json.loads(session_file.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise RunnerError("could not read selected session.json") from error
    nested = root.get("session") if isinstance(root, dict) else None
    if not isinstance(nested, dict):
        raise RunnerError("session.json has no nested live session record")
    adb_path = decode_file_url(root.get("adb_path"), "adb_path")
    if adb_path.name != "adb" or adb_path.parent.name != "platform-tools" or not os.access(adb_path, os.X_OK):
        raise RunnerError("session adb_path is not executable platform-tools/adb")
    sdk_root = None
    if root.get("sdk_root") is not None:
        sdk_root = decode_file_url(root["sdk_root"], "sdk_root")
        if adb_path != (sdk_root / "platform-tools" / "adb").resolve():
            raise RunnerError("session adb_path is not canonical under sdk_root")
    top_port = root.get("adbServerPort")
    port = required_int(nested.get("adbServerPort", top_port), "adbServerPort")
    if top_port is not None and required_int(top_port, "adbServerPort") != port:
        raise RunnerError("session adbServerPort differs between records")
    if not PRIVATE_ADB_PORT_MIN <= port <= 65535:
        raise RunnerError("session adbServerPort is not a private non-default port")
    serial, device_id, epoch = nested.get("adbSerial"), nested.get("deviceID"), nested.get("epoch")
    pid, avd_name = required_int(nested.get("processID"), "processID"), root.get("avdName")
    if not isinstance(serial, str) or not serial or any(c.isspace() for c in serial):
        raise RunnerError("session adbSerial is invalid")
    if not isinstance(device_id, str) or not UUID_RE.fullmatch(device_id):
        raise RunnerError("session deviceID is not a UUID")
    if not isinstance(epoch, str) or not UUID_RE.fullmatch(epoch):
        raise RunnerError("session epoch is not a UUID")
    if pid <= 0 or not isinstance(avd_name, str) or not avd_name or any(c.isspace() for c in avd_name):
        raise RunnerError("session processID/avdName is invalid")
    session_id = str(nested.get("sessionID", root.get("sessionID", epoch))).strip()
    if not session_id or any(c.isspace() for c in session_id):
        raise RunnerError("session sessionID is invalid")
    process_path = None
    if root.get("process_executable_path") is not None:
        process_path = decode_file_url(root["process_executable_path"], "process_executable_path")
    return SessionIdentity(
        session_file, adb_path, sdk_root, port, serial, device_id, session_id,
        epoch, pid, avd_name, process_path,
    )


def host_process_command(pid: int) -> str:
    try:
        result = subprocess.run(
            ["ps", "-p", str(pid), "-o", "command="],
            capture_output=True, text=False, timeout=5, check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise RunnerError("could not inspect recorded emulator process") from error
    try:
        if isinstance(result.stdout, str):
            command = result.stdout.strip()
        elif isinstance(result.stdout, (bytes, bytearray)):
            command = bytes(result.stdout).decode("utf-8").strip()
        else:
            raise TypeError("ps command output has an unsupported type")
    except (TypeError, UnicodeDecodeError) as error:
        raise RunnerError("recorded emulator process command is not valid UTF-8") from error
    if result.returncode or not command:
        raise RunnerError("recorded emulator process is not alive")
    return command


def verify_host_process(session: SessionIdentity) -> str:
    try:
        os.kill(session.process_id, 0)
    except OSError as error:
        raise RunnerError("recorded emulator process is not alive") from error
    command = host_process_command(session.process_id)
    executable = session.process_executable_path.name if session.process_executable_path else "qemu-system-aarch64-headless"
    if session.avd_name not in command or executable not in command:
        raise RunnerError("recorded PID does not match selected MeoMeoPlayer VM")
    return command


@dataclasses.dataclass(frozen=True)
class CommandResult:
    argv: tuple[str, ...]
    returncode: int
    stdout: str
    stderr: str
    started_at_utc: str
    finished_at_utc: str


@dataclasses.dataclass
class CommandCapture:
    records: list[CommandResult] = dataclasses.field(default_factory=list)
    errors: list[str] = dataclasses.field(default_factory=list)

    def error(self, message: str) -> None:
        self.errors.append(redact(message))

    def write_files(self, directory: Path) -> None:
        stdout, stderr = [], []
        for index, result in enumerate(self.records, 1):
            argv = " ".join(shlex.quote(item) for item in result.argv)
            header = f"\n===== command {index} ({result.returncode}) =====\n{argv}\n"
            stdout.append(header + redact(result.stdout))
            stderr.append(header + redact(result.stderr))
        atomic_write(directory / "stdout.log", "".join(stdout).encode())
        atomic_write(directory / "stderr.log", "".join(stderr).encode())
        write_json(directory / "redacted-errors.json", {"errors": self.errors})


class ADBClient:
    def __init__(self, session: SessionIdentity):
        self.session = session
        self.boot_id: str | None = None
        self.env = os.environ.copy()
        self.env["ANDROID_ADB_SERVER_PORT"] = str(session.adb_server_port)
        self.env["ADB_SERVER_SOCKET"] = f"tcp:127.0.0.1:{session.adb_server_port}"

    @property
    def base(self) -> tuple[str, ...]:
        return (
            str(self.session.adb_path), "-H", "127.0.0.1",
            "-P", str(self.session.adb_server_port), "-s", self.session.adb_serial,
        )

    def _raw(self, args: Sequence[str], *, timeout: float) -> CommandResult:
        argv = (*self.base, *(str(item) for item in args))
        started = utc_now()
        try:
            result = subprocess.run(
                list(argv), capture_output=True, timeout=timeout, check=False, env=self.env,
            )
        except subprocess.TimeoutExpired as error:
            raise RunnerError("ADB command timed out") from error
        except OSError as error:
            raise RunnerError("could not execute canonical session adb") from error
        if len(result.stdout) > MAX_COMMAND_OUTPUT_BYTES or len(result.stderr) > MAX_COMMAND_OUTPUT_BYTES:
            raise RunnerError("ADB output exceeded 16 MiB bound")
        return CommandResult(
            tuple(argv), result.returncode,
            result.stdout.decode("utf-8", errors="replace"),
            result.stderr.decode("utf-8", errors="replace"),
            started, utc_now(),
        )

    def _read_boot_raw(self) -> str:
        result = self._raw(("shell", "cat", "/proc/sys/kernel/random/boot_id"), timeout=10)
        if result.returncode:
            raise RunnerError("could not read guest boot ID")
        boot = result.stdout.strip().splitlines()[0] if result.stdout.strip() else ""
        if not UUID_RE.fullmatch(boot):
            raise RunnerError("guest returned invalid boot ID")
        return boot

    def verify_fence(self) -> str:
        current = load_session(self.session.session_file)
        if current.fingerprint() != self.session.fingerprint():
            raise RunnerError("runtime session changed; refusing to continue")
        verify_host_process(current)
        boot = self._read_boot_raw()
        if self.boot_id is None:
            self.boot_id = boot
        elif self.boot_id != boot:
            raise RunnerError("guest boot ID changed; refusing to continue")
        return boot

    def run(
        self, args: Sequence[str], *, label: str, mutating: bool = False,
        timeout: float = 30.0, capture: CommandCapture | None = None,
    ) -> CommandResult:
        self.verify_fence()
        try:
            result = self._raw(args, timeout=timeout)
        except RunnerError as error:
            if capture:
                capture.error(f"{label}: {error}")
            raise
        if capture:
            capture.records.append(result)
        if mutating:
            try:
                self.verify_fence()
            except RunnerError as error:
                if capture:
                    capture.error(f"{label} post-command fence: {error}")
                raise
        return result


def require(result: CommandResult, label: str) -> CommandResult:
    if result.returncode:
        detail = redact(result.stderr.strip() or result.stdout.strip())[:1000]
        raise RunnerError(f"{label} failed with exit {result.returncode}" + (f": {detail}" if detail else ""))
    return result


def parse_modes(value: str) -> tuple[str, ...]:
    values = tuple(v.strip().lower() for v in value.split(",") if v.strip())
    if not values or any(v not in {"scroll", "gpu"} for v in values):
        raise argparse.ArgumentTypeError("modes must contain scroll and/or gpu")
    if len(set(values)) != len(values):
        raise argparse.ArgumentTypeError("modes must not contain duplicates")
    return values


def parse_gpu_iterations(value: str) -> tuple[int, ...]:
    try:
        values = tuple(int(v.strip()) for v in value.split(",") if v.strip())
    except ValueError as error:
        raise argparse.ArgumentTypeError("gpu-iterations must be integers") from error
    if not values or any(v not in {0, 32, 128, 512} for v in values):
        raise argparse.ArgumentTypeError("gpu-iterations must be drawn from 0,32,128,512")
    if len(set(values)) != len(values):
        raise argparse.ArgumentTypeError("gpu-iterations must not contain duplicates")
    return values


def parse_gpu_depth_size(value: str) -> int:
    try:
        parsed = int(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("gpu-depth-size must be 0 or 24") from error
    if parsed not in {0, 24}:
        raise argparse.ArgumentTypeError("gpu-depth-size must be 0 or 24")
    return parsed


def parse_target_fps(value: str) -> int:
    try:
        parsed = int(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("target-fps must be an integer between 30 and 240") from error
    if not 30 <= parsed <= 240:
        raise argparse.ArgumentTypeError("target-fps must be between 30 and 240")
    return parsed


def parse_target_fps_strategy(value: str) -> str:
    normalized = value.strip().lower()
    if normalized not in TARGET_FPS_STRATEGIES:
        choices = ", ".join(TARGET_FPS_STRATEGIES)
        raise argparse.ArgumentTypeError(
            f"target-fps-strategy must be one of: {choices}"
        )
    return normalized


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--apk", type=Path)
    parser.add_argument("--session", type=Path, default=DEFAULT_SESSION)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument(
        "--player-bundle", type=Path, default=None,
        help=(
            "explicit absolute .app bundle for a caller-owned disposable "
            "fixture; the bundle must contain Contents/MacOS/MeoMeoPlayer"
        ),
    )
    parser.add_argument("--duration", type=int, default=30)
    parser.add_argument("--warmup", type=int, default=5)
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--modes", type=parse_modes, default=("scroll", "gpu"))
    parser.add_argument("--gpu-iterations", type=parse_gpu_iterations, default=(0, 32, 128, 512))
    parser.add_argument(
        "--gpu-depth-size", type=parse_gpu_depth_size, default=None,
        help="optional exact EGL depth attachment required by GPU runs (0 or 24)",
    )
    parser.add_argument(
        "--target-fps", type=parse_target_fps, default=None,
        help="optional guest Surface.setFrameRate request for GPU runs (30..240)",
    )
    parser.add_argument(
        "--target-fps-strategy", type=parse_target_fps_strategy, default=None,
        help=(
            "optional explicit target-fps request strategy: initial or "
            "reapply-after-first-swap"
        ),
    )
    parser.add_argument(
        "--owned-install-receipt", "--installed-probe-receipt",
        dest="owned_install_receipt", type=Path,
        help="explicit prior receipt proving this APK/package is runner-owned",
    )
    parser.add_argument("--trace", action="store_true")
    parser.add_argument("--async-gpu", action="store_true", help="add gpu-async runs with finish_each_frame=false")
    parser.add_argument(
        "--async-only", action="store_true",
        help="when --async-gpu is set, emit only the asynchronous GPU variants",
    )
    parser.add_argument("--cleanup-probe", action="store_true")
    parser.add_argument(
        "--require-player", action="store_true",
        help=(
            "require the selected per-instance display process to remain alive "
            "with the same PID, start time, canonical executable and hash"
        ),
    )
    parser.add_argument("--live", action="store_true", help="enable bounded ADB operations")
    parser.add_argument("--self-test", action="store_true", help="offline parser/contract self-test")
    return parser


def validate_arguments(args: argparse.Namespace, parser: argparse.ArgumentParser) -> None:
    if args.player_bundle is not None:
        if not args.player_bundle.is_absolute():
            parser.error("--player-bundle must be an absolute path")
        if args.player_bundle.suffix != ".app":
            parser.error("--player-bundle must point to a .app bundle")
    if args.self_test:
        return
    if not 30 <= args.duration <= 120:
        parser.error("--duration must be between 30 and 120 seconds")
    if not 5 <= args.warmup <= 120:
        parser.error("--warmup must be at least 5 and at most 120 seconds")
    if args.warmup + args.duration > 180:
        parser.error("--warmup + --duration must be at most 180 seconds")
    if not 1 <= args.repeats <= 10:
        parser.error("--repeats must be between 1 and 10")
    if args.trace and not 30 <= args.duration <= 60:
        parser.error("--trace requires --duration between 30 and 60 seconds")
    if args.cleanup_probe and not args.live:
        parser.error("--cleanup-probe requires --live")
    if args.live and args.apk is None and args.owned_install_receipt is None:
        parser.error("--apk or --installed-probe-receipt is required with --live")
    if args.async_only and not args.async_gpu:
        parser.error("--async-only requires --async-gpu")
    if args.target_fps is not None and "gpu" not in args.modes:
        parser.error("--target-fps requires gpu in --modes")
    if args.target_fps_strategy is not None and args.target_fps is None:
        parser.error("--target-fps-strategy requires --target-fps")
    if args.target_fps_strategy is not None and "gpu" not in args.modes:
        parser.error("--target-fps-strategy requires gpu in --modes")


def workload_specs(args: argparse.Namespace) -> list[dict[str, Any]]:
    specs = []
    for repeat in range(1, args.repeats + 1):
        for mode in args.modes:
            variants = [(mode, mode == "gpu", True)]
            if mode == "gpu" and args.async_gpu:
                variants = [] if args.async_only else variants
                variants.append(("gpu-async", True, False))
            for label, is_gpu, finish_each in variants:
                for iterations in ((0,) if not is_gpu else args.gpu_iterations):
                    specs.append({
                        "repeat": repeat, "mode": label, "worker_mode": "gpu" if is_gpu else "scroll",
                        "iterations": iterations, "duration_ms": args.duration * 1000,
                        "warmup_ms": args.warmup * 1000, "finish_each_frame": finish_each,
                        "target_fps": args.target_fps if is_gpu else None,
                        "target_fps_strategy": (
                            args.target_fps_strategy if is_gpu else None
                        ),
                    })
    return specs


def make_plan(args: argparse.Namespace) -> dict[str, Any]:
    return {
        "schema": SCHEMA, "mode": "plan", "live_required": True,
        "apk": str(args.apk.expanduser()) if args.apk else None,
        "player_bundle": (
            str(args.player_bundle) if args.player_bundle is not None else None
        ),
        "installed_probe_receipt": (
            str(args.owned_install_receipt.expanduser())
            if args.owned_install_receipt else None
        ),
        "session": str(args.session.expanduser()), "output": str(args.output.expanduser()),
        "requested": {
            "duration_seconds": args.duration, "warmup_seconds": args.warmup,
            "repeats": args.repeats, "modes": list(args.modes),
            "gpu_iterations": list(args.gpu_iterations),
            "gpu_depth_size": args.gpu_depth_size,
            "target_fps": args.target_fps,
            "target_fps_strategy": args.target_fps_strategy,
            "async_gpu": bool(args.async_gpu), "trace": bool(args.trace),
            "async_only": bool(args.async_only),
            "cleanup_probe": bool(args.cleanup_probe),
            "require_player": bool(args.require_player),
            "player_bundle": (
                str(args.player_bundle) if args.player_bundle is not None else None
            ),
        },
        "workload_count": len(workload_specs(args)),
        "side_effects": [
            "--live is required before any ADB command",
            "only the owned probe package/activity is targeted",
            "no VM start/stop/reconfigure and no GMS/network activity",
        ],
    }


def find_aapt2(session: SessionIdentity) -> Path:
    # The session's sdk_root is the packaged MeoMeo system used by the live
    # VM. It intentionally contains platform-tools and system images but does
    # not need to ship build-tools. APK inspection is a host-side operation,
    # so fall back to the developer SDK when the packaged root has no aapt2.
    candidates: list[Path] = []
    if session.sdk_root is not None:
        candidates.append(session.sdk_root)
    for variable in ("ANDROID_SDK_ROOT", "ANDROID_HOME"):
        value = os.environ.get(variable)
        if value:
            candidates.append(Path(value).expanduser())
    candidates.append(Path.home() / "Library" / "Android" / "sdk")
    seen: set[Path] = set()
    for root in candidates:
        try:
            root = root.resolve(strict=True)
        except OSError:
            continue
        if root in seen:
            continue
        seen.add(root)
        try:
            versions = sorted(
                (p for p in (root / "build-tools").iterdir() if p.is_dir()),
                reverse=True,
            )
        except OSError:
            continue
        for version in versions:
            candidate = version / "aapt2"
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return candidate.resolve()
    raise RunnerError("no executable aapt2 found in packaged or host Android SDK build-tools")


def verify_apk(path: Path, session: SessionIdentity) -> dict[str, Any]:
    try:
        apk = path.expanduser().resolve(strict=True)
    except OSError as error:
        raise RunnerError("--apk does not exist") from error
    if not apk.is_file() or not 0 < apk.stat().st_size <= MAX_APK_BYTES:
        raise RunnerError("--apk is not a bounded regular file")
    digest = sha256_file(apk)
    aapt2 = find_aapt2(session)
    try:
        result = subprocess.run([str(aapt2), "dump", "badging", str(apk)], capture_output=True, text=True, timeout=20, check=False)
    except (OSError, subprocess.SubprocessError) as error:
        raise RunnerError("could not inspect APK with SDK aapt2") from error
    if result.returncode:
        raise RunnerError("aapt2 rejected APK")
    package = re.search(r"(?:^|\n)package: name='([^']+)'", result.stdout)
    if package is None or package.group(1) != PROBE_PACKAGE:
        raise RunnerError("APK package is not the owned PerformanceProbe package")
    if re.search(r"(?im)^application-debuggable(?:\s|$)", result.stdout):
        raise RunnerError("APK is debuggable; benchmark requires the non-debuggable probe artifact")
    activity = re.search(r"launchable-activity: name='([^']+)'", result.stdout)
    if activity is None:
        raise RunnerError("APK has no launchable PerformanceProbe.MainActivity")
    if activity.group(1) not in {".MainActivity", "dev.meomeoplayer.performanceprobe.MainActivity"}:
        raise RunnerError("APK launcher activity is not PerformanceProbe.MainActivity")
    return {
        "path": str(apk), "sha256": digest, "size_bytes": apk.stat().st_size,
        "package": PROBE_PACKAGE, "component": PROBE_COMPONENT, "aapt2": str(aapt2),
    }


def receipt_path_for(args: argparse.Namespace, output: Path) -> Path:
    """Return the receipt path without treating a default receipt as ownership proof."""

    if args.owned_install_receipt is not None:
        return args.owned_install_receipt.expanduser().resolve()
    return (output.parent / "probe-install-receipt.json").resolve()


def apk_path_from_receipt(path: Path) -> Path:
    """Resolve an APK path from an explicit prior-install receipt.

    This is intentionally a separate read from validate_owned_receipt: the APK
    must be inspected and hashed before the receipt can be trusted. The
    receipt is only a pointer and ownership record, never an authority to run
    an arbitrary package.
    """

    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise RunnerError("could not read explicit installed-probe receipt to find APK") from error
    if not isinstance(value, dict) or value.get("package") != PROBE_PACKAGE:
        raise RunnerError("installed-probe receipt package mismatch")
    raw = value.get("apk_path")
    if not isinstance(raw, str) or not raw:
        raise RunnerError("installed-probe receipt has no absolute apk_path; pass --apk explicitly")
    apk = Path(raw).expanduser()
    if not apk.is_absolute():
        raise RunnerError("installed-probe receipt apk_path is not absolute")
    try:
        return apk.resolve(strict=True)
    except OSError as error:
        raise RunnerError("installed-probe receipt apk_path does not exist") from error


def parse_code_paths(payload: str) -> list[str]:
    paths = []
    for line in payload.splitlines():
        value = line.strip()
        path = value[8:].strip() if value.startswith("package:") else ""
        if REMOTE_PATH_RE.fullmatch(path):
            paths.append(path)
    return paths


def parse_uid(payload: str) -> int | None:
    values = {int(v) for v in re.findall(r"(?:^|\s)(?:uid|userId)[:=](\d+)", payload)}
    return next(iter(values)) if len(values) == 1 else None


def package_state(client: ADBClient, capture: CommandCapture | None = None) -> dict[str, Any] | None:
    listed = client.run(("shell", "pm", "list", "packages", "-U", PROBE_PACKAGE),
                        label="probe package inventory", timeout=20, capture=capture)
    if listed.returncode:
        raise RunnerError("could not inspect probe package inventory")
    rows = [line.strip() for line in listed.stdout.splitlines() if line.strip().startswith(f"package:{PROBE_PACKAGE}")]
    if not rows:
        return None
    if len(rows) != 1:
        raise RunnerError("probe package inventory is ambiguous")
    uids = re.findall(r"\buid:(\d+)\b", rows[0])
    if len(uids) != 1:
        raise RunnerError("probe package has no unambiguous UID")
    uid = int(uids[0])
    details = require(client.run(("shell", "dumpsys", "package", PROBE_PACKAGE),
                                  label="probe package details", timeout=30, capture=capture),
                      "probe package details")
    detail_uid = parse_uid(details.stdout)
    if detail_uid is not None and detail_uid != uid:
        raise RunnerError("probe package UID differs across records")
    paths = parse_code_paths(require(client.run(("shell", "pm", "path", PROBE_PACKAGE),
                                                label="probe package code path", timeout=20, capture=capture),
                                      "probe package code path").stdout)
    if len(paths) != 1:
        raise RunnerError("probe package has unexpected split APK layout")
    digest_text = require(client.run(("shell", "sha256sum", paths[0]),
                                     label="probe installed APK digest", timeout=30, capture=capture),
                          "probe installed APK digest").stdout
    match = re.search(r"\b([0-9a-fA-F]{64})\b", digest_text)
    if match is None:
        raise RunnerError("guest did not return probe APK SHA-256")
    return {
        "package": PROBE_PACKAGE, "uid": uid, "ordinary_uid": UID_MIN <= uid <= UID_MAX,
        "code_path": paths[0], "sha256": match.group(1).lower(), "inventory_line": rows[0],
    }


def validate_owned_receipt(path: Path, apk: Mapping[str, Any], session: SessionIdentity) -> dict[str, Any]:
    try:
        value = json.loads(path.expanduser().resolve(strict=True).read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise RunnerError("could not read explicit installed-probe receipt") from error
    if not isinstance(value, dict) or value.get("package") != PROBE_PACKAGE:
        raise RunnerError("installed-probe receipt package mismatch")
    if value.get("apk_sha256") != apk.get("sha256"):
        raise RunnerError("installed-probe receipt APK SHA-256 mismatch")
    if value.get("device_id") != session.device_id or value.get("session_epoch") != session.epoch:
        raise RunnerError("installed-probe receipt is for another device/session epoch")
    if value.get("install_stdout") not in (None, "Success"):
        raise RunnerError("installed-probe receipt does not record install success")
    if "package_paths" in value and (
        not isinstance(value["package_paths"], list) or not value["package_paths"]
        or any(not isinstance(v, str) or not v.startswith("package:/") for v in value["package_paths"])
    ):
        raise RunnerError("installed-probe receipt package paths are invalid")
    if value.get("schema") not in (None, "meomeoplayer.performance-probe-install.v1"):
        raise RunnerError("installed-probe receipt schema is unexpected")
    return value


def install_or_reuse(
    client: ADBClient, apk: Mapping[str, Any], args: argparse.Namespace,
    output: Path, capture: CommandCapture,
) -> tuple[dict[str, Any], bool, Path]:
    existing = package_state(client, capture)
    receipt = args.owned_install_receipt.expanduser() if args.owned_install_receipt else output.parent / "probe-install-receipt.json"
    installed_here = False
    if existing is not None:
        if args.owned_install_receipt is None:
            raise RunnerError("probe package already exists; pass --installed-probe-receipt explicitly")
        validate_owned_receipt(receipt, apk, client.session)
    else:
        require(client.run(("install", "--no-streaming", str(apk["path"])),
                            label="install new PerformanceProbe APK", mutating=True,
                            timeout=120, capture=capture),
                "install new PerformanceProbe APK")
        installed_here = True
    current = package_state(client, capture)
    if current is None:
        raise RunnerError("PerformanceProbe absent after install/reuse")
    if not current["ordinary_uid"]:
        raise RunnerError(f"PerformanceProbe UID is not ordinary: {current['uid']}")
    if current["sha256"] != str(apk["sha256"]).lower():
        raise RunnerError("installed probe APK SHA-256 differs from host APK")
    if installed_here:
        write_json(receipt, {
            "schema": "meomeoplayer.performance-probe-install.v1",
            "owner": "MeoMeoPlayer PerformanceValidation",
            "installed_by_runner": True, "package": PROBE_PACKAGE,
            "component": PROBE_COMPONENT, "apk_path": apk["path"],
            "apk_sha256": apk["sha256"],
            "installed_sha256": current["sha256"], "uid": current["uid"],
            "installed_at_utc": utc_now(), "device_id": client.session.device_id,
            "session_epoch": client.session.epoch,
        })
    return current, installed_here, receipt


def positive(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value)) and float(value) > 0


def validate_worker_result(
    payload: Mapping[str, Any], expected: Mapping[str, Any],
    fallback_display_size: tuple[int, int] | None = None,
) -> dict[str, Any]:
    if payload.get("schema_version") != 1 or payload.get("status") != "complete":
        raise RunnerError("worker result is not a complete schema_version 1 receipt")
    if payload.get("run_id") != expected["run_id"]:
        raise RunnerError("worker result run_id mismatch")
    worker_mode = expected["worker_mode"] if "worker_mode" in expected else expected["mode"]
    if payload.get("mode") != worker_mode:
        raise RunnerError("worker result mode mismatch")
    expected_warmup = (
        expected["requested_warmup_ms"]
        if "requested_warmup_ms" in expected
        else expected["warmup_ms"]
    )
    expected_duration = (
        expected["requested_duration_ms"]
        if "requested_duration_ms" in expected
        else expected["duration_ms"]
    )
    expected_timing = {
        "requested_warmup_ms": expected_warmup,
        "requested_duration_ms": expected_duration,
    }
    for key in ("iterations", "requested_warmup_ms", "requested_duration_ms"):
        expected_value = expected_timing[key] if key in expected_timing else expected[key]
        if not isinstance(payload.get(key), int) or payload[key] != expected_value:
            raise RunnerError(f"worker result {key} mismatch")
    if not positive(payload.get("actual_elapsed_ms")):
        raise RunnerError("worker actual_elapsed_ms is not positive")
    if float(payload["actual_elapsed_ms"]) < float(expected_duration) * 0.90:
        raise RunnerError("worker actual duration is shorter than requested bound")
    expected_finish = expected.get("finish_each_frame")
    if expected_finish is False and payload.get("finish_each_frame") is not False:
        raise RunnerError("async GPU result did not record finish_each_frame=false")
    if expected_finish is True and payload.get("finish_each_frame") is not True:
        raise RunnerError("normal GPU result did not record finish_each_frame=true")

    surface = payload.get("surface")
    if not isinstance(surface, dict):
        raise RunnerError("worker result has no surface object")
    width, height = surface.get("width"), surface.get("height")
    source = "worker.surface"
    if not (isinstance(width, int) and isinstance(height, int) and width > 0 and height > 0):
        # GPU mode owns a fixed-size SurfaceView; accepting wm size here would
        # hide a missing or failed render surface. Scroll mode may use the
        # display-size fallback while the worker has no GLES surface.
        if worker_mode == "gpu" or fallback_display_size is None:
            raise RunnerError("worker result has no positive render size")
        width, height, source = fallback_display_size[0], fallback_display_size[1], "adb.wm.size"

    if worker_mode == "gpu":
        # The probe's GPU contract deliberately selects exact color and
        # no-MSAA attributes. Depth is recorded because the emulator may
        # expose the lowest compatible attachment differently across images;
        # callers can opt into an exact depth assertion with --gpu-depth-size.
        egl_config = payload.get("egl_config")
        required_egl = {
            "red_size": 8, "green_size": 8, "blue_size": 8, "alpha_size": 8,
            "samples": 0, "sample_buffers": 0,
        }
        if not isinstance(egl_config, dict) or any(
            egl_config.get(key) != value for key, value in required_egl.items()
        ):
            raise RunnerError("worker GPU EGL config is not exact RGBA8 with no MSAA")
        observed_depth = egl_config.get("depth_size")
        if not isinstance(observed_depth, int) or observed_depth < 0:
            raise RunnerError("worker GPU EGL config has no observed non-negative depth size")
        expected_depth = expected.get("gpu_depth_size")
        if expected_depth is not None and observed_depth != expected_depth:
            raise RunnerError(
                f"worker GPU EGL depth size {observed_depth} differs from requested {expected_depth}"
            )
        gl = payload.get("gl")
        if not isinstance(gl, dict) or not isinstance(gl.get("renderer"), str) or not gl["renderer"].strip():
            raise RunnerError("worker GPU result has no actual GLES renderer")

    counts = payload.get("counts")
    if not isinstance(counts, dict):
        raise RunnerError("worker result has no counts object")
    if expected["mode"] == "scroll":
        frame_count = counts.get("frame_metrics_measured")
        metric_name = "frame_metrics_measured"
    elif expected.get("finish_each_frame") is False:
        frame_count = counts.get("draw_submission_measured")
        metric_name = "draw_submission_measured"
    else:
        frame_count = counts.get("draw_completion_measured")
        metric_name = "draw_completion_measured"
    if not isinstance(frame_count, int) or frame_count <= 0:
        raise RunnerError(f"worker {metric_name} count is not positive")

    scope = payload.get("scope")
    if not isinstance(scope, dict):
        raise RunnerError("worker result has no telemetry scope")
    if scope.get("frame_metrics_is_present_measurement") is not False:
        raise RunnerError("worker did not mark FrameMetrics as non-present telemetry")
    if "FrameMetrics" not in str(scope.get("frame_metrics", "")):
        raise RunnerError("worker FrameMetrics scope is missing")
    if "not" not in str(scope.get("choreographer_intervals", "")).lower():
        raise RunnerError("worker Choreographer scope is missing")
    target_fps = expected.get("target_fps")
    if target_fps is not None:
        request = payload.get("frame_rate_request")
        if not isinstance(request, dict):
            raise RunnerError("target-fps run has no frame-rate request telemetry")
        if request.get("requested_fps") != target_fps:
            raise RunnerError("worker frame-rate request does not match target-fps")
        if request.get("setFrameRate_called") is not True:
            raise RunnerError("worker did not call Surface.setFrameRate for target-fps")
        if request.get("status") != "requested":
            raise RunnerError("worker frame-rate request did not complete")
        display_modes = payload.get("display_modes")
        if not isinstance(display_modes, dict):
            raise RunnerError("target-fps run has no Android Display mode telemetry")
        supported = display_modes.get("supported")
        active = display_modes.get("active")
        if not isinstance(supported, list) or not supported or not isinstance(active, dict):
            raise RunnerError("worker Android Display mode telemetry is incomplete")
        if not all(
            isinstance(mode, dict)
            and isinstance(mode.get("id"), int)
            and isinstance(mode.get("width"), int) and mode["width"] > 0
            and isinstance(mode.get("height"), int) and mode["height"] > 0
            and positive(mode.get("refreshRate"))
            for mode in supported
        ):
            raise RunnerError("worker supported Display modes are malformed")
        if not isinstance(active.get("id"), int) or not positive(active.get("refreshRate")):
            raise RunnerError("worker active Display mode is malformed")
        if not positive(display_modes.get("getRefreshRate")):
            raise RunnerError("worker Display.getRefreshRate() is not positive")
        draw_entry = payload.get("draw_entry")
        if not isinstance(draw_entry, dict):
            raise RunnerError("target-fps run has no onDrawFrame entry telemetry")
        measured_count = draw_entry.get("measured_count")
        measured_window = draw_entry.get("measured_window")
        if not isinstance(measured_count, int) or measured_count <= 0:
            raise RunnerError("worker measured onDrawFrame entry count is not positive")
        if not isinstance(measured_window, dict) or not positive(measured_window.get("scheduled_wall_ns")):
            raise RunnerError("worker measured onDrawFrame wall window is not positive")
        if "SurfaceFlinger" not in str(draw_entry.get("scope", "")):
            raise RunnerError("worker onDrawFrame telemetry scope is missing present boundary")
        target_fps_strategy = expected.get("target_fps_strategy")
        if target_fps_strategy is not None:
            diagnostic = payload.get("frame_rate_diagnostic")
            if not isinstance(diagnostic, dict):
                raise RunnerError("explicit target-fps strategy has no diagnostic telemetry")
            if diagnostic.get("strategy") != target_fps_strategy:
                raise RunnerError("worker target-fps strategy does not match request")
            if diagnostic.get("strategy_requested") is not True:
                raise RunnerError("worker did not record explicit target-fps strategy")
            attempt_count = diagnostic.get("setFrameRate_attempt_count")
            if not isinstance(attempt_count, int) or attempt_count < 1:
                raise RunnerError("worker setFrameRate attempt count is invalid")
            event_count = diagnostic.get("event_count")
            event_dropped = diagnostic.get("event_dropped")
            events = diagnostic.get("events")
            if (
                not isinstance(event_count, int) or not 1 <= event_count <= 128
                or not isinstance(event_dropped, int) or event_dropped < 0
                or not isinstance(events, list) or len(events) != event_count
            ):
                raise RunnerError("worker target-fps diagnostic event bounds are invalid")
            if target_fps_strategy == "reapply-after-first-swap" and event_dropped != 0:
                raise RunnerError("worker display-change diagnostic trace was truncated")
            allowed_event_kinds = {
                "surface_changed", "draw_entry", "display_changed",
                "set_frame_rate_attempt", "reapply_post",
            }
            allowed_event_triggers = {
                "surface", "draw-entry", "display-change", "initial", "first-swap",
            }
            for event in events:
                if not isinstance(event, dict):
                    raise RunnerError("worker target-fps diagnostic event is malformed")
                if not isinstance(event.get("timestamp_nano"), int) or event["timestamp_nano"] <= 0:
                    raise RunnerError("worker target-fps diagnostic event timestamp is invalid")
                if event.get("kind") not in allowed_event_kinds:
                    raise RunnerError("worker target-fps diagnostic event kind is invalid")
                if event.get("strategy") != target_fps_strategy:
                    raise RunnerError("worker target-fps diagnostic event strategy is invalid")
                trigger = event.get("trigger")
                if target_fps_strategy == "reapply-after-first-swap" and trigger not in allowed_event_triggers:
                    raise RunnerError("worker target-fps diagnostic event trigger is missing or unknown")
                if trigger is not None and trigger not in allowed_event_triggers:
                    raise RunnerError("worker target-fps diagnostic event trigger is unknown")
                if not positive(event.get("mode_hz")) or not positive(event.get("display_api_hz")):
                    raise RunnerError("worker target-fps diagnostic display rates are invalid")
                if event.get("kind") == "set_frame_rate_attempt" and event.get("requested_fps") != target_fps:
                    raise RunnerError("worker target-fps diagnostic request value is invalid")
            kinds = [event.get("kind") for event in events]
            if kinds.count("surface_changed") < 1:
                raise RunnerError("worker target-fps diagnostic has no surface_changed event")
            if kinds.count("set_frame_rate_attempt") != attempt_count:
                raise RunnerError("worker target-fps diagnostic attempt events are incomplete")
            draw_ordinals = {
                event.get("ordinal") for event in events if event.get("kind") == "draw_entry"
            }
            if not {1, 2}.issubset(draw_ordinals):
                raise RunnerError("worker target-fps diagnostic lacks first two draw entries")
            reapply_posts = diagnostic.get("reapply_post_count")
            if target_fps_strategy == "reapply-after-first-swap":
                enabled = diagnostic.get("display_change_reapply_enabled")
                budget = diagnostic.get("display_change_reapply_budget")
                display_posts = diagnostic.get("display_change_reapply_post_count")
                display_coalesced = diagnostic.get("display_change_reapply_coalesced_count")
                display_budget_exhausted = diagnostic.get(
                    "display_change_reapply_budget_exhausted_count"
                )
                display_stale = diagnostic.get("display_change_reapply_stale_callback_count")
                if enabled is not True or budget != DISPLAY_CHANGE_REAPPLY_BUDGET:
                    raise RunnerError("worker display-change reapply policy telemetry is missing or drifted")
                for name, value in (
                    ("display-change posts", display_posts),
                    ("display-change coalesced", display_coalesced),
                    ("display-change budget exhausted", display_budget_exhausted),
                    ("display-change stale callbacks", display_stale),
                ):
                    if not isinstance(value, int) or value < 0:
                        raise RunnerError(f"worker {name} telemetry is invalid")
                if reapply_posts != 1:
                    raise RunnerError("worker did not post exactly one first-swap reapply")
                first_swap_posts = [
                    event for event in events
                    if event.get("kind") == "reapply_post"
                    and event.get("trigger") == "first-swap"
                ]
                display_reapply_events = [
                    event for event in events
                    if event.get("kind") == "reapply_post"
                    and event.get("trigger") == "display-change"
                ]
                if len(first_swap_posts) != 1 or kinds.count("reapply_post") != (
                    1 + len(display_reapply_events)
                ):
                    raise RunnerError("worker did not post exactly one first-swap reapply")
                if first_swap_posts[0].get("outcome") not in {"scheduled", "rejected"}:
                    raise RunnerError("worker first-swap reapply outcome is invalid")
                display_outcomes = {
                    "scheduled", "rejected", "coalesced", "budget_exhausted",
                }
                if any(event.get("outcome") not in display_outcomes
                       for event in display_reapply_events):
                    raise RunnerError("worker display-change reapply outcome is unknown")
                if sum(event.get("outcome") == "scheduled" for event in display_reapply_events) != display_posts:
                    raise RunnerError("worker display-change post count does not match trace")
                if sum(event.get("outcome") == "coalesced" for event in display_reapply_events) != display_coalesced:
                    raise RunnerError("worker display-change coalescing count does not match trace")
                if sum(event.get("outcome") == "budget_exhausted" for event in display_reapply_events) != display_budget_exhausted:
                    raise RunnerError("worker display-change budget count does not match trace")
                display_attempts = [
                    event for event in events
                    if event.get("kind") == "set_frame_rate_attempt"
                    and event.get("trigger") == "display-change"
                ]
                if len(display_attempts) > display_posts:
                    raise RunnerError("worker has more display-change requests than posted callbacks")
                if attempt_count > 2 + budget:
                    raise RunnerError("worker setFrameRate request count exceeds bounded display policy")
                if not any(
                    event.get("kind") == "set_frame_rate_attempt"
                    and event.get("trigger") == "first-swap"
                    for event in events
                ):
                    raise RunnerError("worker first-swap reapply attempt is missing")
            elif reapply_posts != 0:
                raise RunnerError("initial target-fps strategy unexpectedly posted a reapply")
    files = payload.get("files")
    safe = str(expected["run_id"])
    if (
        not isinstance(files, dict) or files.get("private_app_files_only") is not True
        or files.get("raw_samples_json") != f"samples-{safe}.json"
        or files.get("raw_samples_csv") != f"samples-{safe}.csv"
    ):
        raise RunnerError("worker private raw sample file contract is invalid")
    return {
        "render_width": width, "render_height": height, "render_size_source": source,
        "frame_count": frame_count, "frame_count_field": metric_name,
        "actual_elapsed_ms": payload["actual_elapsed_ms"],
        "egl_depth_size": payload.get("egl_config", {}).get("depth_size") if worker_mode == "gpu" else None,
        "draw_entry_count": payload.get("draw_entry", {}).get("measured_count") if target_fps is not None else None,
        "target_fps": target_fps,
        "target_fps_strategy": expected.get("target_fps_strategy"),
        "frame_rate_diagnostic_event_count": (
            payload.get("frame_rate_diagnostic", {}).get("event_count")
            if expected.get("target_fps_strategy") is not None else None
        ),
        "performance_judgment": "not_evaluated",
    }


def parse_wm_size(payload: str) -> tuple[int, int] | None:
    matches = re.findall(r"(?:Physical|Override) size:\s*(\d+)x(\d+)", payload)
    if not matches:
        matches = re.findall(r"(?:^|\s)(\d+)x(\d+)(?:\s|$)", payload)
    if not matches:
        return None
    width, height = map(int, matches[0])
    return (width, height) if width > 0 and height > 0 else None


def parse_meminfo(payload: str) -> dict[str, int]:
    result = {}
    for line in payload.splitlines():
        match = re.fullmatch(r"(MemTotal|MemFree|MemAvailable):\s+(\d+)\s+kB", line.strip())
        if match:
            result[match[1]] = int(match[2])
    return result


def parse_renderer(surface_flinger: str, egl_property: str) -> dict[str, Any]:
    candidates = [line.strip() for line in surface_flinger.splitlines()
                  if line.strip() and re.search(r"(?i)(gles|opengl|renderer|egl)", line)]
    renderer = None
    for line in candidates:
        if ":" in line:
            key, value = line.split(":", 1)
            if re.search(r"(?i)(gles|opengl|renderer|egl)", key) and value.strip():
                renderer = value.strip()
                break
    if renderer is None and egl_property.strip():
        renderer = egl_property.strip().splitlines()[0]
    return {
        "gles_renderer": renderer, "egl_property": egl_property.strip() or None,
        "surface_flinger_candidates": candidates[:64],
        "source": "dumpsys SurfaceFlinger plus ro.hardware.egl",
    }


def host_snapshot() -> dict[str, Any]:
    result: dict[str, Any] = {"platform": platform.platform(), "machine": platform.machine(), "python": platform.python_version()}
    for command in (
        ("sysctl", "-n", "hw.model", "hw.ncpu", "hw.memsize"),
        ("system_profiler", "SPHardwareDataType", "SPDisplaysDataType"),
    ):
        try:
            completed = subprocess.run(list(command), capture_output=True, text=True, timeout=15, check=False)
        except (OSError, subprocess.SubprocessError):
            continue
        if completed.returncode == 0:
            result[command[0]] = clip(redact(completed.stdout), 256_000)
    return result


def selected_instance_status_path(session: SessionIdentity) -> Path:
    """Derive the status channel from the selected runtime session.

    ``ORBIT_DATA_DIR`` is a process bootstrap input, not an identity source:
    a workload runner must not use the default store after being handed a
    session from another store.  The runtime writes its session at
    ``<store>/Runtime/instances/<id>/runtime/session.json`` and the child
    writes its status at ``<store>/Instances/<id>/status.json``.  Validate
    that topology before deriving the sibling status path so a malformed or
    unrelated session cannot silently fall back to a global location.
    """

    session_file = session.session_file.expanduser().resolve()
    runtime_directory = session_file.parent
    instance_directory = runtime_directory.parent
    instances_directory = instance_directory.parent
    runtime_root = instances_directory.parent
    store_base = runtime_root.parent
    if (
        session_file.name != "session.json"
        or runtime_directory.name != "runtime"
        or instances_directory.name != "instances"
        or runtime_root.name != "Runtime"
        or not UUID_RE.fullmatch(instance_directory.name)
        or instance_directory.name.lower() != session.device_id.lower()
    ):
        raise RunnerError(
            "selected session file is outside the canonical MeoMeoPlayer "
            "runtime topology"
        )
    return (
        store_base
        / "Instances"
        / session.device_id.lower()
        / "status.json"
    )


def host_player_status(session: SessionIdentity) -> dict[str, Any]:
    result: dict[str, Any] = {
        "observed_at_utc": utc_now(), "path": None, "available": False,
        "fps": None, "meaning": "host display-bridge received-FPS snapshot; not render FPS",
    }
    try:
        path = selected_instance_status_path(session)
    except RunnerError as error:
        result["reason"] = str(error)
        return result
    result["path"] = str(path)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError):
        result["reason"] = "status file unavailable"
        return result
    if (
        not isinstance(value, dict)
        or not isinstance(value.get("id"), str)
        or value["id"].lower() != session.device_id.lower()
    ):
        result["reason"] = "status identity mismatch"
        return result
    runtime_epoch = value.get("runtimeEpoch")
    result["runtime_epoch"] = runtime_epoch
    if not isinstance(runtime_epoch, str) or not UUID_RE.fullmatch(runtime_epoch):
        result["reason"] = "status runtime epoch is missing or invalid"
        return result
    if runtime_epoch.lower() != session.epoch.lower():
        result["reason"] = "status runtime epoch mismatch"
        return result
    fps = value.get("frameFPS")
    if isinstance(fps, (int, float)) and not isinstance(fps, bool) and math.isfinite(float(fps)) and fps >= 0:
        result["fps"] = float(fps)
    result.update({"available": True, "phase": value.get("phase"), "updated_at": value.get("updatedAt")})
    return result


def session_provenance(session: SessionIdentity) -> dict[str, Any]:
    """Copy only non-secret distribution hashes from the selected session."""

    try:
        value = json.loads(session.session_file.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError):
        value = {}
    distribution = value.get("distribution_identity", {}) if isinstance(value, dict) else {}
    if not isinstance(distribution, dict):
        distribution = {}
    hashes = {}
    for key in ("adb_sha256", "engine_sha256", "image_sha256", "manifest_sha256"):
        candidate = distribution.get(key, value.get(key) if isinstance(value, dict) else None)
        if isinstance(candidate, str) and re.fullmatch(r"[0-9a-fA-F]{64}", candidate):
            hashes[key] = candidate.lower()
    hashes["adb_sha256_observed"] = sha256_file(session.adb_path)
    return {"session_distribution_hashes": hashes}


def collect_environment(client: ADBClient, capture: CommandCapture | None = None) -> dict[str, Any]:
    getprop = require(client.run(("shell", "getprop"), label="collect guest properties", timeout=30, capture=capture), "collect guest properties").stdout
    sf = require(client.run(("shell", "dumpsys", "SurfaceFlinger"), label="collect actual GLES renderer", timeout=30, capture=capture), "collect actual GLES renderer").stdout
    egl = require(client.run(("shell", "getprop", "ro.hardware.egl"), label="collect EGL renderer property", timeout=20, capture=capture), "collect EGL renderer property").stdout
    wm = require(client.run(("shell", "wm", "size"), label="collect guest display size", timeout=20, capture=capture), "collect guest display size").stdout
    cpu = require(client.run(("shell", "cat", "/proc/cpuinfo"), label="collect VM CPU", timeout=20, capture=capture), "collect VM CPU").stdout
    mem = require(client.run(("shell", "cat", "/proc/meminfo"), label="collect VM RAM", timeout=20, capture=capture), "collect VM RAM").stdout
    display = parse_wm_size(wm)
    renderer = parse_renderer(sf, egl)
    if display is None or renderer["gles_renderer"] is None:
        raise RunnerError("guest display size or actual GLES renderer is unavailable")
    props = {}
    for line in getprop.splitlines():
        match = re.match(r"\[([^]]+)\]: \[([^]]*)\]", line.strip())
        if match and match[1] in {"ro.build.version.release", "ro.build.version.sdk", "ro.product.manufacturer", "ro.product.model", "ro.hardware", "ro.hardware.egl", "ro.boot.hardware"}:
            props[match[1]] = match[2]
    return {
        "host": host_snapshot(),
        "guest": {
            "properties": props,
            "cpu_count": len(re.findall(r"^processor\s*:", cpu, re.MULTILINE)),
            "meminfo_kib": parse_meminfo(mem),
            "display_size": {"width": display[0], "height": display[1]},
            "renderer": renderer,
        },
        "captured_at_utc": utc_now(),
        "interpretation": {"renderer": "current SurfaceFlinger/EGL observation", "host_player_fps": "display-bridge received-FPS snapshot, not render FPS"},
    }


def perfetto_config(duration: int) -> str:
    if not 30 <= duration <= 60:
        raise RunnerError("Perfetto duration must be 30..60 seconds")
    return f"""buffers {{
  size_kb: 16384
  fill_policy: RING_BUFFER
}}
duration_ms: {duration * 1000}
data_sources {{
  config {{
    name: "android.surfaceflinger.frametimeline"
    target_buffer: 0
  }}
}}
data_sources {{
  config {{
    name: "linux.ftrace"
    target_buffer: 0
    ftrace_config {{
      ftrace_events: "sched/sched_switch"
      ftrace_events: "power/cpu_frequency"
      atrace_categories: "gfx"
      atrace_categories: "view"
      atrace_categories: "input"
      atrace_apps: "{PROBE_PACKAGE}"
    }}
  }}
}}
"""


@dataclasses.dataclass
class PerfettoCapture:
    client: ADBClient
    directory: Path
    duration: int
    capture: CommandCapture
    process: subprocess.Popen[bytes] | None = None
    remote_path: str | None = None
    local_path: Path | None = None
    config_path: Path | None = None
    started_at: str | None = None
    remote_removed: bool = False

    def start(self) -> None:
        config = perfetto_config(self.duration)
        trace_id = uuid.uuid4().hex
        self.remote_path = f"/data/misc/perfetto-traces/meomeoplayer-{trace_id}.pftrace"
        self.local_path = self.directory / f"perfetto-{trace_id}.pftrace"
        self.config_path = self.directory / f"perfetto-{trace_id}.pbtxt"
        atomic_write(self.config_path, config.encode())
        self.client.verify_fence()
        # duration_ms is already part of the text config. Perfetto rejects
        # combining -c/--config with the separate --time override.
        argv = (*self.client.base, "shell", "perfetto", "--txt", "-c", "-", "-o", self.remote_path)
        try:
            self.process = subprocess.Popen(list(argv), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=self.client.env)
            assert self.process.stdin is not None
            self.process.stdin.write(config.encode())
            self.process.stdin.close()
            # communicate() attempts to flush Popen.stdin when it is non-None;
            # this stream is deliberately closed after the one-shot config.
            self.process.stdin = None
        except OSError as error:
            raise RunnerError("could not start bounded Perfetto capture") from error
        self.started_at = utc_now()

    def finish(self) -> dict[str, Any]:
        if self.process is None or self.remote_path is None or self.local_path is None:
            raise RunnerError("Perfetto capture was not started")
        try:
            stdout, stderr = self.process.communicate(timeout=self.duration + 20)
        except subprocess.TimeoutExpired as error:
            self.process.terminate()
            try:
                stdout, stderr = self.process.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                stdout, stderr = self.process.communicate()
                raise RunnerError("Perfetto capture exceeded its bound") from error
        result = CommandResult(
            tuple(self.process.args if isinstance(self.process.args, list) else []),
            self.process.returncode, (stdout or b"").decode(errors="replace"),
            (stderr or b"").decode(errors="replace"),
            self.started_at or utc_now(), utc_now(),
        )
        self.capture.records.append(result)
        if result.returncode:
            raise RunnerError("Perfetto capture command failed")
        self.client.verify_fence()
        require(self.client.run(("pull", self.remote_path, str(self.local_path)), label="pull owned Perfetto trace", timeout=60, capture=self.capture), "pull owned Perfetto trace")
        if not self.local_path.is_file() or self.local_path.stat().st_size <= 0:
            raise RunnerError("Perfetto pull produced no bytes")
        if self.local_path.stat().st_size > MAX_TRACE_BYTES:
            raise RunnerError("Perfetto trace exceeds bounded size")
        require(self.client.run(("shell", "rm", "--", self.remote_path), label="remove owned remote Perfetto trace", mutating=True, timeout=20, capture=self.capture), "remove owned remote Perfetto trace")
        self.remote_removed = True
        return {
            "status": "complete", "remote_path": self.remote_path, "local_path": str(self.local_path),
            "config_path": str(self.config_path), "duration_seconds": self.duration,
            "started_at_utc": self.started_at, "finished_at_utc": utc_now(),
            "buffer_size_kib": 16384, "analysis": "download only; root owns trace analysis",
            "stdout": redact(result.stdout), "stderr": redact(result.stderr),
        }

    def abort(self) -> None:
        """Bound an interrupted capture and remove only its own remote file."""

        if self.process is not None and self.process.poll() is None:
            try:
                self.process.terminate()
                self.process.wait(timeout=10)
            except (OSError, subprocess.TimeoutExpired):
                try:
                    self.process.kill()
                    self.process.wait(timeout=10)
                except (OSError, subprocess.TimeoutExpired):
                    self.capture.error("Perfetto process could not be stopped within bound")
        if self.remote_path is not None and not self.remote_removed:
            try:
                require(
                    self.client.run(
                        ("shell", "rm", "--", self.remote_path),
                        label="remove interrupted owned remote Perfetto trace",
                        mutating=True, timeout=20, capture=self.capture,
                    ),
                    "remove interrupted owned remote Perfetto trace",
                )
                self.remote_removed = True
            except RunnerError as error:
                self.capture.error(f"interrupted Perfetto cleanup: {error}")


def guest_uid(client: ADBClient, capture: CommandCapture | None = None) -> int:
    result = require(client.run(("shell", "id", "-u"), label="verify guest ADB UID", timeout=20, capture=capture), "verify guest ADB UID")
    value = result.stdout.strip()
    if not value.isdigit():
        raise RunnerError("guest id -u is not numeric")
    return int(value)


def _provider_capability(
    client: ADBClient, expected_uid: int, capture: CommandCapture,
) -> tuple[bool, str]:
    """Check the read-only result provider before starting a measured run."""

    result = client.run(
        ("shell", "content", "query", "--uri", PROBE_CAPABILITY_URI),
        label="preflight PerformanceProbe result ContentProvider",
        timeout=20, capture=capture,
    )
    output = redact(result.stdout.strip() or result.stderr.strip())
    if result.returncode:
        return False, f"content query exited {result.returncode}: {output[:400]}"
    if not re.search(r"(?:^|[ ,])capable=1(?:[ ,]|$)", result.stdout):
        return False, f"content query did not report capable=1: {output[:400]}"
    if not re.search(rf"(?:^|[ ,])package={re.escape(PROBE_PACKAGE)}(?:[ ,]|$)", result.stdout):
        return False, f"content query package mismatch: {output[:400]}"
    uid_match = re.search(r"(?:^|[ ,])uid=(\d+)(?:[ ,]|$)", result.stdout)
    if uid_match is None:
        return False, f"content query did not report caller UID: {output[:400]}"
    if int(uid_match.group(1)) != expected_uid:
        return False, f"content query UID mismatch (expected {expected_uid}): {output[:400]}"
    return True, output


def _run_as_capability(
    client: ADBClient, capture: CommandCapture,
) -> tuple[bool, str]:
    """Check run-as once, avoiding a measured-window retry loop on failure."""

    result = client.run(
        ("exec-out", "run-as", PROBE_PACKAGE, "id"),
        label="preflight PerformanceProbe run-as reader",
        timeout=20, capture=capture,
    )
    output = redact(result.stdout.strip() or result.stderr.strip())
    if result.returncode:
        return False, f"run-as exited {result.returncode}: {output[:400]}"
    if not re.search(r"\buid=\d+\b", result.stdout):
        return False, f"run-as did not return an identity (often 'package not debuggable'): {output[:400]}"
    return True, output


def select_private_reader(
    client: ADBClient, guest_adbd_uid: int, capture: CommandCapture,
) -> tuple[str, dict[str, Any]]:
    """Select a fenced private-file reader before the workload begins.

    UID 0 retains the existing direct reader. Non-root ADB first tries the
    explicit read-only ContentProvider, then the legacy run-as path for a
    debuggable owned APK. A non-debuggable APK without provider capability is
    rejected here instead of entering a result polling deadline.
    """

    if guest_adbd_uid == 0:
        return PRIVATE_READER_ROOT, {
            "reader": PRIVATE_READER_ROOT,
            "preflight": "not_needed_for_root_adbd",
            "guest_adbd_uid": guest_adbd_uid,
        }
    provider_ok, provider_detail = _provider_capability(client, guest_adbd_uid, capture)
    if provider_ok:
        return PRIVATE_READER_PROVIDER, {
            "reader": PRIVATE_READER_PROVIDER,
            "preflight": "passed",
            "guest_adbd_uid": guest_adbd_uid,
            "provider": provider_detail,
        }
    run_as_ok, run_as_detail = _run_as_capability(client, capture)
    if run_as_ok:
        return PRIVATE_READER_RUN_AS, {
            "reader": PRIVATE_READER_RUN_AS,
            "preflight": "passed_legacy_run_as",
            "guest_adbd_uid": guest_adbd_uid,
            "provider_failure": provider_detail,
            "run_as": run_as_detail,
        }
    raise RunnerError(
        "no private PerformanceProbe result reader passed preflight before workload: "
        f"ContentProvider={provider_detail}; run-as={run_as_detail}"
    )


def read_private_file(
    client: ADBClient, relative: str, *, capture: CommandCapture,
    private_reader: str, label: str,
) -> CommandResult:
    if not re.fullmatch(r"files/(?:results|samples)-[A-Za-z0-9_.-]{1,96}\.(?:json|csv)", relative):
        raise RunnerError("worker private result path is invalid")
    absolute = "/data/user/0/" + PROBE_PACKAGE + "/" + relative
    if not REMOTE_PATH_RE.fullmatch(absolute):
        raise RunnerError("worker private absolute path is invalid")
    if private_reader == PRIVATE_READER_ROOT:
        # The production benchmark APK is deliberately non-debuggable, so
        # the selected MeoMeoPlayer ADB daemon is UID 0 and the path is fenced
        # to this probe's own private directory.
        return client.run(
            ("exec-out", "cat", absolute),
            label=label + " via root-owned path", timeout=30, capture=capture,
        )
    if private_reader == PRIVATE_READER_RUN_AS:
        return client.run(
            ("exec-out", "run-as", PROBE_PACKAGE, "cat", relative),
            label=label + " via run-as", timeout=30, capture=capture,
        )
    if private_reader == PRIVATE_READER_PROVIDER:
        filename = relative.removeprefix("files/")
        if not re.fullmatch(r"(?:results|samples)-[A-Za-z0-9_.-]{1,96}\.(?:json|csv)", filename):
            raise RunnerError("worker provider result filename is invalid")
        uri = f"content://{PROBE_RESULT_AUTHORITY}/files/{filename}"
        return client.run(
            ("shell", "content", "read", "--uri", uri),
            label=label + " via result ContentProvider", timeout=30, capture=capture,
        )
    raise RunnerError(f"unknown private result reader: {private_reader}")


def read_complete_private_file(
    client: ADBClient, relative: str, *, capture: CommandCapture,
    private_reader: str, label: str, validator: Any,
    timeout: float = PRIVATE_FILE_GRACE,
) -> CommandResult:
    """Read a private file after its writer has finished it.

    The probe writes its three files from a single background writer. A
    successful `cat` can therefore observe an empty or truncated file while
    the writer is between open/write/close. Retry within a short bounded grace
    period and let the caller validate the complete representation.
    """

    deadline = time.monotonic() + timeout
    last: CommandResult | None = None
    while time.monotonic() < deadline:
        result = read_private_file(
            client, relative, capture=capture,
            private_reader=private_reader, label=label,
        )
        last = result
        if result.returncode == 0 and validator(result.stdout):
            return result
        time.sleep(POLL_INTERVAL)
    if last is None:
        raise RunnerError(f"{label} was not read")
    if last.returncode:
        detail = redact(last.stderr.strip() or last.stdout.strip())[:1000]
        raise RunnerError(f"{label} failed with exit {last.returncode}" + (f": {detail}" if detail else ""))
    raise RunnerError(f"{label} remained empty or incomplete after bounded writer grace")


def _valid_samples_json(text: str, run_id: str) -> bool:
    if not text.strip():
        return False
    try:
        value = json.loads(text)
    except json.JSONDecodeError:
        return False
    return isinstance(value, dict) and value.get("run_id") == run_id


def _valid_samples_csv(text: str, run_id: str) -> bool:
    # The CSV intentionally has no run-id column; the filename is already
    # fenced to the generated run ID. Require the header and at least one raw
    # data row so an open-but-empty writer is not accepted.
    lines = text.splitlines()
    return (
        len(lines) >= 2
        and lines[0].startswith("kind,phase,callback_nano,")
        and any(line.strip() for line in lines[1:])
    )


def run_one(
    client: ADBClient, spec: Mapping[str, Any], args: argparse.Namespace,
    run_directory: Path, display_size: tuple[int, int], boot_id: str,
    private_reader: str, expected_player: PlayerIdentity | None,
) -> dict[str, Any]:
    run_id = f"{spec['mode']}-{spec['iterations']}-{spec['repeat']}-{uuid.uuid4().hex[:12]}"
    if not RUN_ID_RE.fullmatch(run_id):
        raise RunnerError("generated run ID is invalid")
    run_directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    capture = CommandCapture()
    expected = {
        "run_id": run_id, "mode": spec["mode"], "worker_mode": spec["worker_mode"],
        "iterations": spec["iterations"], "duration_ms": spec["duration_ms"],
        "warmup_ms": spec["warmup_ms"], "finish_each_frame": spec["finish_each_frame"],
        "gpu_depth_size": args.gpu_depth_size,
        "target_fps": spec.get("target_fps"),
        "target_fps_strategy": spec.get("target_fps_strategy"),
    }
    started = utc_now()
    player_context: dict[str, Any] = {
        "required": bool(args.require_player),
        "presence_source": "host_ps_exact_canonical_executable",
        "expected": expected_player.public_dict() if expected_player else None,
        "host_checks": 0,
        "host_check_interval_seconds": 1.0 if args.require_player else 5.0,
    }
    write_json(run_directory / "player-context.json", player_context)
    before = host_player_status(client.session)
    try:
        if expected_player is not None:
            try:
                current_player = discover_player(
                    client.session, include_hash=True, player_bundle=args.player_bundle,
                )
                player_context["before"] = current_player.public_dict()
                if not expected_player.matches(current_player):
                    raise RunnerError("selected instance display process identity changed before workload")
            except RunnerError as error:
                player_context["before_error"] = redact(str(error))
                if args.require_player:
                    raise
        elif args.require_player:
            raise RunnerError("--require-player could not establish selected instance display process")
        require(client.run(("shell", "am", "force-stop", PROBE_PACKAGE), label="force-stop PerformanceProbe before run", mutating=True, timeout=20, capture=capture), "force-stop PerformanceProbe before run")
        require(client.run(("shell", "dumpsys", "gfxinfo", PROBE_PACKAGE, "reset"), label="reset PerformanceProbe gfxinfo", mutating=True, timeout=30, capture=capture), "reset PerformanceProbe gfxinfo")
        start_args = ["shell", "am", "start", "-W", "-n", PROBE_COMPONENT,
                      "--es", "mode", str(spec["worker_mode"]),
                      "--ei", "iterations", str(spec["iterations"]),
                      "--ei", "duration_ms", str(spec["duration_ms"]),
                      "--ei", "warmup_ms", str(spec["warmup_ms"]),
                      "--es", "run_id", run_id]
        if spec.get("target_fps") is not None:
            start_args += ["--ei", "target_fps", str(spec["target_fps"])]
        if spec.get("target_fps_strategy") is not None:
            start_args += ["--es", "target_fps_strategy", str(spec["target_fps_strategy"])]
        if spec["worker_mode"] == "gpu":
            start_args += ["--ez", "finish_each_frame", "true" if spec["finish_each_frame"] else "false"]
        start = require(client.run(start_args, label="start exact PerformanceProbe component", mutating=True, timeout=30, capture=capture), "start exact PerformanceProbe component")
        if not re.search(r"(?im)^status:\s*ok\s*$", start.stdout):
            raise RunnerError("am start did not report Status: ok")

        # Do not poll the guest private filesystem while the workload is
        # rendering. Every ADB command performs a fence check and the extra
        # root `cat` calls would become an observer load of their own. Keep a
        # cheap host-only liveness/ownership watch during the measured window,
        # then use ADB only in the short result tail.
        tail_start = time.monotonic() + max(0.0, args.warmup + args.duration - 0.5)
        health_interval = 1.0 if args.require_player else 5.0
        next_health_check = time.monotonic()
        while time.monotonic() < tail_start:
            now = time.monotonic()
            if now >= next_health_check:
                current = load_session(client.session.session_file)
                if current.fingerprint() != client.session.fingerprint():
                    raise RunnerError("runtime session changed while workload was running")
                verify_host_process(current)
                if expected_player is not None:
                    try:
                        current_player = discover_player(
                            current, include_hash=False, player_bundle=args.player_bundle,
                        )
                        player_context["host_checks"] += 1
                        player_context["last_host_check"] = current_player.public_dict()
                        if args.require_player and not expected_player.matches(current_player):
                            raise RunnerError("selected instance display process identity changed while workload was running")
                    except RunnerError as error:
                        player_context["last_host_check_error"] = redact(str(error))
                        if args.require_player:
                            raise
                next_health_check = now + health_interval
            time.sleep(min(0.25, max(0.0, tail_start - time.monotonic())))

        deadline = time.monotonic() + 0.5 + POLL_GRACE
        payload, raw = None, ""
        while time.monotonic() < deadline:
            result = read_private_file(
                client, f"files/results-{run_id}.json", capture=capture,
                private_reader=private_reader, label="poll PerformanceProbe result",
            )
            if result.returncode == 0 and result.stdout.strip():
                raw = result.stdout
                try:
                    candidate = json.loads(raw)
                except json.JSONDecodeError:
                    candidate = None
                if isinstance(candidate, dict):
                    if candidate.get("run_id") not in (None, run_id):
                        raise RunnerError("worker result run_id mismatch")
                    if candidate.get("status") == "complete":
                        payload = candidate
                        break
                    if candidate.get("status") not in (None, "running"):
                        raise RunnerError("worker result has a failure status")
            time.sleep(POLL_INTERVAL)
        if payload is None:
            raise RunnerError("worker result did not complete within poll bound")
        validation = validate_worker_result(payload, expected, display_size)
        result_path = run_directory / f"results-{run_id}.json"
        atomic_write(result_path, raw.encode())

        samples_json = read_complete_private_file(
            client, f"files/samples-{run_id}.json", capture=capture,
            private_reader=private_reader,
            label="pull PerformanceProbe raw JSON samples",
            validator=lambda text: _valid_samples_json(text, run_id),
        )
        if len(samples_json.stdout.encode()) > MAX_RESULT_BYTES:
            raise RunnerError("raw JSON samples exceed bound")
        atomic_write(run_directory / f"samples-{run_id}.json", samples_json.stdout.encode())
        samples_csv = read_complete_private_file(
            client, f"files/samples-{run_id}.csv", capture=capture,
            private_reader=private_reader,
            label="pull PerformanceProbe raw CSV samples",
            validator=lambda text: _valid_samples_csv(text, run_id),
        )
        if len(samples_csv.stdout.encode()) > MAX_RESULT_BYTES:
            raise RunnerError("raw CSV samples exceed bound")
        atomic_write(run_directory / f"samples-{run_id}.csv", samples_csv.stdout.encode())

        gfx = require(client.run(("shell", "dumpsys", "gfxinfo", PROBE_PACKAGE, "framestats"), label="capture PerformanceProbe gfxinfo framestats", timeout=30, capture=capture), "capture PerformanceProbe gfxinfo framestats")
        atomic_write(run_directory / "gfxinfo-framestats.txt", gfx.stdout.encode())
        client.verify_fence()
        if expected_player is not None:
            try:
                current_player = discover_player(
                    client.session, include_hash=True, player_bundle=args.player_bundle,
                )
                player_context["after"] = current_player.public_dict()
                if not expected_player.matches(current_player):
                    raise RunnerError("selected instance display process identity changed after workload")
            except RunnerError as error:
                player_context["after_error"] = redact(str(error))
                if args.require_player:
                    raise
        write_json(run_directory / "player-context.json", player_context)
        record = {
            "run_id": run_id, "repeat": spec["repeat"], "mode": spec["mode"],
            "worker_mode": spec["worker_mode"], "iterations": spec["iterations"],
            "finish_each_frame": spec["finish_each_frame"],
            "target_fps": spec.get("target_fps"),
            "target_fps_strategy": spec.get("target_fps_strategy"),
            "requested_duration_ms": spec["duration_ms"], "requested_warmup_ms": spec["warmup_ms"],
            "started_at_utc": started, "finished_at_utc": utc_now(),
            "session_boot_id": boot_id, "session_epoch": client.session.epoch,
            "host_player_status_before": before, "host_player_status_after": host_player_status(client.session),
            "player_context": player_context,
            "raw_result_path": str(result_path),
            "raw_samples_json_path": str(run_directory / f"samples-{run_id}.json"),
            "raw_samples_csv_path": str(run_directory / f"samples-{run_id}.csv"),
            "gfxinfo_framestats_path": str(run_directory / "gfxinfo-framestats.txt"),
            "result": payload, "validation": validation,
            "performance_judgment": "not_evaluated", "status": "complete",
        }
        write_json(run_directory / "run.json", record)
        return record
    except RunnerError as error:
        capture.error(str(error))
        raise
    finally:
        try:
            if client.boot_id == boot_id:
                client.run(("shell", "am", "force-stop", PROBE_PACKAGE), label="force-stop PerformanceProbe after run", mutating=True, timeout=20, capture=capture)
        except RunnerError as error:
            capture.error(f"post-run force-stop: {error}")
        write_json(run_directory / "player-context.json", player_context)
        capture.write_files(run_directory)


def restore_home(client: ADBClient, capture: CommandCapture) -> None:
    require(client.run(("shell", "input", "keyevent", "KEYCODE_HOME"), label="restore Android Home", mutating=True, timeout=20, capture=capture), "restore Android Home")


def uninstall_probe(client: ADBClient, capture: CommandCapture) -> None:
    require(client.run(("uninstall", PROBE_PACKAGE), label="uninstall runner-owned PerformanceProbe", mutating=True, timeout=60, capture=capture), "uninstall runner-owned PerformanceProbe")


def run_live(args: argparse.Namespace) -> int:
    output = args.output.expanduser().resolve()
    output.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    run_root = output.parent / f"{output.stem}.runs"
    run_root.mkdir(parents=True, exist_ok=True, mode=0o700)
    report: dict[str, Any] = {
        "schema": SCHEMA, "status": "running", "started_at_utc": utc_now(),
        "finished_at_utc": None,
        "requested": {
            "duration_seconds": args.duration, "warmup_seconds": args.warmup,
            "repeats": args.repeats, "modes": list(args.modes),
            "gpu_iterations": list(args.gpu_iterations),
            "gpu_depth_size": args.gpu_depth_size,
            "target_fps": args.target_fps,
            "target_fps_strategy": args.target_fps_strategy,
            "async_gpu": bool(args.async_gpu), "async_only": bool(args.async_only),
            "trace": bool(args.trace), "require_player": bool(args.require_player),
        },
        "outcome": {"measurements_completed": False, "performance_judgment": "not_evaluated", "session_constant": False},
        "runs": [], "errors": [],
    }
    client: ADBClient | None = None
    top_capture = CommandCapture()
    installed_here, trace = False, None
    expected_player: PlayerIdentity | None = None
    player_gate_passed: bool | None = None
    report["player_context"] = {
        "required": bool(args.require_player),
        "presence_source": "host_ps_exact_canonical_executable",
        "expected": None,
        "initial": None,
    }
    write_json(output, report)
    try:
        session = load_session(args.session)
        observed_process = verify_host_process(session)
        try:
            expected_player = discover_player(
                session, include_hash=True, player_bundle=args.player_bundle,
            )
            report["player_context"]["expected"] = expected_player.public_dict()
            report["player_context"]["initial"] = expected_player.public_dict()
        except RunnerError as error:
            report["player_context"]["initial_error"] = redact(str(error))
            if args.require_player:
                raise
        client = ADBClient(session)
        boot_id = client.verify_fence()
        require(client.run(("get-state",), label="verify private ADB device state", timeout=20, capture=top_capture), "verify private ADB device state")
        if args.apk is None:
            # An explicit prior-install receipt is enough to identify the APK
            # for a reuse-only run. Convert it into an explicit ownership
            # input before install_or_reuse so an already-installed package is
            # never treated as implicitly owned.
            if args.owned_install_receipt is None:
                raise RunnerError("--apk is required unless --installed-probe-receipt is supplied")
            receipt_path = receipt_path_for(args, output)
            args.owned_install_receipt = receipt_path
            args.apk = apk_path_from_receipt(receipt_path)
        apk = verify_apk(args.apk, session)
        environment = collect_environment(client, top_capture)
        display = environment["guest"]["display_size"]
        display_size = (int(display["width"]), int(display["height"]))
        report.update({
            "session": {**session.public_dict(), "boot_id": boot_id},
            "apk": apk,
            "host_process_identity": {"pid": session.process_id, "command_observed": redact(observed_process)},
            "environment": environment, "host_player_status_before": host_player_status(session),
            "provenance": session_provenance(session),
        })
        package, installed_here, receipt = install_or_reuse(client, apk, args, output, top_capture)
        root_uid = guest_uid(client, top_capture)
        private_reader, reader_preflight = select_private_reader(
            client, root_uid, top_capture,
        )
        report["probe"] = {
            "package": package, "receipt_path": str(receipt),
            "installed_by_this_runner": installed_here, "guest_adbd_uid": root_uid,
            "private_reader": private_reader,
            "private_reader_preflight": reader_preflight,
            "cleanup_requested": bool(args.cleanup_probe),
        }
        write_json(output, report)
        if args.trace:
            trace = PerfettoCapture(client, output.parent, args.duration, top_capture)
            trace.start()
        specs = workload_specs(args)
        for index, spec in enumerate(specs, 1):
            hint = f"{spec['mode']}-{spec['iterations']}-{spec['repeat']}"
            run_dir = run_root / f"{index:03d}-{hint}-{uuid.uuid4().hex[:8]}"
            report["runs"].append(
                run_one(client, spec, args, run_dir, display_size, boot_id, private_reader, expected_player)
            )
            report["progress"] = {"completed": index, "total": len(specs)}
            write_json(output, report)
        if trace:
            report["trace"] = trace.finish()
        restore_capture = CommandCapture()
        restore_home(client, restore_capture)
        top_capture.records.extend(restore_capture.records)
        top_capture.errors.extend(restore_capture.errors)
        cleanup_allowed = installed_here or args.owned_install_receipt is not None
        if args.cleanup_probe and cleanup_allowed:
            uninstall_probe(client, top_capture)
            report["probe"]["cleaned_up"] = True
        elif args.cleanup_probe:
            report["probe"]["cleaned_up"] = False
            report["probe"]["cleanup_reason"] = "reused explicit prior receipt"
        client.verify_fence()
        if expected_player is not None:
            try:
                final_player = discover_player(
                    session, include_hash=True, player_bundle=args.player_bundle,
                )
                report["player_context"]["final"] = final_player.public_dict()
                player_gate_passed = expected_player.matches(final_player)
                if not player_gate_passed:
                    raise RunnerError("selected instance display process identity changed at final gate")
            except RunnerError as error:
                report["player_context"]["final_error"] = redact(str(error))
                if args.require_player:
                    raise
        elif args.require_player:
            raise RunnerError("--require-player could not satisfy final display-process gate")
        report["player_context"]["identity_constant"] = player_gate_passed
        report["host_player_status_after"] = host_player_status(session)
        report["outcome"] = {
            "measurements_completed": len(report["runs"]) == len(specs),
            "performance_judgment": "not_evaluated",
            "session_constant": client.boot_id == boot_id and all(r["session_boot_id"] == boot_id for r in report["runs"]),
            "player_identity_constant": player_gate_passed,
        }
        if not report["outcome"]["measurements_completed"] or not report["outcome"]["session_constant"]:
            raise RunnerError("measurement/session-constant gate failed")
        report["status"], report["finished_at_utc"] = "complete", utc_now()
        write_json(output, report)
        top_capture.write_files(output.parent / f"{output.stem}.commands")
        return 0
    except RunnerError as error:
        report["status"], report["finished_at_utc"] = "failed", utc_now()
        report["errors"].append(redact(str(error)))
        if trace:
            trace.abort()
        if client is not None:
            try:
                cleanup = CommandCapture()
                client.run(("shell", "am", "force-stop", PROBE_PACKAGE), label="failure cleanup force-stop PerformanceProbe", mutating=True, timeout=20, capture=cleanup)
                restore_home(client, cleanup)
                top_capture.records.extend(cleanup.records)
                top_capture.errors.extend(cleanup.errors)
            except RunnerError as cleanup_error:
                report["errors"].append(redact(f"failure cleanup: {cleanup_error}"))
        write_json(output, report)
        top_capture.write_files(output.parent / f"{output.stem}.commands")
        return 2
    finally:
        if trace and trace.process is not None and trace.process.poll() is None:
            trace.abort()


def run_self_test() -> None:
    parser = build_parser()
    default_args = parser.parse_args(["--self-test"])
    assert default_args.require_player is False
    required_args = parser.parse_args(["--require-player", "--self-test"])
    assert required_args.require_player is True
    required_plan = make_plan(required_args)
    assert required_plan["requested"]["require_player"] is True
    with tempfile.TemporaryDirectory(prefix="meomeo-player-bundle-self-test-") as temporary:
        fixture_root = Path(temporary)
        fixture_bundle = fixture_root / "Disposable Player.app"
        fixture_executable = fixture_bundle / "Contents" / "MacOS" / PLAYER_EXECUTABLE_NAME
        fixture_executable.parent.mkdir(parents=True)
        fixture_executable.write_bytes(b"player bundle fixture")
        fixture_executable.chmod(0o755)
        selected_bundle, selected_executable = player_paths(None, fixture_bundle)  # type: ignore[arg-type]
        assert selected_bundle == fixture_bundle.resolve()
        assert selected_executable == fixture_executable.resolve()
        try:
            player_paths(None, Path("relative.app"))  # type: ignore[arg-type]
        except RunnerError as error:
            assert "absolute path" in str(error)
        else:
            raise AssertionError("relative player bundle path was accepted")
        try:
            player_paths(None, fixture_root / "missing.app")  # type: ignore[arg-type]
        except RunnerError as error:
            assert "does not exist" in str(error)
        else:
            raise AssertionError("missing player bundle was accepted")
        malformed_bundle = fixture_root / "Malformed.app"
        malformed_bundle.mkdir()
        try:
            player_paths(None, malformed_bundle)  # type: ignore[arg-type]
        except RunnerError as error:
            assert "path mismatch" in str(error)
        else:
            raise AssertionError("malformed player bundle was accepted")
        outside_executable = fixture_root / PLAYER_EXECUTABLE_NAME
        outside_executable.write_bytes(b"outside fixture executable")
        outside_executable.chmod(0o755)
        escaped_bundle = fixture_root / "Escaped.app"
        escaped_executable = escaped_bundle / "Contents" / "MacOS" / PLAYER_EXECUTABLE_NAME
        escaped_executable.parent.mkdir(parents=True)
        escaped_executable.symlink_to(outside_executable)
        try:
            player_paths(None, escaped_bundle)  # type: ignore[arg-type]
        except RunnerError as error:
            assert "resolves outside" in str(error)
        else:
            raise AssertionError("bundle with escaped executable was accepted")
    class PreflightClient:
        def __init__(self, provider: CommandResult, run_as: CommandResult) -> None:
            self.provider = provider
            self.run_as = run_as
            self.calls: list[tuple[str, ...]] = []

        def run(self, argv: tuple[str, ...], **kwargs: Any) -> CommandResult:
            self.calls.append(argv)
            return self.provider if argv[1] == "content" else self.run_as

    provider_probe = PreflightClient(
        CommandResult(
            ("shell", "content", "query"), 0,
            "Row: 0 capable=1, package=" + PROBE_PACKAGE
            + ", uid=2000, schema=meomeoplayer.performance-probe-provider.v1\n",
            "", utc_now(), utc_now(),
        ),
        CommandResult(("exec-out", "run-as"), 0, "uid=10000(u0_a123)\n", "", utc_now(), utc_now()),
    )
    selected_reader, _ = select_private_reader(
        provider_probe, 2000, CommandCapture()
    )
    assert selected_reader == PRIVATE_READER_PROVIDER
    fallback_probe = PreflightClient(
        CommandResult(("shell", "content", "query"), 1, "", "Unknown URI\n", utc_now(), utc_now()),
        CommandResult(("exec-out", "run-as"), 0, "uid=10000(u0_a123)\n", "", utc_now(), utc_now()),
    )
    selected_reader, _ = select_private_reader(
        fallback_probe, 2000, CommandCapture()
    )
    assert selected_reader == PRIVATE_READER_RUN_AS
    failed_probe = PreflightClient(
        CommandResult(("shell", "content", "query"), 1, "", "Unknown URI\n", utc_now(), utc_now()),
        CommandResult(("exec-out", "run-as"), 0, "run-as: package not debuggable\n", "", utc_now(), utc_now()),
    )
    try:
        select_private_reader(failed_probe, 2000, CommandCapture())
    except RunnerError as error:
        assert "preflight before workload" in str(error)
        assert "files/results-" not in " ".join(" ".join(call) for call in failed_probe.calls)
    else:
        raise AssertionError("non-debuggable run-as failure reached workload reader")
    player_executable = Path(
        "/Users/test/Library/Application Support/MeoMeoPlayer/Instances/"
        "d53b5e9d-2953-4c9f-aab0-2b74824b9e73/MeoMeo Android Device.app/"
        "Contents/MacOS/MeoMeoPlayer"
    )
    player_rows = parse_player_process_rows(
        " 93368 1 Mon Oct 19 16:01:31 2026 " + str(player_executable) + "\n"
        " 93369 1 Mon Oct 19 16:01:31 2026 " + str(player_executable) + "-replaced\n"
        " 93370 1 Mon Oct 19 16:01:31 2026 /usr/bin/other\n",
        player_executable,
    )
    assert len(player_rows) == 1
    assert player_rows[0].pid == 93368
    assert player_rows[0].start_time == "Mon Oct 19 16:01:31 2026"
    stable_player = dataclasses.replace(player_rows[0], executable_sha256="a" * 64)
    assert stable_player.matches(dataclasses.replace(stable_player, observed_at_utc="later"))
    assert not stable_player.matches(dataclasses.replace(stable_player, pid=93369))
    assert not stable_player.matches(dataclasses.replace(stable_player, executable_sha256="b" * 64))
    installed_path = (
        "package:/data/app/~~bHTyUQ4xkCVRgZkH7kpNIA==/"
        "dev.meomeoplayer.performanceprobe-tYo1SyWATJLmANJHeRqGRg==/base.apk"
    )
    assert parse_code_paths(installed_path) == [installed_path[8:]]
    assert parse_code_paths("package:/data/app/valid path/base.apk") == []
    assert parse_code_paths("package:--no-preserve-data") == []
    args = parser.parse_args([
        "--duration", "30", "--warmup", "5", "--repeats", "3",
        "--modes", "scroll,gpu", "--gpu-iterations", "0,32,128,512",
        "--async-gpu", "--self-test",
    ])
    assert args.modes == ("scroll", "gpu")
    assert args.gpu_iterations == (0, 32, 128, 512)
    assert len(workload_specs(args)) == 27
    assert args.gpu_depth_size is None
    strategy_args = parser.parse_args([
        "--modes", "gpu", "--gpu-iterations", "32", "--target-fps", "240",
        "--target-fps-strategy", "reapply-after-first-swap", "--self-test",
    ])
    assert strategy_args.target_fps_strategy == "reapply-after-first-swap"
    assert workload_specs(strategy_args)[0]["target_fps_strategy"] == "reapply-after-first-swap"
    assert parse_target_fps_strategy("INITIAL") == "initial"
    try:
        parse_target_fps_strategy("every-frame")
    except argparse.ArgumentTypeError:
        pass
    else:
        raise AssertionError("unsupported target-fps strategy was accepted")
    async_only = parser.parse_args([
        "--modes", "gpu", "--gpu-iterations", "32,128",
        "--async-gpu", "--async-only", "--self-test",
    ])
    assert len(workload_specs(async_only)) == 6
    base = {
        "schema_version": 1, "status": "complete",
        "run_id": "scroll-0-1-test", "mode": "scroll", "iterations": 0,
        "requested_warmup_ms": 5000, "requested_duration_ms": 30000,
        "actual_elapsed_ms": 35000, "surface": {"width": 0, "height": 0},
        "counts": {"frame_metrics_measured": 1},
        "scope": {
            "frame_metrics": "Window FrameMetrics callbacks; not a GLES measurement",
            "frame_metrics_is_present_measurement": False,
            "choreographer_intervals": "Callback cadence only; not presented-frame proof",
        },
        "files": {
            "private_app_files_only": True,
            "raw_samples_json": "samples-scroll-0-1-test.json",
            "raw_samples_csv": "samples-scroll-0-1-test.csv",
        },
    }
    checked = validate_worker_result(base, {
        "run_id": "scroll-0-1-test", "mode": "scroll", "worker_mode": "scroll",
        "iterations": 0, "duration_ms": 30000, "warmup_ms": 5000,
    }, (1600, 900))
    assert checked["render_size_source"] == "adb.wm.size"
    gpu_payload = dict(base)
    gpu_payload.update({
        "run_id": "gpu-32-1-test", "mode": "gpu", "iterations": 32,
        "finish_each_frame": True,
        "counts": {"draw_completion_measured": 1},
        "surface": {"width": 1600, "height": 900},
        "egl_config": {
            "red_size": 8, "green_size": 8, "blue_size": 8, "alpha_size": 8,
            "depth_size": 24, "stencil_size": 0, "samples": 0, "sample_buffers": 0,
        },
        "gl": {"renderer": "Android Emulator OpenGL ES Translator"},
        "files": {
            "private_app_files_only": True,
            "raw_samples_json": "samples-gpu-32-1-test.json",
            "raw_samples_csv": "samples-gpu-32-1-test.csv",
        },
    })
    checked_gpu = validate_worker_result(gpu_payload, {
        "run_id": "gpu-32-1-test", "mode": "gpu", "worker_mode": "gpu",
        "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
        "finish_each_frame": True,
    })
    assert checked_gpu["egl_depth_size"] == 24
    try:
        validate_worker_result(gpu_payload, {
            "run_id": "gpu-32-1-test", "mode": "gpu", "worker_mode": "gpu",
            "iterations": 32, "duration_ms": 30000, "warmup_ms": 5000,
            "finish_each_frame": True, "gpu_depth_size": 0,
        })
    except RunnerError:
        pass
    else:
        raise AssertionError("explicit GPU depth assertion was not enforced")
    config = perfetto_config(30)
    assert "size_kb: 16384" in config
    assert "android.surfaceflinger.frametimeline" in config
    assert f'atrace_apps: "{PROBE_PACKAGE}"' in config
    print("run-performance-workloads.py self-test: PASS")


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        validate_arguments(args, parser)
        if args.self_test:
            run_self_test()
            return 0
        if not args.live:
            print(json.dumps(make_plan(args), indent=2, sort_keys=True))
            return 0
        return run_live(args)
    except RunnerError as error:
        print(f"run-performance-workloads: {redact(error)}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())

