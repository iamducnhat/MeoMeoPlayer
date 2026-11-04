#!/usr/bin/env python3
"""Measure the owned MeoMeoPlayer display bridge without touching Android input.

The benchmark attaches to one exact ``session.json`` record, verifies its
recorded emulator PID and matching ``pid_<PID>.ini`` discovery file, then
launches a short-lived RuntimeBridge child. The child is the only process that
talks gRPC to the guest. The benchmark sends only the display ACK required by
the MMAP protocol and a final bridge ``stop`` command; it never calls ADB,
resets userdata, sends touch/key/text input, or writes screenshots.

The default run measures ten seconds after a two-second warmup. ``mmap`` uses
the private transient file-backed transport and measures the shared-buffer
metadata-to-copy/ACK stages. ``pipe`` measures the existing framed RGBA path.
``both`` runs them sequentially against the same already-running guest.

The reported FPS is screenshot-header arrival throughput. It is not the
guest's display refresh rate, game/render FPS, input-to-photon latency, or
Play Integrity behavior. The temporary MMAP file is removed before the run
ends; only the JSON diagnostic is retained.
"""

from __future__ import annotations

import argparse
import json
import mmap
import os
import pathlib
import platform
import re
import select
import subprocess
import sys
import tempfile
import time
import uuid
from collections import Counter
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any


ROOT = pathlib.Path(__file__).resolve().parents[1]
RUNTIME_BRIDGE = ROOT / "RuntimeBridge" / "runtime_bridge.py"
DEFAULT_SESSION = pathlib.Path(
    os.path.expanduser(
        "~/Library/Application Support/MeoMeoPlayer/Runtime/instances/"
        "9078FD8A-507F-43B3-80A0-74912EF8BD02/runtime/session.json"
    )
)
DEFAULT_OUTPUT = ROOT / "output/native/display-benchmark.json"
MAX_HEADER_BYTES = 1 * 1024 * 1024
MAX_PAYLOAD_BYTES = 256 * 1024 * 1024
MAX_DIMENSION = 8192
DEFAULT_WARMUP_SECONDS = 2.0
DEFAULT_MEASURE_SECONDS = 10.0
DEFAULT_CONNECT_TIMEOUT = 10.0


class BenchmarkError(RuntimeError):
    """A safe, user-facing benchmark failure without credentials."""


def monotonic_ns() -> int:
    return time.monotonic_ns()


def redact(text: str) -> str:
    """Remove credential-looking values from child diagnostics."""

    value = str(text)
    value = re.sub(
        r"(?i)(authorization\s*[:=]\s*(?:bearer|basic)\s+)[^\s,;]+",
        r"\1<redacted>",
        value,
    )
    value = re.sub(r"(?i)(grpc\.token\s*[=:]\s*)[^\s\r\n]+", r"\1<redacted>", value)
    value = re.sub(r"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}", "<redacted>", value)
    return value[:2_000]


@dataclass(frozen=True)
class OwnedSession:
    session_file: pathlib.Path
    process_id: int
    grpc_port: int
    avd_name: str
    device_id: str
    epoch: str
    discovery_file: pathlib.Path


def load_owned_session(path: pathlib.Path) -> OwnedSession:
    try:
        root = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise BenchmarkError("could not read the selected session metadata") from error
    if not isinstance(root, dict):
        raise BenchmarkError("session.json is not an object")
    nested = root.get("session")
    if not isinstance(nested, dict):
        raise BenchmarkError("session.json has no nested live session record")
    try:
        process_id = int(nested["processID"])
        grpc_port = int(nested["grpcPort"])
        avd_name = str(root["avdName"])
        device_id = str(nested["deviceID"])
        epoch = str(nested["epoch"])
    except (KeyError, TypeError, ValueError) as error:
        raise BenchmarkError("session.json is missing its process, port, or device identity") from error
    if process_id <= 0 or not (1 <= grpc_port <= 65_535) or not avd_name or not device_id:
        raise BenchmarkError("session.json contains invalid live-session identity")

    caches = pathlib.Path.home() / "Library/Caches/TemporaryItems/avd/running"
    discovery = caches / f"pid_{process_id}.ini"
    if discovery.name != f"pid_{process_id}.ini":  # defensive exact-PID guard
        raise BenchmarkError("discovery path did not resolve to the recorded PID")
    return OwnedSession(
        session_file=path,
        process_id=process_id,
        grpc_port=grpc_port,
        avd_name=avd_name,
        device_id=device_id,
        epoch=epoch,
        discovery_file=discovery,
    )


def verify_owned_process(session: OwnedSession) -> None:
    try:
        os.kill(session.process_id, 0)
    except (OSError, ProcessLookupError) as error:
        raise BenchmarkError("the recorded emulator process is not alive") from error
    try:
        result = subprocess.run(
            ["ps", "-p", str(session.process_id), "-o", "command="],
            capture_output=True,
            text=True,
            check=False,
            timeout=3,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise BenchmarkError("could not inspect the recorded emulator process") from error
    command = result.stdout.strip()
    # The command line is used only as an ownership fence. It is never put in
    # the report because an emulator command can contain sensitive arguments.
    grpc_argument = re.search(rf"(?:^|\s)-grpc(?:=|\s+){session.grpc_port}(?:\s|$)", command)
    if not command or session.avd_name not in command or grpc_argument is None:
        raise BenchmarkError("recorded PID does not match the selected MeoMeoPlayer AVD and gRPC port")


def verify_discovery_file(session: OwnedSession) -> None:
    if not session.discovery_file.is_file() or session.discovery_file.name != f"pid_{session.process_id}.ini":
        raise BenchmarkError("the exact PID gRPC discovery file is missing")
    port_value: str | None = None
    token_present = False
    try:
        for raw_line in session.discovery_file.read_text(encoding="utf-8").splitlines():
            key, separator, value = raw_line.partition("=")
            if not separator:
                continue
            key = key.strip().lower()
            value = value.strip()
            if key == "grpc.port":
                port_value = value
            elif key == "grpc.token":
                # Keep only the fact that a credential is present. The token
                # is intentionally never retained after this check, logged,
                # or serialized.
                token_present = bool(value)
    except (OSError, UnicodeError) as error:
        raise BenchmarkError("could not read the exact PID discovery file") from error
    if port_value != str(session.grpc_port) or not token_present:
        raise BenchmarkError("the exact PID discovery file does not match the session gRPC port")


def choose_python() -> pathlib.Path:
    candidates: list[pathlib.Path] = []
    override = os.environ.get("ORBIT_RUNTIME_PYTHON")
    if override:
        candidates.append(pathlib.Path(override).expanduser())
    candidates.extend(
        [
            ROOT / "RuntimeBridge/python/bin/python3.13",
            ROOT / "RuntimeBridge/.runtime-venv/bin/python",
            pathlib.Path("/opt/homebrew/bin/python3"),
            pathlib.Path("/usr/local/bin/python3"),
            pathlib.Path(sys.executable),
        ]
    )
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    raise BenchmarkError("no executable Python runtime was found for RuntimeBridge")


@dataclass
class BridgePacket:
    header: dict[str, Any]
    payload: bytes
    header_at_ns: int
    complete_at_ns: int
    wire_header_bytes: int


class FramedReader:
    """Incremental parser for RuntimeBridge's length-prefixed stdout."""

    def __init__(self) -> None:
        self.buffer = bytearray()
        self.pending_header: dict[str, Any] | None = None
        self.pending_payload_length = 0
        self.pending_header_at_ns = 0
        self.pending_wire_header_bytes = 0

    def feed(self, data: bytes) -> None:
        self.buffer.extend(data)

    def pop(self) -> BridgePacket | None:
        if self.pending_header is None:
            if len(self.buffer) < 4:
                return None
            header_length = int.from_bytes(self.buffer[:4], "big")
            if header_length <= 0 or header_length > MAX_HEADER_BYTES:
                raise BenchmarkError("RuntimeBridge sent an invalid header length")
            if len(self.buffer) < 4 + header_length:
                return None
            del self.buffer[:4]
            raw_header = bytes(self.buffer[:header_length])
            del self.buffer[:header_length]
            try:
                header = json.loads(raw_header.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as error:
                raise BenchmarkError("RuntimeBridge sent invalid JSON metadata") from error
            if not isinstance(header, dict):
                raise BenchmarkError("RuntimeBridge metadata is not an object")
            try:
                payload_length = int(header.get("payload_length", 0) or 0)
            except (TypeError, ValueError) as error:
                raise BenchmarkError("RuntimeBridge sent an invalid payload length") from error
            if payload_length < 0 or payload_length > MAX_PAYLOAD_BYTES:
                raise BenchmarkError("RuntimeBridge payload exceeds the benchmark bound")
            self.pending_header = header
            self.pending_payload_length = payload_length
            self.pending_header_at_ns = monotonic_ns()
            self.pending_wire_header_bytes = 4 + header_length

        if len(self.buffer) < self.pending_payload_length:
            return None
        payload_length = self.pending_payload_length
        payload = bytes(self.buffer[:payload_length])
        del self.buffer[:payload_length]
        packet = BridgePacket(
            header=self.pending_header,
            payload=payload,
            header_at_ns=self.pending_header_at_ns,
            complete_at_ns=monotonic_ns(),
            wire_header_bytes=self.pending_wire_header_bytes,
        )
        self.pending_header = None
        self.pending_payload_length = 0
        self.pending_header_at_ns = 0
        self.pending_wire_header_bytes = 0
        return packet


class TransientMMap:
    """Private mapped buffer used only for this diagnostic process."""

    def __init__(self) -> None:
        self.directory = pathlib.Path(tempfile.mkdtemp(prefix="meomeoplayer-display-benchmark-"))
        os.chmod(self.directory, 0o700)
        self.path = self.directory / "shared-frame-buffer"
        self.capacity = MAX_PAYLOAD_BYTES
        descriptor = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            os.fchmod(descriptor, 0o600)
            os.ftruncate(descriptor, self.capacity)
            self.handle = os.fdopen(descriptor, "r+b", buffering=0)
        except BaseException:
            os.close(descriptor)
            self.close()
            raise
        try:
            self.mapping = mmap.mmap(self.handle.fileno(), self.capacity, access=mmap.ACCESS_READ)
        except BaseException:
            self.handle.close()
            self.handle = None
            self.path.unlink(missing_ok=True)
            self.directory.rmdir()
            raise

    def copy(self, width: int, height: int) -> tuple[bytes, float]:
        if width <= 0 or height <= 0 or width > MAX_DIMENSION or height > MAX_DIMENSION:
            raise BenchmarkError("MMAP frame dimensions are outside the benchmark bound")
        expected = width * height * 4
        if expected > self.capacity:
            raise BenchmarkError("MMAP frame exceeds the benchmark byte bound")
        started = monotonic_ns()
        copied = self.mapping[:expected]
        elapsed_ms = (monotonic_ns() - started) / 1_000_000
        if len(copied) != expected:
            raise BenchmarkError("MMAP copy returned fewer bytes than the frame metadata")
        return copied, elapsed_ms

    def close(self) -> None:
        mapping = getattr(self, "mapping", None)
        if mapping is not None:
            try:
                mapping.close()
            except (BufferError, OSError):
                pass
            self.mapping = None
        handle = getattr(self, "handle", None)
        if handle is not None:
            try:
                handle.close()
            except OSError:
                pass
            self.handle = None
        try:
            self.path.unlink(missing_ok=True)
            self.directory.rmdir()
        except OSError:
            pass


def percentile(values: list[float], percent: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    position = (len(ordered) - 1) * percent / 100
    lower = int(position)
    upper = min(lower + 1, len(ordered) - 1)
    fraction = position - lower
    return ordered[lower] + (ordered[upper] - ordered[lower]) * fraction


def stats(values: list[float]) -> dict[str, float | int | None]:
    if not values:
        return {"count": 0, "min_ms": None, "p50_ms": None, "p95_ms": None, "mean_ms": None, "max_ms": None}
    return {
        "count": len(values),
        "min_ms": round(min(values), 3),
        "p50_ms": round(percentile(values, 50) or 0, 3),
        "p95_ms": round(percentile(values, 95) or 0, 3),
        "mean_ms": round(sum(values) / len(values), 3),
        "max_ms": round(max(values), 3),
    }


def rate(times_ns: list[int]) -> float | None:
    if len(times_ns) < 2:
        return None
    span = (times_ns[-1] - times_ns[0]) / 1_000_000_000
    if span <= 0:
        return None
    return round((len(times_ns) - 1) / span, 3)


def safe_dimensions(header: dict[str, Any]) -> tuple[int, int]:
    try:
        width = int(header.get("width", 0) or 0)
        height = int(header.get("height", 0) or 0)
    except (TypeError, ValueError) as error:
        raise BenchmarkError("RuntimeBridge sent non-integer frame dimensions") from error
    if width <= 0 or height <= 0 or width > MAX_DIMENSION or height > MAX_DIMENSION:
        raise BenchmarkError("RuntimeBridge sent frame dimensions outside the benchmark bound")
    if width * height * 4 > MAX_PAYLOAD_BYTES:
        raise BenchmarkError("RuntimeBridge sent a frame above the benchmark byte bound")
    return width, height


@dataclass
class RunCollector:
    requested_transport: str
    started_at_ns: int
    warmup_seconds: float
    measure_seconds: float
    first_frame_at_ns: int | None = None
    warmup_until_ns: int | None = None
    measure_until_ns: int | None = None
    all_frame_count: int = 0
    warmup_frame_count: int = 0
    measured_header_times: list[int] = field(default_factory=list)
    measured_complete_times: list[int] = field(default_factory=list)
    mmap_copy_ms: list[float] = field(default_factory=list)
    mmap_header_to_ack_ms: list[float] = field(default_factory=list)
    pipe_header_to_complete_ms: list[float] = field(default_factory=list)
    measured_wire_header_bytes: int = 0
    measured_wire_payload_bytes: int = 0
    total_wire_header_bytes: int = 0
    total_wire_payload_bytes: int = 0
    dimensions: set[tuple[int, int]] = field(default_factory=set)
    transports: Counter[str] = field(default_factory=Counter)
    status_counts: Counter[str] = field(default_factory=Counter)
    ack_count: int = 0
    invalid_mmap_count: int = 0
    last_mmap_sequence: int | None = None
    startup_to_first_ms: float | None = None

    def begin_frame(self, header_at_ns: int) -> None:
        if self.first_frame_at_ns is None:
            self.first_frame_at_ns = header_at_ns
            self.warmup_until_ns = header_at_ns + int(self.warmup_seconds * 1_000_000_000)
            self.measure_until_ns = self.warmup_until_ns + int(self.measure_seconds * 1_000_000_000)
            self.startup_to_first_ms = (header_at_ns - self.started_at_ns) / 1_000_000

    def record(
        self,
        packet: BridgePacket,
        transport: str,
        complete_at_ns: int,
        copy_ms: float | None,
        ack_ms: float | None,
    ) -> None:
        self.all_frame_count += 1
        self.transports[transport] += 1
        self.total_wire_header_bytes += packet.wire_header_bytes
        self.total_wire_payload_bytes += len(packet.payload)
        width, height = safe_dimensions(packet.header)
        self.dimensions.add((width, height))
        if self.warmup_until_ns is None or packet.header_at_ns < self.warmup_until_ns:
            self.warmup_frame_count += 1
            return
        self.measured_header_times.append(packet.header_at_ns)
        self.measured_complete_times.append(complete_at_ns)
        self.measured_wire_header_bytes += packet.wire_header_bytes
        self.measured_wire_payload_bytes += len(packet.payload)
        if copy_ms is not None:
            self.mmap_copy_ms.append(copy_ms)
        if ack_ms is not None:
            self.mmap_header_to_ack_ms.append(ack_ms)
        if transport == "pipe":
            self.pipe_header_to_complete_ms.append((complete_at_ns - packet.header_at_ns) / 1_000_000)

    def report(self, process_returncode: int | None, stderr: str) -> dict[str, Any]:
        measured_elapsed = None
        if len(self.measured_header_times) >= 2:
            measured_elapsed = (self.measured_header_times[-1] - self.measured_header_times[0]) / 1_000_000_000
        return {
            "requested_transport": self.requested_transport,
            "observed_transports": dict(sorted(self.transports.items())),
            "process": {"returncode": process_returncode, "stderr_tail": redact(stderr)},
            "frames": {
                "total": self.all_frame_count,
                "warmup": self.warmup_frame_count,
                "measured": len(self.measured_header_times),
                "invalid_mmap": self.invalid_mmap_count,
            },
            "dimensions": [{"width": width, "height": height} for width, height in sorted(self.dimensions)],
            "window": {
                "target_warmup_seconds": self.warmup_seconds,
                "target_measure_seconds": self.measure_seconds,
                "first_frame_after_start_ms": round(self.startup_to_first_ms, 3) if self.startup_to_first_ms is not None else None,
                "measured_header_span_seconds": round(measured_elapsed, 3) if measured_elapsed is not None else None,
            },
            "throughput": {
                "header_arrival_fps": rate(self.measured_header_times),
                "frame_complete_fps": rate(self.measured_complete_times),
                "guest_display_refresh_fps": None,
                "game_render_fps": None,
            },
            "pipeline_timing": {
                "mmap_copy": stats(self.mmap_copy_ms),
                "mmap_header_to_ack": stats(self.mmap_header_to_ack_ms),
                "pipe_header_to_payload_complete": stats(self.pipe_header_to_complete_ms),
            },
            "bytes": {
                "total_wire_header": self.total_wire_header_bytes,
                "total_wire_payload": self.total_wire_payload_bytes,
                "measured_wire_header": self.measured_wire_header_bytes,
                "measured_wire_payload": self.measured_wire_payload_bytes,
                "mmap_ack_count": self.ack_count,
            },
            "status_counts": dict(sorted(self.status_counts.items())),
            "interpretation": (
                "FPS is RuntimeBridge screenshot-header arrival throughput. "
                "It does not measure guest display refresh, game render FPS, or input-to-photon latency."
            ),
        }

def send_line(process: subprocess.Popen[bytes], command: dict[str, Any]) -> tuple[int, int]:
    if process.stdin is None:
        raise BenchmarkError("RuntimeBridge stdin is unavailable")
    encoded = (json.dumps(command, separators=(",", ":")) + "\n").encode("utf-8")
    started = monotonic_ns()
    try:
        process.stdin.write(encoded)
        process.stdin.flush()
    except (BrokenPipeError, OSError) as error:
        raise BenchmarkError("RuntimeBridge stdin closed during the benchmark") from error
    return started, monotonic_ns()


def drain_stderr(process: subprocess.Popen[bytes], sink: bytearray) -> bool:
    """Drain currently available diagnostics and report whether the pipe EOF'd."""

    if process.stderr is None:
        return True
    reached_eof = False
    try:
        while True:
            chunk = os.read(process.stderr.fileno(), 16_384)
            if not chunk:
                reached_eof = True
                break
            if len(sink) < 32_768:
                sink.extend(chunk[: 32_768 - len(sink)])
    except (BlockingIOError, OSError):
        pass
    return reached_eof


def run_transport(
    session: OwnedSession,
    requested_transport: str,
    warmup_seconds: float,
    measure_seconds: float,
    connect_timeout: float,
) -> dict[str, Any]:
    mmap_buffer: TransientMMap | None = None
    if requested_transport == "mmap":
        try:
            mmap_buffer = TransientMMap()
        except (OSError, ValueError) as error:
            raise BenchmarkError("could not create the transient private MMAP buffer") from error

    command = [
        str(choose_python()),
        str(RUNTIME_BRIDGE),
        "--grpc-port", str(session.grpc_port),
        "--token-file", str(session.discovery_file),
        "--session", f"display-benchmark-{os.getpid()}-{uuid.uuid4().hex}",
        "--transport", requested_transport,
        "--connect-timeout", str(connect_timeout),
    ]
    if mmap_buffer is not None:
        command += [
            "--mmap-path", str(mmap_buffer.path),
            "--mmap-fps", "60",
            "--mmap-ack-timeout", "1.5",
            "--mmap-rpc-timeout", "2",
        ]

    env = os.environ.copy()
    env["PYTHONUNBUFFERED"] = "1"
    process = subprocess.Popen(
        command,
        cwd=RUNTIME_BRIDGE.parent,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        close_fds=True,
    )
    started_at_ns = monotonic_ns()
    collector = RunCollector(
        requested_transport=requested_transport,
        started_at_ns=started_at_ns,
        warmup_seconds=warmup_seconds,
        measure_seconds=measure_seconds,
    )
    reader = FramedReader()
    stderr_bytes = bytearray()
    assert process.stdout is not None and process.stderr is not None
    stdout_fd = process.stdout.fileno()
    stderr_fd = process.stderr.fileno()
    os.set_blocking(stdout_fd, False)
    os.set_blocking(stderr_fd, False)
    open_fds = {stdout_fd, stderr_fd}
    hard_deadline_ns = started_at_ns + int(max(30.0, warmup_seconds + measure_seconds + 20.0) * 1_000_000_000)
    stop_requested = False

    def process_packet(packet: BridgePacket) -> None:
        header = packet.header
        kind = str(header.get("type", ""))
        if kind == "status":
            collector.status_counts[str(header.get("status", "unknown"))] += 1
            return
        if kind != "frame":
            return
        collector.begin_frame(packet.header_at_ns)
        transport = str(header.get("transport") or "pipe").lower()
        if transport == "mmap":
            if packet.payload:
                collector.invalid_mmap_count += 1
                return
            width, height = safe_dimensions(header)
            sequence = int(header.get("seq", -1) or -1)
            if sequence < 0 or (collector.last_mmap_sequence is not None and sequence <= collector.last_mmap_sequence):
                collector.invalid_mmap_count += 1
                return
            if mmap_buffer is None:
                collector.invalid_mmap_count += 1
                return
            copied, copy_ms = mmap_buffer.copy(width, height)
            # Sample alpha bytes only; a full pixel scan would add a second
            # measurement workload at 60 FPS. The transport already validates
            # the exact byte count above.
            if copied and len(copied) >= 4 and not any(copied[index] for index in range(3, min(len(copied), 4 * 32), 4)):
                collector.invalid_mmap_count += 1
                return
            ack_started, ack_finished = send_line(process, {"type": "frame-consumed", "seq": sequence})
            collector.last_mmap_sequence = sequence
            collector.ack_count += 1
            collector.record(
                packet,
                transport="mmap",
                complete_at_ns=ack_finished,
                copy_ms=copy_ms,
                ack_ms=(ack_finished - packet.header_at_ns) / 1_000_000,
            )
            # Keep the write duration available through the header-to-ACK
            # stage without pretending it is a render or RPC latency.
            _ = ack_started
            return

        if transport != "pipe":
            collector.invalid_mmap_count += 1
            return
        width, height = safe_dimensions(header)
        if len(packet.payload) != width * height * 4:
            raise BenchmarkError("pipe frame payload length does not match RGBA dimensions")
        collector.record(
            packet,
            transport="pipe",
            complete_at_ns=packet.complete_at_ns,
            copy_ms=None,
            ack_ms=None,
        )

    try:
        while monotonic_ns() < hard_deadline_ns:
            now_ns = monotonic_ns()
            if collector.measure_until_ns is not None and now_ns >= collector.measure_until_ns:
                break
            if process.poll() is not None and not open_fds:
                break
            timeout_ns = 250_000_000
            if collector.measure_until_ns is not None:
                timeout_ns = min(timeout_ns, max(1, collector.measure_until_ns - now_ns))
            ready, _, _ = select.select(list(open_fds), [], [], timeout_ns / 1_000_000_000)
            if not ready:
                if stderr_fd in open_fds and drain_stderr(process, stderr_bytes):
                    open_fds.discard(stderr_fd)
                if process.poll() is not None and collector.first_frame_at_ns is None:
                    break
                continue
            for fd in ready:
                if fd == stderr_fd:
                    if drain_stderr(process, stderr_bytes):
                        open_fds.discard(stderr_fd)
                    continue
                try:
                    data = os.read(stdout_fd, 65_536)
                except BlockingIOError:
                    continue
                if not data:
                    open_fds.discard(stdout_fd)
                    continue
                reader.feed(data)
                while True:
                    packet = reader.pop()
                    if packet is None:
                        break
                    process_packet(packet)
                    if collector.measure_until_ns is not None and monotonic_ns() >= collector.measure_until_ns:
                        stop_requested = True
                        break
                if stop_requested:
                    break
            if stop_requested:
                break
        if collector.first_frame_at_ns is None:
            diagnostic = redact(stderr_bytes.decode("utf-8", "replace"))
            raise BenchmarkError(
                "RuntimeBridge produced no display frame"
                + (f": {diagnostic}" if diagnostic else "")
            )
    finally:
        try:
            if process.poll() is None:
                try:
                    send_line(process, {"type": "stop"})
                except BenchmarkError:
                    pass
        finally:
            if process.stdin is not None:
                try:
                    process.stdin.close()
                except OSError:
                    pass
            try:
                process.wait(timeout=4)
            except subprocess.TimeoutExpired:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=2)
            drain_stderr(process, stderr_bytes)
            if mmap_buffer is not None:
                mmap_buffer.close()

    return collector.report(process.returncode, stderr_bytes.decode("utf-8", "replace"))


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", type=pathlib.Path, default=DEFAULT_SESSION)
    parser.add_argument("--transport", choices=("mmap", "pipe", "both"), default="mmap")
    parser.add_argument("--warmup-seconds", type=float, default=DEFAULT_WARMUP_SECONDS)
    parser.add_argument("--measure-seconds", type=float, default=DEFAULT_MEASURE_SECONDS)
    parser.add_argument("--connect-timeout", type=float, default=DEFAULT_CONNECT_TIMEOUT)
    parser.add_argument("--output", type=pathlib.Path, default=DEFAULT_OUTPUT)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.warmup_seconds < 0 or args.warmup_seconds > 60:
        raise SystemExit("--warmup-seconds must be between 0 and 60")
    if args.measure_seconds <= 0 or args.measure_seconds > 120:
        raise SystemExit("--measure-seconds must be between 0 and 120")
    if args.connect_timeout <= 0 or args.connect_timeout > 60:
        raise SystemExit("--connect-timeout must be between 0 and 60")
    session = load_owned_session(args.session.expanduser().resolve())
    verify_owned_process(session)
    verify_discovery_file(session)
    benchmark_started_at_utc = datetime.now(timezone.utc).isoformat()
    transports = ("mmap", "pipe") if args.transport == "both" else (args.transport,)
    runs = [
        run_transport(
            session,
            transport,
            args.warmup_seconds,
            args.measure_seconds,
            args.connect_timeout,
        )
        for transport in transports
    ]
    report: dict[str, Any] = {
        "benchmark": "meomeoplayer-display",
        "schema_version": 1,
        "started_at_utc": benchmark_started_at_utc,
        "machine": {"architecture": platform.machine(), "platform": platform.platform()},
        "session": {
            "session_file": session.session_file.name,
            "avd_name": session.avd_name,
            "device_id": session.device_id,
            "process_id": session.process_id,
            "grpc_port": session.grpc_port,
            "epoch": session.epoch,
            "discovery_file": session.discovery_file.name,
        },
        "configuration": {
            "transport": args.transport,
            "warmup_seconds": args.warmup_seconds,
            "measure_seconds": args.measure_seconds,
            "mmap_capacity_bytes": MAX_PAYLOAD_BYTES,
            "guest_input_sent": False,
            "adb_used": False,
        },
        "runs": runs,
        "limitations": [
            "Frame FPS is screenshot-header arrival throughput measured at RuntimeBridge stdout.",
            "Guest display refresh, game render FPS, input-to-photon latency, and Play Integrity are not measured.",
            "MMAP header-to-copy and header-to-ACK include the benchmark reader and pipe write, but the gRPC RPC stage occurred before the header and is not separately observable here.",
            "The transient MMAP file is a transport buffer only and is deleted before the report is written; no screenshot files are retained.",
        ],
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    temporary_output = args.output.with_name(args.output.name + ".tmp")
    temporary_output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary_output, args.output)
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BenchmarkError as error:
        print(f"benchmark-display: {redact(str(error))}", file=sys.stderr)
        raise SystemExit(2)
