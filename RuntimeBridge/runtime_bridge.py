#!/usr/bin/env python3
"""A small, real-time bridge from Android Emulator gRPC to MeoMeoPlayer's display view.

The emulator's gRPC stream is deliberately kept out of Swift.  Python owns
protobuf/grpc versioning and authentication; Swift only consumes a documented
length-prefixed stream and sends JSON input commands.  stdout is binary and
must never receive logs.  Diagnostics go to stderr, with credentials omitted.

Protocol (orbit-frame-v1):
    uint32_be json_header_length | UTF-8 JSON header | payload bytes

Frame payloads are RGBA8888, top-to-bottom. SDK 36.3.10 gfxstream was verified
to supply top-down bytes; --source-row-order bottom_up supports older providers.
No ADB screenshots are used to produce the player display.

The optional ``mmap`` transport sends only a frame header over this pipe. The
emulator gRPC server writes RGBA bytes to the private file supplied by the
native bridge; Swift copies those bytes into owned memory and acknowledges the
sequence before this process asks for another unary screenshot. A bounded ACK
wait automatically returns to the ordinary pipe stream when that path is not
available.
"""

from __future__ import annotations

import argparse
from collections import deque
import json
import math
import os
import pathlib
import queue
import struct
import sys
import tempfile
import threading
import time
from typing import Any, Iterable, Mapping, Sequence


PROTOCOL = "orbit-frame-v1"
DEFAULT_CONNECT_TIMEOUT = 60.0
DEFAULT_RPC_TIMEOUT = 2.0
DEFAULT_MMAP_ACK_TIMEOUT = 1.5
DEFAULT_MMAP_FPS = 60.0
# The emulator can accept gRPC before the compositor has posted its first
# frame.  Keep this grace period finite: it is only for the exact
# FAILED_PRECONDITION emitted during that initial display readiness window.
DEFAULT_MMAP_STARTUP_GRACE = 60.0
MAX_MMAP_STARTUP_GRACE = 120.0
DEFAULT_MMAP_STARTUP_RETRY_DELAY = 0.10
MAX_MMAP_STARTUP_RETRY_DELAY = 1.0
MAX_MMAP_FPS = 240.0
MAX_TOUCHES = 10
# SensorValue carries one finite float vector. Keep the host command bounded
# independently from the emulator implementation so malformed or runaway
# values never enter the gRPC service.
MIN_SENSOR_RATE_HZ = 1.0
MAX_SENSOR_RATE_HZ = 120.0
MIN_SENSOR_PULSE_MS = 1
MAX_SENSOR_PULSE_MS = 500
MAX_SENSOR_PULSE_SAMPLES = 60
MAX_ACCELERATION_COMPONENT = 196.2
MAX_GYROSCOPE_COMPONENT = 34.90658503988659
SENSOR_SPECS = {
    "acceleration": (("ACCELERATION",), "m/s²", MAX_ACCELERATION_COMPONENT),
    "gyroscope": (("GYROSCOPE",), "rad/s", MAX_GYROSCOPE_COMPONENT),
}
# A unary sendTouch failure gives no delivery acknowledgement: the request may
# have reached the service before the RPC reported an error.  Keep recovery
# finite and idempotent rather than allowing the input worker to spin forever.
MAX_TOUCH_RECOVERY_ATTEMPTS = 3
MAX_INPUT_QUEUE = 384
# Sensor pulses can take up to the validated 500 ms window. Keep them in a
# separate bounded FIFO so that the ordered touch/key writer remains
# responsive while sensor commands still serialize with one another and own
# their baseline/restore lifecycle in one worker.
MAX_SENSOR_QUEUE = 64
MAX_CAPTURE_METRIC_SAMPLES = 600
METRICS_FLUSH_INTERVAL = 1.0
# KeyEventSender drops numeric keyCode 0 before dispatching it. AppKit's A key
# is Mac keycode 0, so the protobuf boundary needs this one explicit mapping.
MAC_ZERO_EVDEV_KEYCODE = 30
# IOSurface itself carries the high-rate display frames.  The gRPC service
# still has an idle watchdog, so keep the native session alive with a small
# authenticated status RPC rather than asking for a screenshot just to prove
# that the channel is alive.
IOSURFACE_STATUS_KEEPALIVE_INTERVAL = 30.0
IOSURFACE_STATUS_RPC_TIMEOUT = 2.0
IOSURFACE_STATUS_MAX_ATTEMPTS = 3
IOSURFACE_STATUS_RETRY_DELAY = 0.1
IOSURFACE_NOTIFICATION_RETRY_DELAY = 0.2
IOSURFACE_NOTIFICATION_MAX_RETRY_DELAY = 3.0
RUNTIME_EXIT_REASONS = frozenset({"eof", "stop", "io_error", "fatal_rpc", "unknown"})
def _absolute_local_path(value: str) -> str:
    """Validate an opt-in local output path without touching the filesystem."""

    path = pathlib.Path(value).expanduser()
    if not path.is_absolute():
        raise argparse.ArgumentTypeError("metrics path must be absolute")
    return str(path)


class BridgeProtocolError(ValueError):
    """Raised when a command or emulator image cannot be represented safely."""


class SensorServiceError(BridgeProtocolError):
    """A SensorValue response carried a service-level failure state."""

    def __init__(self, code: str, message: str) -> None:
        self.code = str(code)
        self.message = str(message)
        super().__init__(f"{self.code}: {self.message}")


class SensorRestoreError(SensorServiceError):
    """A bounded pulse could not restore its pre-pulse sensor value."""

    def __init__(self, message: str) -> None:
        super().__init__("RESTORE_FAILED", message)


class BoundedInputQueue:
    """A bounded command queue that coalesces only safe move updates.

    Touch down/up/cancel, key transitions, text and system commands remain
    ordered.  A full queue first evicts an older move or wheel update; if the
    queue contains only terminal commands, a producer waits for capacity
    rather than dropping an input transition.  This gives the stdin reader
    backpressure without ever making the macOS MainActor wait on the gRPC
    pipe: Swift has its own bounded asynchronous writer in front of us.
    """

    def __init__(self, capacity: int = MAX_INPUT_QUEUE) -> None:
        if capacity < 4:
            raise ValueError("input queue capacity must be at least four")
        self.capacity = capacity
        self._items: deque[dict[str, Any]] = deque()
        self._condition = threading.Condition()
        self._closed = False
        self._active_touch_ids: set[int] = set()
        self.coalesced_count = 0
        self.dropped_motion_count = 0

    @staticmethod
    def _touch_ids(command: Mapping[str, Any]) -> tuple[set[int], set[int]]:
        points = command.get("touches", [])
        if not isinstance(points, list):
            return set(), set()
        positive: set[int] = set()
        released: set[int] = set()
        for point in points:
            if not isinstance(point, Mapping):
                continue
            try:
                identifier = max(0, int(point.get("identifier", 0)))
                pressure = int(point.get("pressure", 1))
            except (TypeError, ValueError):
                continue
            (released if pressure == 0 else positive).add(identifier)
        return positive, released

    def _classification(self, command: Mapping[str, Any]) -> tuple[str, tuple[int, ...]]:
        kind = str(command.get("type", ""))
        if kind == "wheel":
            return "wheel", ()
        if kind == "touch":
            positive, released = self._touch_ids(command)
            is_move = bool(positive) and not released and positive == self._active_touch_ids
            self._active_touch_ids.difference_update(released)
            self._active_touch_ids.update(positive)
            return ("touch_move" if is_move else "terminal", tuple(sorted(positive | released)))
        return "terminal", ()

    @staticmethod
    def _merge_wheel(previous: Mapping[str, Any], current: Mapping[str, Any]) -> dict[str, Any]:
        merged = dict(current)
        try:
            dx = int(previous.get("dx", 0)) + int(current.get("dx", 0))
            dy = int(previous.get("dy", 0)) + int(current.get("dy", 0))
        except (TypeError, ValueError):
            return dict(current)
        merged["dx"] = max(-2048, min(2048, dx))
        merged["dy"] = max(-2048, min(2048, dy))
        return merged

    def put(self, command: dict[str, Any]) -> bool:
        """Enqueue one command; return False only when a motion is dropped."""

        with self._condition:
            if self._closed:
                return False
            classification, key = self._classification(command)
            queued_command = dict(command)
            queued_command["__orbit_queue_classification"] = classification
            queued_command["__orbit_queue_key"] = key
            if classification == "touch_move" and self._items:
                previous = self._items[-1]
                if previous.get("type") == "touch" and self._classification_for_queued(previous) == ("touch_move", key):
                    self._items[-1] = queued_command
                    self.coalesced_count += 1
                    self._condition.notify()
                    return True
            if classification == "wheel" and self._items and self._items[-1].get("type") == "wheel":
                self._items[-1] = self._merge_wheel(self._items[-1], queued_command)
                self.coalesced_count += 1
                self._condition.notify()
                return True
            while len(self._items) >= self.capacity and not self._closed:
                motion_index = next(
                    (index for index, item in enumerate(self._items)
                     if self._classification_for_queued(item)[0] in {"touch_move", "wheel"}),
                    None,
                )
                if motion_index is not None:
                    del self._items[motion_index]
                    self.dropped_motion_count += 1
                    break
                # A terminal-only queue is rare and bounded. Wait rather than
                # losing a key-up/touch-up transition that would leave Android
                # with a stuck key or contact.
                self._condition.wait(timeout=0.1)
            if self._closed:
                return False
            self._items.append(queued_command)
            self._condition.notify()
            return True

    def put_front_batch(self, commands: Sequence[dict[str, Any]]) -> bool:
        """Prepend a bounded batch without waiting on the input worker.

        Stream fallback runs on the same worker that would consume the queue.
        Waiting for terminal-only capacity here would deadlock forever.  The
        operation is therefore atomic: evict safe motion if needed, and return
        ``False`` when the bounded queue cannot accept the whole batch.  The
        caller can then send this known-safe batch directly through unary RPCs
        before consuming later queued commands.
        """

        batch = [dict(command) for command in commands]
        if not batch:
            return True

        with self._condition:
            if self._closed:
                return False
            while len(self._items) + len(batch) > self.capacity:
                motion_index = next(
                    (index for index, item in enumerate(self._items)
                     if self._classification_for_queued(item)[0] in {"touch_move", "wheel"}),
                    None,
                )
                if motion_index is not None:
                    del self._items[motion_index]
                    self.dropped_motion_count += 1
                else:
                    return False
            prepared: list[dict[str, Any]] = []
            for command in batch:
                # Commands reinserted after an unsupported stream were
                # already classified by the queue; ensure they still carry
                # the private marker used for safe coalescing.
                if "__orbit_queue_classification" not in command:
                    classification, key = self._classification(command)
                    command["__orbit_queue_classification"] = classification
                    command["__orbit_queue_key"] = key
                prepared.append(command)
            for command in reversed(prepared):
                self._items.appendleft(command)
            self._condition.notify_all()
            return True

    def put_front(self, command: dict[str, Any]) -> bool:
        """Prepend one command without blocking the input worker."""

        return self.put_front_batch([command])

    def get(self, timeout: float | None = None) -> dict[str, Any] | None:
        with self._condition:
            deadline = None if timeout is None else time.monotonic() + max(0.0, timeout)
            while not self._items and not self._closed:
                if deadline is None:
                    self._condition.wait()
                else:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        return None
                    self._condition.wait(timeout=remaining)
            if not self._items:
                return None
            command = self._items.popleft()
            self._condition.notify_all()
            return command

    def drain(self) -> list[dict[str, Any]]:
        """Take the current bounded snapshot without waiting.

        Stream transport recovery runs on the same thread that normally
        consumes this queue.  A blocking drain would deadlock that worker, so
        recovery takes one atomic snapshot, resets the queue's coalescing
        state, and leaves commands arriving after the snapshot for the unary
        fallback.  The caller decides which snapshot entries are safe to
        preserve.
        """

        with self._condition:
            commands = list(self._items)
            self._items.clear()
            self._active_touch_ids.clear()
            self._condition.notify_all()
            return commands

    def close(self) -> None:
        with self._condition:
            self._closed = True
            self._items.clear()
            self._condition.notify_all()

    def wake(self) -> None:
        with self._condition:
            self._condition.notify_all()

    def _classification_for_queued(self, command: Mapping[str, Any]) -> tuple[str, tuple[int, ...]]:
        marker = command.get("__orbit_queue_classification")
        marker_key = command.get("__orbit_queue_key")
        if isinstance(marker, str) and isinstance(marker_key, (tuple, list)):
            return marker, tuple(int(value) for value in marker_key)
        kind = str(command.get("type", ""))
        if kind == "wheel":
            return "wheel", ()
        if kind == "touch":
            positive, released = self._touch_ids(command)
            # Queued records are already classified; inspect pressure and the
            # current active set only to find a replaceable adjacent move.
            return ("touch_move" if positive and not released else "terminal", tuple(sorted(positive | released)))
        return "terminal", ()


def _int(value: Any, *, name: str, default: int | None = None) -> int:
    if value is None and default is not None:
        return default
    try:
        return int(value)
    except (TypeError, ValueError) as exc:
        raise BridgeProtocolError(f"{name} must be an integer") from exc


def _finite_float(value: Any, *, name: str) -> float:
    if isinstance(value, bool):
        raise BridgeProtocolError(f"{name} must be a finite number")
    try:
        converted = float(value)
    except (TypeError, ValueError, OverflowError) as exc:
        raise BridgeProtocolError(f"{name} must be a finite number") from exc
    if not math.isfinite(converted):
        raise BridgeProtocolError(f"{name} must be a finite number")
    return converted


def _bounded_mmap_fps(value: Any) -> float:
    """Keep the native MMAP capture cadence inside the supported range."""

    try:
        fps = float(value)
    except (TypeError, ValueError):
        return DEFAULT_MMAP_FPS
    if not math.isfinite(fps):
        return DEFAULT_MMAP_FPS
    return min(MAX_MMAP_FPS, max(1.0, fps))


def _advance_mmap_deadline(current_deadline: float, now: float, interval: float) -> float:
    """Return the first absolute capture deadline strictly after ``now``.

    The MMAP loop has one in-flight screenshot at a time, so a late return
    from ``Event.wait`` or a slow capture cannot be repaired by issuing a
    burst of catch-up requests. Advancing the existing deadline by whole
    periods keeps the cadence phase anchored to the original schedule while
    dropping missed slots. That avoids the phase drift caused by resetting
    the deadline from the scheduler's late wake-up time on every iteration.
    """

    if not math.isfinite(current_deadline) or not math.isfinite(now):
        raise ValueError("MMAP deadlines must be finite")
    if not math.isfinite(interval) or interval <= 0.0:
        raise ValueError("MMAP interval must be positive and finite")
    if now < current_deadline:
        return current_deadline
    missed_periods = math.floor((now - current_deadline) / interval) + 1
    return current_deadline + missed_periods * interval


def _bounded_mmap_startup_grace(value: Any) -> float:
    """Bound the one-shot initial-frame retry window."""

    try:
        grace = float(value)
    except (TypeError, ValueError):
        return DEFAULT_MMAP_STARTUP_GRACE
    if not math.isfinite(grace):
        return DEFAULT_MMAP_STARTUP_GRACE
    return min(MAX_MMAP_STARTUP_GRACE, max(0.0, grace))


def _bounded_mmap_startup_retry_delay(value: Any) -> float:
    """Bound one cancellable wait between initial-frame retry attempts."""

    try:
        delay = float(value)
    except (TypeError, ValueError):
        return DEFAULT_MMAP_STARTUP_RETRY_DELAY
    if not math.isfinite(delay):
        return DEFAULT_MMAP_STARTUP_RETRY_DELAY
    return min(MAX_MMAP_STARTUP_RETRY_DELAY, max(0.01, delay))


def bottom_up_to_top_down(raw: bytes, width: int, height: int, bytes_per_pixel: int = 4) -> bytes:
    """Flip the emulator Image bytes into the row order used by CoreGraphics.

    AOSP's Image contract is left-to-right and bottom-up.  Keeping this helper
    pure makes the wire invariant testable without starting an emulator.
    """

    if width < 0 or height < 0 or bytes_per_pixel <= 0:
        raise BridgeProtocolError("image dimensions must be non-negative")
    row_size = width * bytes_per_pixel
    expected = row_size * height
    if len(raw) != expected:
        raise BridgeProtocolError(
            f"RGBA image has {len(raw)} bytes; expected {expected} for {width}x{height}"
        )
    if height <= 1:
        return bytes(raw)
    return b"".join(raw[row * row_size : (row + 1) * row_size] for row in range(height - 1, -1, -1))


def _token_from_text(raw: str, *, expected_port: int | None = None) -> tuple[str, str] | None:
    """Extract token metadata and optionally require a matching grpc.port."""

    token: str | None = None
    port: int | None = None
    for line in raw.splitlines():
        text = line.strip()
        if not text or text.startswith("#") or text.startswith(";"):
            continue
        key, separator, value = text.partition("=")
        if not separator:
            continue
        key = key.strip().lower()
        value = value.strip()
        if key in {"grpc.token", "token", "authorization"}:
            token = value
        elif key == "grpc.port":
            try:
                port = int(value)
            except ValueError:
                port = None
    if expected_port is not None and port is not None and port != expected_port:
        return None
    if token is None:
        # A raw grpc.token file is intentionally supported. It has no port
        # metadata, so the caller must have selected that file explicitly.
        stripped = raw.strip()
        property_keys = {"grpc.token", "token", "authorization", "grpc.port"}
        has_known_property = any(
            line.partition("=")[0].strip().lower() in property_keys
            for line in stripped.splitlines()
            if "=" in line
        )
        if has_known_property or not stripped:
            return None
        token = stripped.splitlines()[0].strip()

    lowered = token.lower()
    for scheme in ("basic", "bearer"):
        prefix = scheme + " "
        if lowered.startswith(prefix):
            value = token[len(prefix) :].strip()
            if not value:
                raise BridgeProtocolError("the gRPC token value is empty")
            return scheme.capitalize(), value
    return "Bearer", token


def _read_token(token_file: str | None, *, grpc_port: int | None = None) -> tuple[str | None, str | None]:
    """Read an emulator discovery token without printing it.

    Current emulator builds use ``authorization: Bearer <token>`` for the
    ``-grpc-use-token`` discovery value.  Accepting an explicit ``Bearer`` or
    ``Basic`` prefix keeps the bridge compatible with older local discovery
    files while leaving the default tied to current upstream behavior.
    """

    if not token_file:
        return None, None
    path = pathlib.Path(token_file).expanduser()
    if not path.exists() and path.name.startswith("pid_") and path.suffix == ".ini":
        legacy = path.with_name(path.stem + "_info.ini")
        if legacy.is_file():
            path = legacy
    if path.is_dir():
        # Runtime sessions may pass the private discovery directory rather
        # than guessing a filename. Prefer the canonical file names, then a
        # shallow *.ini scan; never walk outside this directory.
        ini_candidates = [path / "emulator-grpc.ini", path / "discovery.ini", path / "grpc.ini"]
        ini_candidates += sorted(path.glob("emulator-grpc-*.ini"))
        ini_candidates += sorted(path.glob("pid_*.ini"))
        ini_candidates += sorted(path.glob("*.ini"))
        seen: set[pathlib.Path] = set()
        for candidate in ini_candidates:
            if candidate in seen or not candidate.is_file():
                continue
            seen.add(candidate)
            raw = candidate.read_text(encoding="utf-8").strip()
            parsed = _token_from_text(raw, expected_port=grpc_port)
            if parsed is not None:
                return parsed
        # A directory with one raw grpc.token is also accepted. If it has a
        # sibling grpc.port, use that port as a guard against stale sessions.
        raw_token = path / "grpc.token"
        port_file = path / "grpc.port"
        if raw_token.is_file():
            if grpc_port is not None and port_file.is_file():
                try:
                    if int(port_file.read_text(encoding="utf-8").strip()) != grpc_port:
                        raise BridgeProtocolError("grpc.token directory does not match the requested port")
                except ValueError as error:
                    raise BridgeProtocolError("invalid grpc.port in discovery directory") from error
            parsed = _token_from_text(raw_token.read_text(encoding="utf-8"), expected_port=None)
            if parsed is not None:
                return parsed
        raise BridgeProtocolError(f"no gRPC discovery token matches port {grpc_port}: {path}")
    if not path.is_file():
        raise BridgeProtocolError(f"gRPC token/discovery path is not a file: {path}")
    raw = path.read_text(encoding="utf-8").strip()
    if not raw:
        raise BridgeProtocolError("the gRPC token file is empty")
    parsed = _token_from_text(raw, expected_port=grpc_port)
    if parsed is None:
        raise BridgeProtocolError(f"gRPC token file does not match port {grpc_port}")
    return parsed


def _metadata(scheme: str | None, token: str | None) -> tuple[tuple[str, str], ...]:
    if not token:
        return ()
    return (("authorization", f"{scheme or 'Bearer'} {token}"),)


def _load_metadata_with_retry(
    token_file: str | None,
    *,
    grpc_port: int,
    timeout: float,
) -> tuple[tuple[str, str], ...]:
    """Wait for the emulator's per-process discovery file to appear."""

    if not token_file:
        return ()
    path = pathlib.Path(token_file).expanduser()
    deadline = time.monotonic() + max(0.0, timeout)
    last_error: BridgeProtocolError | None = None
    while True:
        try:
            scheme, token = _read_token(str(path), grpc_port=grpc_port)
            return _metadata(scheme, token)
        except BridgeProtocolError as error:
            last_error = error
            if time.monotonic() >= deadline:
                raise last_error
            # A private `avd/running` directory is populated after emulator
            # process creation. Poll it without touching the global Android
            # user directory or selecting another port's token.
            time.sleep(0.2)


def _enum_value(enum_owner: Any, name: str, aliases: Sequence[str] = ()) -> int:
    """Resolve a protobuf enum across protobuf Python generator revisions."""

    candidates = (name, *aliases)
    for candidate in candidates:
        if hasattr(enum_owner, candidate):
            value = getattr(enum_owner, candidate)
            if isinstance(value, int):
                return value
    value_method = getattr(enum_owner, "Value", None)
    if value_method is not None:
        for candidate in candidates:
            try:
                return int(value_method(candidate))
            except (KeyError, TypeError, ValueError):
                continue
    raise BridgeProtocolError(f"unknown protobuf enum value {name!r}")


def _rpc_code_is_fatal(error: BaseException, grpc: Any) -> bool:
    code_getter = getattr(error, "code", None)
    code = code_getter() if callable(code_getter) else None
    fatal = {
        getattr(grpc.StatusCode, "UNAUTHENTICATED", object()),
        getattr(grpc.StatusCode, "PERMISSION_DENIED", object()),
        getattr(grpc.StatusCode, "INVALID_ARGUMENT", object()),
        getattr(grpc.StatusCode, "UNIMPLEMENTED", object()),
    }
    return code in fatal


def _rpc_message(error: BaseException) -> str:
    code_getter = getattr(error, "code", None)
    code = code_getter() if callable(code_getter) else None
    detail_getter = getattr(error, "details", None)
    detail = detail_getter() if callable(detail_getter) else str(error)
    return f"{code or 'rpc_error'}: {detail}"[:500]


def _is_guest_frame_not_ready(error: BaseException, grpc: Any) -> bool:
    """Recognize only the emulator's bounded first-frame readiness response.

    A generic FAILED_PRECONDITION can indicate a real protocol/state error and
    must continue to fall back immediately.  The emulator's screenshot service
    uses this exact detail while the guest compositor has not posted any frame
    yet, so the retry is guarded by both the status code and the stable phrase.
    """

    code_getter = getattr(error, "code", None)
    code = code_getter() if callable(code_getter) else None
    if code != getattr(grpc.StatusCode, "FAILED_PRECONDITION", object()):
        return False
    detail_getter = getattr(error, "details", None)
    detail = detail_getter() if callable(detail_getter) else str(error)
    return "guest has not posted new frame yet" in str(detail).lower()


class CaptureMetrics:
    """Opt-in, credential-free capture-stage metrics.

    The display loop only appends small scalar records to a bounded deque. A
    dedicated writer thread snapshots that deque at most once per second and
    atomically replaces the requested JSON path. This keeps the default path
    completely free of metrics I/O and keeps the MMAP hot loop independent of
    filesystem latency.
    """

    _TIMING_FIELDS = (
        "capture_rpc_ms",
        "file_stat_ms",
        "metadata_flush_ms",
        "ack_wait_ms",
        "total_cycle_ms",
        "idle_wait_ms",
    )
    _SAFE_RPC_CODES = {
        "CANCELLED",
        "UNKNOWN",
        "INVALID_ARGUMENT",
        "DEADLINE_EXCEEDED",
        "NOT_FOUND",
        "ALREADY_EXISTS",
        "PERMISSION_DENIED",
        "RESOURCE_EXHAUSTED",
        "FAILED_PRECONDITION",
        "ABORTED",
        "OUT_OF_RANGE",
        "UNIMPLEMENTED",
        "INTERNAL",
        "UNAVAILABLE",
        "DATA_LOSS",
        "UNAUTHENTICATED",
    }

    def __init__(self, path: str, *, requested_transport: str, requested_fps: float) -> None:
        output_path = pathlib.Path(path).expanduser()
        if not output_path.is_absolute():
            raise BridgeProtocolError("metrics path must be absolute")
        self.path = output_path
        self.requested_transport = requested_transport if requested_transport in {"mmap", "pipe", "iosurface"} else "unknown"
        self.requested_fps = float(requested_fps)
        self.started_perf_ns = time.perf_counter_ns()
        self.started_unix_ms = int(time.time() * 1000)
        self._samples: deque[dict[str, Any]] = deque(maxlen=MAX_CAPTURE_METRIC_SAMPLES)
        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._closed = False
        self._dirty = True
        self._write_failures = 0
        self._frame_count = 0
        self._counters: dict[str, int] = {
            "capture_cycles": 0,
            "frame_count": 0,
            "rpc_failures": 0,
            "capture_rpc_failures": 0,
            "ack_timeouts": 0,
            "ack_wait_timeouts": 0,
            "transport_fallbacks": 0,
            "file_stat_failures": 0,
            "capture_rejections": 0,
            "pipe_rpc_failures": 0,
            "metrics_write_failures": 0,
            "iosurface_keepalive_attempts": 0,
            "iosurface_keepalive_successes": 0,
            "iosurface_keepalive_failures": 0,
            "iosurface_notification_starts": 0,
            "iosurface_notification_messages": 0,
            "iosurface_notification_failures": 0,
        }
        self._rpc_failure_codes: dict[str, int] = {}
        self._fallback_reasons: dict[str, int] = {}
        self._keepalive_monotonic_ms: dict[str, float] = {
            "last_attempt": 0.0,
            "last_success": 0.0,
            "last_failure": 0.0,
        }
        self._iosurface_notification_active = False
        self._iosurface_notification_status = "disabled"
        self._exit_reason = "unknown"
        self._transports_seen: set[str] = set()
        self._writer = threading.Thread(
            target=self._writer_loop,
            name="orbit-capture-metrics",
            daemon=True,
        )
        self._writer.start()

    @staticmethod
    def _nonnegative_finite(value: Any) -> float:
        try:
            converted = float(value)
        except (TypeError, ValueError, OverflowError):
            return 0.0
        if not math.isfinite(converted) or converted < 0:
            return 0.0
        return converted

    @staticmethod
    def _safe_code(error: BaseException) -> str:
        code_getter = getattr(error, "code", None)
        code = code_getter() if callable(code_getter) else None
        # gRPC status values are enum-like and credential-free. Keep only a
        # short identifier; never persist error detail text or metadata.
        raw = getattr(code, "name", None) or str(code or "rpc_error")
        safe = "".join(character for character in str(raw) if character.isalnum() or character == "_")
        return safe if safe in CaptureMetrics._SAFE_RPC_CODES else "rpc_error"

    def _mark_dirty(self) -> None:
        self._dirty = True

    def note_transport(self, transport: str) -> None:
        if transport not in {"mmap", "pipe", "iosurface"}:
            return
        with self._lock:
            if self._closed:
                return
            self._transports_seen.add(transport)
            self._mark_dirty()

    def record_iosurface_keepalive(self, outcome: str) -> None:
        """Record one authenticated non-pixel IOSurface status RPC.

        The monotonic stamps make a long-lived bridge observable without
        confusing wall-clock changes (sleep, resume, or clock correction)
        with elapsed activity. Values are diagnostic only and contain no
        endpoint, token, or RPC detail.
        """

        if outcome not in {"attempt", "success", "failure"}:
            return
        now_ms = time.monotonic_ns() / 1_000_000.0
        with self._lock:
            if self._closed:
                return
            counter_key = {
                "attempt": "iosurface_keepalive_attempts",
                "success": "iosurface_keepalive_successes",
                "failure": "iosurface_keepalive_failures",
            }[outcome]
            self._counters[counter_key] += 1
            self._keepalive_monotonic_ms[f"last_{outcome}"] = now_ms
            self._mark_dirty()

    def record_iosurface_notification(self, event: str) -> None:
        """Record notification-stream state without retaining notification data.

        The notification payload can contain guest state that does not belong in
        capture telemetry. Only bounded counters and a small status enum are
        persisted. ``start`` marks the active RPC, ``message`` counts one
        state update, and the remaining events describe its lifecycle.
        """

        counter_keys = {
            "start": "iosurface_notification_starts",
            "message": "iosurface_notification_messages",
            "failure": "iosurface_notification_failures",
        }
        status_by_event = {
            "start": (True, "starting"),
            "message": (True, "active"),
            "failure": (False, "retrying"),
            "unsupported": (False, "unsupported"),
            "stopped": (False, "stopped"),
            "fatal": (False, "fatal"),
        }
        if event not in status_by_event:
            return
        with self._lock:
            if self._closed:
                return
            counter_key = counter_keys.get(event)
            if counter_key is not None:
                self._counters[counter_key] += 1
            active, status = status_by_event[event]
            self._iosurface_notification_active = active
            self._iosurface_notification_status = status
            self._mark_dirty()

    def record_exit_reason(self, reason: str) -> None:
        """Store the bounded bridge termination reason for the final snapshot."""

        normalized = reason if reason in RUNTIME_EXIT_REASONS else "unknown"
        with self._lock:
            if self._closed:
                return
            # Preserve a concrete reason if a later EOF arrives while a
            # fatal RPC is still unwinding on another worker.
            if self._exit_reason == "unknown" or normalized == "fatal_rpc":
                self._exit_reason = normalized
            self._mark_dirty()

    def record_rpc_failure(self, error: BaseException, *, transport: str = "mmap") -> None:
        with self._lock:
            if self._closed:
                return
            self._counters["rpc_failures"] += 1
            if transport == "mmap":
                self._counters["capture_rpc_failures"] += 1
            elif transport == "pipe":
                self._counters["pipe_rpc_failures"] += 1
            code = self._safe_code(error)
            self._rpc_failure_codes[code] = self._rpc_failure_codes.get(code, 0) + 1
            self._mark_dirty()

    def record_ack_timeout(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._counters["ack_timeouts"] += 1
            self._counters["ack_wait_timeouts"] += 1
            self._mark_dirty()

    def record_file_stat_failure(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._counters["file_stat_failures"] += 1
            self._mark_dirty()

    def record_capture_rejection(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._counters["capture_rejections"] += 1
            self._mark_dirty()

    def record_transport_fallback(self, reason: str) -> None:
        safe_reasons = {
            "mmap_request",
            "capture_rpc_error",
            "first_frame_timeout",
            "ack_timeout",
            "frame_rejected",
            "stopped",
        }
        reason_key = reason if reason in safe_reasons else "unknown"
        with self._lock:
            if self._closed:
                return
            self._counters["transport_fallbacks"] += 1
            self._fallback_reasons[reason_key] = self._fallback_reasons.get(reason_key, 0) + 1
            self._mark_dirty()

    def record_sample(
        self,
        *,
        transport: str,
        capture_rpc_ms: Any = 0.0,
        file_stat_ms: Any = 0.0,
        metadata_flush_ms: Any = 0.0,
        ack_wait_ms: Any = 0.0,
        total_cycle_ms: Any = 0.0,
        idle_wait_ms: Any = 0.0,
        frame_emitted: bool = False,
        transport_fallback: bool = False,
    ) -> None:
        if transport not in {"mmap", "pipe"}:
            transport = "unknown"
        sample = {
            "time_ms": self._nonnegative_finite(
                (time.perf_counter_ns() - self.started_perf_ns) / 1_000_000.0
            ),
            "transport": transport,
            "capture_rpc_ms": self._nonnegative_finite(capture_rpc_ms),
            "file_stat_ms": self._nonnegative_finite(file_stat_ms),
            "metadata_flush_ms": self._nonnegative_finite(metadata_flush_ms),
            "ack_wait_ms": self._nonnegative_finite(ack_wait_ms),
            "total_cycle_ms": self._nonnegative_finite(total_cycle_ms),
            "idle_wait_ms": self._nonnegative_finite(idle_wait_ms),
            "transport_fallback": bool(transport_fallback),
        }
        with self._lock:
            if self._closed:
                return
            self._counters["capture_cycles"] += 1
            self._transports_seen.add(transport)
            if frame_emitted:
                self._frame_count += 1
                self._counters["frame_count"] = self._frame_count
            sample["frame_count"] = self._frame_count
            self._samples.append(sample)
            self._mark_dirty()

    def _snapshot_locked(self) -> dict[str, Any]:
        observed = sorted(self._transports_seen)
        if len(observed) == 1:
            observed_transport = observed[0]
        elif observed:
            observed_transport = "mixed"
        else:
            observed_transport = "unknown"
        counters = dict(self._counters)
        counters["sample_count"] = len(self._samples)
        counters["sample_capacity"] = MAX_CAPTURE_METRIC_SAMPLES
        elapsed_ms = self._nonnegative_finite(
            (time.perf_counter_ns() - self.started_perf_ns) / 1_000_000.0
        )
        return {
            "schema": "orbit-runtime-capture-metrics-v1",
            "requested_transport": self.requested_transport,
            "observed_transport": observed_transport,
            "observed_transports": observed,
            "requested_fps": self._nonnegative_finite(self.requested_fps),
            "fps_scope": "runtime_capture_request",
            "transport_fallback": counters["transport_fallbacks"] > 0,
            "started_unix_ms": self.started_unix_ms,
            "elapsed_ms": elapsed_ms,
            "frame_count": self._frame_count,
            "counters": counters,
            "iosurface_keepalive": {
                "last_attempt_monotonic_ms": self._keepalive_monotonic_ms["last_attempt"],
                "last_success_monotonic_ms": self._keepalive_monotonic_ms["last_success"],
                "last_failure_monotonic_ms": self._keepalive_monotonic_ms["last_failure"],
            },
            "iosurface_notification": {
                "active": self._iosurface_notification_active,
                "status": self._iosurface_notification_status,
            },
            "exit_reason": self._exit_reason,
            "diagnostics": {
                "rpc_failure_codes": dict(sorted(self._rpc_failure_codes.items())),
                "fallback_reasons": dict(sorted(self._fallback_reasons.items())),
            },
            "samples": list(self._samples),
        }

    def _write_snapshot(self, *, force: bool = False) -> None:
        with self._lock:
            if not force and not self._dirty:
                return
            payload = self._snapshot_locked()
            # Clear before the write so a successful write does not race a
            # producer and a failed write remains eligible for the final
            # stop-time attempt below.
            self._dirty = False
        temporary_path: str | None = None
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            descriptor, temporary_path = tempfile.mkstemp(
                prefix=f".{self.path.name}.", suffix=".tmp", dir=str(self.path.parent)
            )
            with os.fdopen(descriptor, "w", encoding="utf-8") as output:
                json.dump(payload, output, separators=(",", ":"), ensure_ascii=False, sort_keys=True)
                output.write("\n")
                output.flush()
                os.fsync(output.fileno())
            os.chmod(temporary_path, 0o600)
            os.replace(temporary_path, self.path)
            temporary_path = None
        except (OSError, ValueError, TypeError):
            if temporary_path is not None:
                try:
                    os.unlink(temporary_path)
                except OSError:
                    pass
            with self._lock:
                self._write_failures += 1
                self._counters["metrics_write_failures"] = self._write_failures
                self._dirty = True

    def _writer_loop(self) -> None:
        while not self._stop_event.wait(METRICS_FLUSH_INTERVAL):
            self._write_snapshot()
        # stop() waits for this write before returning, making the final
        # snapshot observable even when the last frame arrived just before
        # shutdown.
        self._write_snapshot(force=True)

    def stop(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            self._stop_event.set()
        self._writer.join(timeout=5.0)
        # If a platform refused to schedule the daemon promptly, make one
        # bounded synchronous final attempt. This path is shutdown-only and
        # never runs in the capture loop.
        if self._writer.is_alive():
            self._write_snapshot(force=True)


class RuntimeBridge:
    def __init__(self, args: argparse.Namespace, grpc: Any, pb2: Any, pb2_grpc: Any) -> None:
        self.args = args
        self.grpc = grpc
        self.pb2 = pb2
        self.pb2_grpc = pb2_grpc
        self.session = args.session
        self.stop_event = threading.Event()
        self._exit_reason_lock = threading.Lock()
        self._exit_reason = "unknown"
        self.output_lock = threading.Lock()
        self.call_lock = threading.Lock()
        self.active_call: Any | None = None
        self.notification_call: Any | None = None
        self.channel: Any | None = None
        self.stub: Any | None = None
        self.input_queue = BoundedInputQueue()
        self.sensor_queue: queue.Queue[dict[str, Any] | None] = queue.Queue(
            maxsize=MAX_SENSOR_QUEUE
        )
        self.stream_input_enabled: bool | None = None
        self.pending_unary_command: dict[str, Any] | None = None
        # Manual setSensor commands capture the actual service value before
        # the first write for each sensor. The baseline belongs to this
        # bridge session and is restored during shutdown when the channel is
        # still usable, so a persistent host override cannot survive a clean
        # input-worker close by accident.
        self.sensor_baselines: dict[str, list[float]] = {}
        self.input_stream_commands: list[dict[str, Any]] = []
        # A stream-unary RPC reports only completion or failure; after a
        # failure we can know that an iterator prefix may have reached the
        # guest, but not which exact protobuf event was last executed.  Keep
        # this evidence so fallback never blindly replays uncertain taps,
        # key-downs or text.
        self.input_stream_started = False
        self.input_stream_messages_yielded = 0
        # A conversion failure inside the generator normally makes a
        # stream-unary stub return normally: the iterator records the unary
        # barrier and simply stops.  Keep the protocol error separately so a
        # normal stub return cannot be mistaken for a healthy stream and
        # cause the same malformed command to be retried forever.
        self.input_stream_protocol_error: BridgeProtocolError | None = None
        self.stream_thread: threading.Thread | None = None
        self.input_thread: threading.Thread | None = None
        self.sensor_thread: threading.Thread | None = None
        self.notification_thread: threading.Thread | None = None
        # MMAP is deliberately serialized: one unary getScreenshot remains
        # outstanding until Swift has copied the mapped bytes and ACKed the
        # corresponding wire sequence. ACKs are consumed by run() before any
        # input command reaches the potentially blocking input worker.
        self.mmap_ack_condition = threading.Condition()
        self.mmap_pending_sequence: int | None = None
        self.mmap_acknowledged_sequence: int | None = None
        # IOSurface display frames travel directly between native processes.
        # This worker remains available for explicitly requested compatibility
        # images (for example recording); idle display makes no screenshot RPC.
        self.surface_compatibility_condition = threading.Condition()
        self.surface_compatibility_enabled = False
        self.surface_compatibility_fps = 4
        self.surface_compatibility_generation = 0
        # Keep the clock injectable for the bounded IOSurface idle test.  The
        # production path remains the monotonic process clock.
        self._clock = time.monotonic
        metrics_path = getattr(args, "metrics_path", None)
        self.metrics: CaptureMetrics | None = None
        if metrics_path:
            requested_transport = str(getattr(args, "transport", "pipe"))
            self.metrics = CaptureMetrics(
                str(metrics_path),
                requested_transport=requested_transport,
                requested_fps=_bounded_mmap_fps(getattr(args, "mmap_fps", DEFAULT_MMAP_FPS)),
            )

    def _set_exit_reason(self, reason: str) -> None:
        normalized = reason if reason in RUNTIME_EXIT_REASONS else "unknown"
        with self._exit_reason_lock:
            # A fatal authenticated RPC is stronger evidence than a later
            # stdin EOF observed while the worker is unwinding.
            if self._exit_reason == "unknown" or normalized == "fatal_rpc":
                self._exit_reason = normalized

    def _record_exit_reason(self) -> None:
        if self.metrics is not None:
            with self._exit_reason_lock:
                reason = self._exit_reason
            self.metrics.record_exit_reason(reason)

    def write_message(self, header: Mapping[str, Any], payload: bytes = b"") -> None:
        message = dict(header)
        message.setdefault("protocol", PROTOCOL)
        message["payload_length"] = len(payload)
        encoded = json.dumps(message, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        try:
            with self.output_lock:
                # Keep the wire packet contiguous under one lock, but do not
                # concatenate the header and a multi-megabyte RGBA payload
                # into a second full-frame temporary. The reader consumes the
                # same prefix/header/payload sequence from the pipe.
                output = sys.stdout.buffer
                output.write(struct.pack(">I", len(encoded)))
                output.write(encoded)
                if payload:
                    output.write(payload)
                output.flush()
        except (BrokenPipeError, OSError):
            self.stop_event.set()

    def status(self, state: str, message: str = "") -> None:
        self.write_message(
            {
                "type": "status",
                "session": self.session,
                "status": state,
                "message": message[:500],
            }
        )

    def error(self, message: str) -> None:
        self.write_message(
            {
                "type": "error",
                "session": self.session,
                "status": "error",
                "message": message[:500],
            }
        )

    def frame(self, image: Any, *, compatibility: bool = False) -> None:
        fmt = image.format
        width = int(fmt.width or image.width)
        height = int(fmt.height or image.height)
        if width <= 0 or height <= 0 or not image.image:
            self.status("inactive", "the emulator display has no frame")
            return
        raw = bytes(image.image)
        if width > 8192 or height > 8192 or len(raw) != width * height * 4:
            raise BridgeProtocolError("invalid RGBA frame dimensions or payload length")
        # Verified against getScreenshot(PNG) on the pinned SDK 36.3.10:
        # gfxstream already sends top-down RGBA despite the old proto comment.
        payload = bottom_up_to_top_down(raw, width, height, 4) if getattr(self.args, "source_row_order", "top_down") == "bottom_up" else raw
        metrics = self.metrics
        metadata_started_ns = time.perf_counter_ns() if metrics is not None else 0
        self.write_message(
            {
                "type": "compatibility-frame" if compatibility else "frame",
                "session": self.session,
                "seq": int(image.seq),
                "timestamp_us": int(image.timestampUs),
                "width": width,
                "height": height,
                "format": "rgba8888",
                "row_order": "top_down",
            },
            payload,
        )
        if metrics is not None:
            metrics.record_sample(
                transport="pipe",
                metadata_flush_ms=(time.perf_counter_ns() - metadata_started_ns) / 1_000_000.0,
                total_cycle_ms=(time.perf_counter_ns() - metadata_started_ns) / 1_000_000.0,
                frame_emitted=True,
            )

    @staticmethod
    def _image_dimensions(image: Any) -> tuple[int, int]:
        fmt = image.format
        width = int(fmt.width or image.width)
        height = int(fmt.height or image.height)
        if width <= 0 or height <= 0 or width > 8192 or height > 8192:
            raise BridgeProtocolError("invalid RGBA frame dimensions")
        if width * height * 4 > 256 * 1024 * 1024:
            raise BridgeProtocolError("RGBA frame exceeds the memory bound")
        return width, height

    def mmap_frame(self, image: Any, sequence: int) -> None:
        """Write metadata for one server-populated MMAP frame.

        ``getScreenshot(ImageTransport.MMAP)`` returns dimensions and sequence
        metadata while leaving ``image`` empty. The actual bytes are copied by
        the native reader, so a non-empty payload here would defeat the
        transport's ownership/ACK contract.
        """

        width, height = self._image_dimensions(image)
        sequence = _int(sequence, name="mmap sequence")
        if sequence < 0:
            raise BridgeProtocolError("mmap sequence must be non-negative")
        self.write_message(
            {
                "type": "frame",
                "session": self.session,
                "seq": sequence,
                "source_seq": int(image.seq),
                "timestamp_us": int(image.timestampUs),
                "width": width,
                "height": height,
                "format": "rgba8888",
                "row_order": "top_down",
                "transport": "mmap",
            }
        )

    def set_active_call(self, call: Any | None) -> None:
        with self.call_lock:
            self.active_call = call

    def cancel_active_call(self) -> None:
        with self.call_lock:
            call = self.active_call
            self.active_call = None
        if call is not None:
            try:
                call.cancel()
            except (AttributeError, RuntimeError):
                pass

    def set_notification_call(self, call: Any | None) -> None:
        cancel_immediately = False
        with self.call_lock:
            if call is not None and self.stop_event.is_set():
                cancel_immediately = True
            else:
                self.notification_call = call
        if cancel_immediately:
            try:
                call.cancel()
            except (AttributeError, RuntimeError):
                pass

    def cancel_notification_call(self) -> None:
        """Cancel the long-lived notification RPC before joining its worker."""

        with self.call_lock:
            call = self.notification_call
            self.notification_call = None
        if call is not None:
            try:
                call.cancel()
            except (AttributeError, RuntimeError):
                pass

    def notification_stream_loop(self) -> None:
        """Keep the native IOSurface gRPC session active without screenshots.

        ``streamNotification`` is intentionally isolated from the display and
        input workers. The stream can remain pending after its initial state
        notification, so shutdown must cancel this exact call before joining
        the thread. Unsupported servers fall back to the existing periodic
        ``getStatus`` keepalive; transient failures retry with bounded
        backoff, while authentication/protocol failures terminate the bridge.
        Notification messages are counted only; their payload is never logged
        or sent over the host display protocol.
        """

        assert self.stub is not None
        empty = self.pb2.google_dot_protobuf_dot_empty__pb2.Empty()
        metadata = self.args.metadata
        backoff = IOSURFACE_NOTIFICATION_RETRY_DELAY

        while not self.stop_event.is_set():
            call: Any | None = None
            failure_recorded = False
            try:
                call = self.stub.streamNotification(empty, metadata=metadata)
                self.set_notification_call(call)
                if self.metrics is not None:
                    self.metrics.record_iosurface_notification("start")
                backoff = IOSURFACE_NOTIFICATION_RETRY_DELAY
                for _notification in call:
                    if self.stop_event.is_set():
                        break
                    if self.metrics is not None:
                        self.metrics.record_iosurface_notification("message")
                if self.stop_event.is_set():
                    if self.metrics is not None:
                        self.metrics.record_iosurface_notification("stopped")
                    return
            except self.grpc.RpcError as error:
                code_getter = getattr(error, "code", None)
                code = code_getter() if callable(code_getter) else None
                if self.stop_event.is_set():
                    if self.metrics is not None:
                        self.metrics.record_iosurface_notification("stopped")
                    return
                if self.metrics is not None:
                    self.metrics.record_iosurface_notification("failure")
                    failure_recorded = True
                if code == getattr(self.grpc.StatusCode, "UNIMPLEMENTED", object()):
                    if self.metrics is not None:
                        self.metrics.record_iosurface_notification("unsupported")
                    self.status(
                        "connecting",
                        "IOSurface notifications unavailable; using status keepalive",
                    )
                    return
                if _rpc_code_is_fatal(error, self.grpc):
                    if self.metrics is not None:
                        self.metrics.record_iosurface_notification("fatal")
                    self.cancel_notification_call()
                    self._set_exit_reason("fatal_rpc")
                    self.error(_rpc_message(error))
                    self.stop_event.set()
                    return
            except AttributeError:
                if self.metrics is not None:
                    self.metrics.record_iosurface_notification("unsupported")
                self.status(
                    "connecting",
                    "IOSurface notifications unavailable; using status keepalive",
                )
                return
            except (BridgeProtocolError, ValueError) as error:
                if self.metrics is not None:
                    self.metrics.record_iosurface_notification("fatal")
                self.cancel_notification_call()
                self._set_exit_reason("fatal_rpc")
                self.error(str(error))
                self.stop_event.set()
                return
            finally:
                self.set_notification_call(None)

            if self.stop_event.is_set():
                if self.metrics is not None:
                    self.metrics.record_iosurface_notification("stopped")
                return
            if self.metrics is not None and not failure_recorded:
                self.metrics.record_iosurface_notification("failure")
            self.status("connecting", "IOSurface notification stream ended; retrying")
            if self.stop_event.wait(backoff):
                if self.metrics is not None:
                    self.metrics.record_iosurface_notification("stopped")
                return
            backoff = min(backoff * 1.8, IOSURFACE_NOTIFICATION_MAX_RETRY_DELAY)

    def connect(self) -> bool:
        target = f"127.0.0.1:{self.args.grpc_port}"
        self.channel = self.grpc.insecure_channel(target, options=[
            ("grpc.max_receive_message_length", 256 * 1024 * 1024 + 65536),
            ("grpc.max_send_message_length", 1024 * 1024),
        ])
        self.stub = self.pb2_grpc.EmulatorControllerStub(self.channel)
        metadata = self.args.metadata
        deadline = time.monotonic() + self.args.connect_timeout
        self.status("connecting", f"waiting for emulator gRPC on 127.0.0.1:{self.args.grpc_port}")
        while not self.stop_event.is_set() and time.monotonic() < deadline:
            try:
                self.stub.getStatus(self.pb2.google_dot_protobuf_dot_empty__pb2.Empty(), metadata=metadata, timeout=5.0)
                return True
            except self.grpc.RpcError as error:
                if _rpc_code_is_fatal(error, self.grpc):
                    self.cancel_notification_call()
                    self.error(_rpc_message(error))
                    return False
                self.stop_event.wait(0.35)
        if not self.stop_event.is_set():
            self.error("timed out waiting for emulator gRPC")
        return False

    def _mmap_request(self) -> Any:
        """Build the known-path MMAP request without accepting a wire path."""

        raw_path = getattr(self.args, "mmap_path", None)
        if not raw_path:
            raise BridgeProtocolError("MMAP transport needs a native-owned file")
        if getattr(self.args, "source_row_order", "top_down") != "top_down":
            raise BridgeProtocolError("MMAP requires the verified top-down RGBA row order")
        path = pathlib.Path(raw_path).expanduser()
        if not path.is_absolute():
            raise BridgeProtocolError("MMAP path must be absolute")
        try:
            stat = path.stat()
        except OSError as error:
            raise BridgeProtocolError("MMAP file is unavailable") from error
        if not path.is_file() or stat.st_size < 4:
            raise BridgeProtocolError("MMAP file is not a usable regular file")
        transport = self.pb2.ImageTransport(
            channel=self.pb2.ImageTransport.MMAP,
            handle=path.as_uri(),
        )
        return self.pb2.ImageFormat(
            format=self.pb2.ImageFormat.RGBA8888,
            width=max(0, self.args.width),
            height=max(0, self.args.height),
            display=max(0, self.args.display),
            transport=transport,
        )

    def acknowledge_frame(self, command: Mapping[str, Any]) -> None:
        """Wake the unary MMAP producer for the matching copied sequence."""

        sequence = _int(command.get("seq"), name="frame-consumed.seq")
        if sequence < 0:
            return
        with self.mmap_ack_condition:
            if self.mmap_pending_sequence == sequence:
                self.mmap_acknowledged_sequence = sequence
                self.mmap_ack_condition.notify_all()

    def wait_for_frame_ack(self, sequence: int) -> bool:
        timeout = min(10.0, max(0.1, float(getattr(self.args, "mmap_ack_timeout", DEFAULT_MMAP_ACK_TIMEOUT))))
        deadline = time.monotonic() + timeout
        with self.mmap_ack_condition:
            if self.mmap_pending_sequence not in {None, sequence}:
                return False
            if self.mmap_pending_sequence is None:
                self.mmap_pending_sequence = sequence
                self.mmap_acknowledged_sequence = None
            # The caller normally installs this state before writing the
            # header. Swift can therefore ACK immediately without a race with
            # the producer's condition wait.
            while (
                not self.stop_event.is_set()
                and self.mmap_acknowledged_sequence != sequence
            ):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                self.mmap_ack_condition.wait(timeout=remaining)
            acknowledged = self.mmap_acknowledged_sequence == sequence
            if self.mmap_pending_sequence == sequence:
                self.mmap_pending_sequence = None
            self.mmap_acknowledged_sequence = None
            return acknowledged

    def mmap_screenshots(self) -> bool:
        """Run serialized unary MMAP screenshots; return false to use pipe.

        A freshly booted emulator can expose gRPC before its compositor has
        posted the first display frame. Retry only that exact, known
        ``FAILED_PRECONDITION`` response for a bounded startup grace period.
        Once an MMAP frame has been acknowledged, the grace period is no
        longer active; subsequent failures must be reported as a real
        transport fallback.
        """

        assert self.stub is not None
        try:
            request = self._mmap_request()
        except BridgeProtocolError as error:
            if self.metrics is not None:
                self.metrics.record_transport_fallback("mmap_request")
            self.status("connecting", f"MMAP unavailable; using pipe: {error}")
            return False

        metadata = self.args.metadata
        fps = _bounded_mmap_fps(getattr(self.args, "mmap_fps", DEFAULT_MMAP_FPS))
        interval = 1.0 / fps
        sequence = 0
        next_frame_deadline = time.monotonic()
        startup_grace = _bounded_mmap_startup_grace(
            getattr(self.args, "mmap_startup_grace", DEFAULT_MMAP_STARTUP_GRACE)
        )
        startup_deadline = time.monotonic() + startup_grace
        startup_retry_delay = _bounded_mmap_startup_retry_delay(
            getattr(self.args, "mmap_startup_retry_delay", DEFAULT_MMAP_STARTUP_RETRY_DELAY)
        )
        startup_retry_announced = False
        mmap_frame_acknowledged = False
        self.status("streaming", "receiving emulator frames over MMAP")
        while not self.stop_event.is_set():
            idle_wait_ms = 0.0
            remaining = next_frame_deadline - time.monotonic()
            if remaining > 0:
                idle_started_ns = time.perf_counter_ns() if self.metrics is not None else 0
                if self.stop_event.wait(remaining):
                    break
                if self.metrics is not None:
                    idle_wait_ms = (time.perf_counter_ns() - idle_started_ns) / 1_000_000.0
            # Keep the schedule on an absolute timeline. A late wake-up or a
            # slow RPC skips missed periods instead of moving the phase later
            # on every iteration; it never creates a catch-up burst because
            # the MMAP request remains serialized behind its ACK.
            next_frame_deadline = _advance_mmap_deadline(
                next_frame_deadline,
                time.monotonic(),
                interval,
            )
            cycle_started_ns = time.perf_counter_ns() if self.metrics is not None else 0
            capture_rpc_ms = 0.0
            file_stat_ms = 0.0
            metadata_flush_ms = 0.0
            ack_wait_ms = 0.0
            frame_emitted = False
            cycle_fallback = False
            try:
                capture_started_ns = time.perf_counter_ns() if self.metrics is not None else 0
                try:
                    image = self.stub.getScreenshot(
                        request,
                        metadata=metadata,
                        timeout=min(10.0, max(0.25, float(getattr(self.args, "mmap_rpc_timeout", DEFAULT_RPC_TIMEOUT)))),
                    )
                finally:
                    if self.metrics is not None:
                        capture_rpc_ms = (time.perf_counter_ns() - capture_started_ns) / 1_000_000.0
                width, height = self._image_dimensions(image)
                if len(getattr(image, "image", b"")):
                    raise BridgeProtocolError("MMAP request returned an inline image payload")
                expected_bytes = width * height * 4
                stat_started_ns = time.perf_counter_ns() if self.metrics is not None else 0
                try:
                    if pathlib.Path(self.args.mmap_path).stat().st_size < expected_bytes:
                        if self.metrics is not None:
                            self.metrics.record_file_stat_failure()
                        raise BridgeProtocolError("MMAP file is smaller than the returned RGBA frame")
                except OSError as error:
                    if self.metrics is not None:
                        self.metrics.record_file_stat_failure()
                    raise BridgeProtocolError("MMAP file disappeared during capture") from error
                finally:
                    if self.metrics is not None:
                        file_stat_ms = (time.perf_counter_ns() - stat_started_ns) / 1_000_000.0
                if self.metrics is not None:
                    self.metrics.note_transport("mmap")
                sequence += 1
                # The pending sequence is installed before metadata is sent;
                # this prevents an immediate native ACK from being lost.
                with self.mmap_ack_condition:
                    self.mmap_pending_sequence = sequence
                    self.mmap_acknowledged_sequence = None
                metadata_started_ns = time.perf_counter_ns() if self.metrics is not None else 0
                self.mmap_frame(image, sequence)
                if self.metrics is not None:
                    metadata_flush_ms = (time.perf_counter_ns() - metadata_started_ns) / 1_000_000.0
                frame_emitted = True
                ack_started_ns = time.perf_counter_ns() if self.metrics is not None else 0
                acknowledged = self.wait_for_frame_ack(sequence)
                if self.metrics is not None:
                    ack_wait_ms = (time.perf_counter_ns() - ack_started_ns) / 1_000_000.0
                if not acknowledged:
                    cycle_fallback = True
                    if self.metrics is not None:
                        self.metrics.record_ack_timeout()
                        self.metrics.record_transport_fallback("ack_timeout")
                    self.status("connecting", "MMAP frame ACK timed out; falling back to pipe")
                    return False
                mmap_frame_acknowledged = True
            except self.grpc.RpcError as error:
                if self.metrics is not None:
                    self.metrics.record_rpc_failure(error, transport="mmap")
                if self.stop_event.is_set():
                    return True
                if (
                    not mmap_frame_acknowledged
                    and _is_guest_frame_not_ready(error, self.grpc)
                ):
                    remaining = startup_deadline - time.monotonic()
                    if remaining > 0:
                        if not startup_retry_announced:
                            self.status(
                                "connecting",
                                "MMAP waiting for the guest's first display frame",
                            )
                            startup_retry_announced = True
                        if self.stop_event.wait(min(startup_retry_delay, remaining)):
                            return True
                        startup_retry_delay = min(
                            startup_retry_delay * 1.8,
                            MAX_MMAP_STARTUP_RETRY_DELAY,
                        )
                        next_frame_deadline = time.monotonic()
                        continue
                cycle_fallback = True
                if self.metrics is not None:
                    self.metrics.record_transport_fallback(
                        "first_frame_timeout"
                        if not mmap_frame_acknowledged and _is_guest_frame_not_ready(error, self.grpc)
                        else "capture_rpc_error"
                    )
                self.status("connecting", f"MMAP unavailable; using pipe: {_rpc_message(error)}")
                return False
            except (BridgeProtocolError, OSError, ValueError) as error:
                if self.stop_event.is_set():
                    return True
                cycle_fallback = True
                if self.metrics is not None:
                    self.metrics.record_capture_rejection()
                    self.metrics.record_transport_fallback("frame_rejected")
                self.status("connecting", f"MMAP frame rejected; using pipe: {error}")
                return False
            finally:
                if self.metrics is not None:
                    total_cycle_ms = (time.perf_counter_ns() - cycle_started_ns) / 1_000_000.0
                    self.metrics.record_sample(
                        transport="mmap",
                        capture_rpc_ms=capture_rpc_ms,
                        file_stat_ms=file_stat_ms,
                        metadata_flush_ms=metadata_flush_ms,
                        ack_wait_ms=ack_wait_ms,
                        total_cycle_ms=total_cycle_ms,
                        idle_wait_ms=idle_wait_ms,
                        frame_emitted=frame_emitted,
                        transport_fallback=cycle_fallback,
                    )
        return True

    def display_loop(self) -> None:
        if getattr(self.args, "transport", "pipe") == "iosurface":
            if self.metrics is not None:
                self.metrics.note_transport("iosurface")
            self.surface_compatibility_loop()
            return
        if getattr(self.args, "transport", "pipe") == "mmap":
            if self.mmap_screenshots():
                return
        if not self.stop_event.is_set():
            self.stream_screenshots()

    def configure_surface_compatibility(self, command: Mapping[str, Any]) -> None:
        if getattr(self.args, "transport", "pipe") != "iosurface":
            raise BridgeProtocolError("compatibility capture requires IOSurface transport")
        enabled = command.get("enabled")
        fps = command.get("fps", 4)
        if not isinstance(enabled, bool) or isinstance(fps, bool) or not isinstance(fps, int) or not 1 <= fps <= 120:
            raise BridgeProtocolError("compatibility capture requires enabled and fps between 1 and 120")
        with self.surface_compatibility_condition:
            self.surface_compatibility_generation += 1
            self.surface_compatibility_enabled = enabled
            self.surface_compatibility_fps = fps
            self.surface_compatibility_condition.notify_all()

    def _wait_for_surface_change(self, predicate: Any, timeout: float) -> bool:
        """Wait on the compatibility condition; kept injectable for tests."""

        return self.surface_compatibility_condition.wait_for(predicate, timeout=timeout)

    def _surface_status_keepalive(self) -> bool:
        """Keep an IOSurface gRPC session alive without requesting pixels.

        The emulator's idle watchdog is reset by any authenticated RPC.  A
        status call is deliberately used here instead of ``getScreenshot``:
        the native IOSurface server already owns the frame path, and a
        screenshot would reintroduce the CPU copy that this transport avoids.

        Fatal authentication/protocol errors are published and stop the
        bridge immediately.  Transient errors get a small, bounded retry
        budget; after that budget the bridge publishes a connecting status and
        waits for the next keepalive deadline rather than spinning or exiting.
        """

        assert self.stub is not None
        request = self.pb2.google_dot_protobuf_dot_empty__pb2.Empty()
        last_error: BaseException | None = None
        for attempt in range(IOSURFACE_STATUS_MAX_ATTEMPTS):
            if self.stop_event.is_set():
                return False
            try:
                if self.metrics is not None:
                    self.metrics.record_iosurface_keepalive("attempt")
                self.stub.getStatus(
                    request,
                    metadata=self.args.metadata,
                    timeout=IOSURFACE_STATUS_RPC_TIMEOUT,
                )
                if self.metrics is not None:
                    self.metrics.record_iosurface_keepalive("success")
                return True
            except self.grpc.RpcError as error:
                if self.metrics is not None:
                    self.metrics.record_iosurface_keepalive("failure")
                last_error = error
                if self.stop_event.is_set():
                    return False
                if _rpc_code_is_fatal(error, self.grpc):
                    self.cancel_notification_call()
                    self._set_exit_reason("fatal_rpc")
                    self.error(_rpc_message(error))
                    self.stop_event.set()
                    return False
                if attempt + 1 < IOSURFACE_STATUS_MAX_ATTEMPTS:
                    if self.stop_event.wait(IOSURFACE_STATUS_RETRY_DELAY):
                        return False

        if last_error is not None and not self.stop_event.is_set():
            self.status(
                "connecting",
                f"IOSurface status keepalive failed; retrying: {_rpc_message(last_error)}",
            )
        return not self.stop_event.is_set()

    def surface_compatibility_loop(self) -> None:
        assert self.stub is not None
        request = self.pb2.ImageFormat(
            format=self.pb2.ImageFormat.RGBA8888,
            width=max(0, self.args.width), height=max(0, self.args.height),
            display=max(0, self.args.display),
        )
        next_status_deadline = self._clock() + IOSURFACE_STATUS_KEEPALIVE_INTERVAL
        while not self.stop_event.is_set():
            now = self._clock()
            if now >= next_status_deadline:
                if not self._surface_status_keepalive():
                    return
                # Anchor the next deadline after the completed RPC.  This
                # prevents a delayed/retried status call from causing a burst
                # of immediately overdue keepalives.
                next_status_deadline = self._clock() + IOSURFACE_STATUS_KEEPALIVE_INTERVAL
                continue

            with self.surface_compatibility_condition:
                self._wait_for_surface_change(
                    lambda: self.stop_event.is_set() or self.surface_compatibility_enabled,
                    timeout=min(0.25, max(0.0, next_status_deadline - self._clock())),
                )
                if self.stop_event.is_set():
                    return
                if not self.surface_compatibility_enabled:
                    continue
                fps = self.surface_compatibility_fps
                demand_generation = self.surface_compatibility_generation
            started = self._clock()
            try:
                image = self.stub.getScreenshot(request, metadata=self.args.metadata, timeout=2.0)
                # A disable may arrive during this bounded unary request. Do
                # not deliver the obsolete frame to a later recording demand.
                with self.surface_compatibility_condition:
                    enabled = self.surface_compatibility_enabled and demand_generation == self.surface_compatibility_generation
                if enabled and not self.stop_event.is_set():
                    self.frame(image, compatibility=True)
            except self.grpc.RpcError as error:
                if not self.stop_event.is_set():
                    self.error(f"compatibility capture failed: {_rpc_message(error)}")
                self.stop_event.wait(0.2)
            except (BridgeProtocolError, ValueError) as error:
                if not self.stop_event.is_set():
                    self.error(str(error))
            remaining = max(0.0, 1.0 / fps - (self._clock() - started))
            with self.surface_compatibility_condition:
                if not self.stop_event.is_set() and self.surface_compatibility_enabled:
                    self._wait_for_surface_change(
                        lambda: (
                            self.stop_event.is_set()
                            or not self.surface_compatibility_enabled
                            or self._clock() >= next_status_deadline
                        ),
                        timeout=min(
                            remaining,
                            max(0.0, next_status_deadline - self._clock()),
                        ),
                    )

    def stream_screenshots(self) -> None:
        assert self.stub is not None
        request = self.pb2.ImageFormat(
            format=self.pb2.ImageFormat.RGBA8888,
            width=max(0, self.args.width),
            height=max(0, self.args.height),
            display=max(0, self.args.display),
        )
        backoff = 0.2
        metadata = self.args.metadata
        while not self.stop_event.is_set():
            call = None
            try:
                call = self.stub.streamScreenshot(request, metadata=metadata)
                self.set_active_call(call)
                self.status("streaming", "receiving emulator frames")
                backoff = 0.2
                for image in call:
                    if self.stop_event.is_set():
                        break
                    try:
                        self.frame(image)
                    except BridgeProtocolError as error:
                        self.error(str(error))
                self.set_active_call(None)
                if not self.stop_event.is_set():
                    self.status("connecting", "emulator frame stream ended; reconnecting")
                    self.stop_event.wait(backoff)
                    backoff = min(backoff * 1.8, 3.0)
            except self.grpc.RpcError as error:
                self.set_active_call(None)
                if self.metrics is not None:
                    self.metrics.record_rpc_failure(error, transport="pipe")
                if self.stop_event.is_set():
                    break
                if _rpc_code_is_fatal(error, self.grpc):
                    self.error(_rpc_message(error))
                    self.stop_event.set()
                    break
                self.status("connecting", f"frame stream interrupted: {_rpc_message(error)}")
                self.stop_event.wait(backoff)
                backoff = min(backoff * 1.8, 3.0)
            except (BridgeProtocolError, ValueError) as error:
                self.set_active_call(None)
                self.error(str(error))
                self.stop_event.set()
                break
            finally:
                if call is not None and self.stop_event.is_set():
                    try:
                        call.cancel()
                    except (AttributeError, RuntimeError):
                        pass

    def _sensor_spec(self, command: Mapping[str, Any]) -> tuple[str, str, float, int]:
        sensor = str(command.get("sensor", "")).strip().lower()
        raw_spec = SENSOR_SPECS.get(sensor)
        if raw_spec is None:
            raise BridgeProtocolError(
                "sensor must be one of: " + ", ".join(sorted(SENSOR_SPECS))
            )
        enum_names, unit, maximum = raw_spec
        target = _enum_value(self.pb2.SensorValue, enum_names[0], enum_names[1:])
        supplied_unit = command.get("unit")
        if supplied_unit is not None and str(supplied_unit) != unit:
            raise BridgeProtocolError(
                f"sensor unit for {sensor} must be {unit!r}"
            )
        return sensor, unit, maximum, target

    def _sensor_values(
        self,
        command: Mapping[str, Any],
        *,
        required: bool = True,
    ) -> list[float] | None:
        raw_values = command.get("values")
        if raw_values is None and not required:
            return None
        if not isinstance(raw_values, list) or len(raw_values) != 3:
            raise BridgeProtocolError("sensor values must be a three-element array")
        values = [
            _finite_float(value, name=f"sensor.values[{index}]")
            for index, value in enumerate(raw_values)
        ]
        _, _, maximum, _ = self._sensor_spec(command)
        for index, value in enumerate(values):
            if abs(value) > maximum:
                raise BridgeProtocolError(
                    f"sensor.values[{index}] exceeds the bound ±{maximum}"
                )
        return values

    def _sensor_message(
        self,
        command: Mapping[str, Any],
        *,
        values: Sequence[float] | None,
    ) -> Any:
        _, _, _, target = self._sensor_spec(command)
        kwargs: dict[str, Any] = {"target": target}
        if values is not None:
            kwargs["value"] = self.pb2.ParameterValue(data=list(values))
        try:
            return self.pb2.SensorValue(**kwargs)
        except TypeError:
            # Keep the boundary compatible with simple test doubles and older
            # generated protobuf constructors while preserving the same wire
            # fields.
            message = self.pb2.SensorValue(target=target)
            if values is not None:
                parameter = self.pb2.ParameterValue(data=list(values))
                message.value.CopyFrom(parameter)
            return message

    def _sensor_state_name(self, response: Any) -> str:
        raw_status = getattr(response, "status", 0)
        try:
            status = int(raw_status)
        except (TypeError, ValueError):
            status = 0
        state_owner = getattr(self.pb2.SensorValue, "State", None)
        name_method = getattr(state_owner, "Name", None)
        if callable(name_method):
            try:
                return str(name_method(status)).upper()
            except (KeyError, TypeError, ValueError):
                pass
        names = {0: "OK", -1: "UNKNOWN", -2: "DISABLED", -3: "NO_SERVICE"}
        return names.get(status, f"STATE_{status}")

    def _sensor_response_values(
        self,
        command: Mapping[str, Any],
        response: Any,
    ) -> list[float]:
        _, _, _, expected_target = self._sensor_spec(command)
        raw_target = getattr(response, "target", expected_target)
        try:
            target = int(raw_target)
        except (TypeError, ValueError) as exc:
            raise SensorServiceError(
                "MALFORMED_RESPONSE",
                "getSensor returned an invalid sensor target",
            ) from exc
        if target != expected_target:
            raise SensorServiceError(
                "MALFORMED_RESPONSE",
                "getSensor returned a different sensor target",
            )
        parameter = getattr(response, "value", None)
        raw_values = getattr(parameter, "data", None)
        if raw_values is None or len(raw_values) != 3:
            raise SensorServiceError(
                "MALFORMED_RESPONSE",
                "getSensor returned a value without exactly three components",
            )
        values = [
            _finite_float(value, name=f"getSensor.value[{index}]")
            for index, value in enumerate(raw_values)
        ]
        _, _, maximum, _ = self._sensor_spec(command)
        for index, value in enumerate(values):
            if abs(value) > maximum:
                raise SensorServiceError(
                    "MALFORMED_RESPONSE",
                    f"getSensor.value[{index}] exceeds the bound ±{maximum}",
                )
        return values

    def _get_sensor_values(
        self,
        command: Mapping[str, Any],
        *,
        metadata: Any,
    ) -> list[float]:
        """Read and validate the service value without emitting a host frame."""

        assert self.stub is not None
        sensor, _, _, _ = self._sensor_spec(command)
        response = self.stub.getSensor(
            self._sensor_message(command, values=None),
            metadata=metadata,
            timeout=DEFAULT_RPC_TIMEOUT,
        )
        state = self._sensor_state_name(response)
        if state != "OK":
            raise SensorServiceError(
                state,
                f"getSensor returned {state} for {sensor}",
            )
        return self._sensor_response_values(command, response)

    def _set_sensor_values(
        self,
        command: Mapping[str, Any],
        values: Sequence[float],
        *,
        metadata: Any,
    ) -> None:
        assert self.stub is not None
        self.stub.setSensor(
            self._sensor_message(command, values=values),
            metadata=metadata,
            timeout=DEFAULT_RPC_TIMEOUT,
        )

    def _restore_sensor_baselines(self) -> None:
        """Best-effort restore for manual values before the channel closes."""

        if not self.sensor_baselines or self.stub is None:
            return
        metadata = self.args.metadata
        for sensor, values in tuple(self.sensor_baselines.items()):
            command = {
                "operation": "set",
                "request_id": f"shutdown-{sensor}",
                "sensor": sensor,
                "unit": SENSOR_SPECS[sensor][1],
            }
            try:
                self._set_sensor_values(command, values, metadata=metadata)
            except Exception as error:
                self.error(
                    f"sensor baseline for {sensor} was not restored before bridge close: "
                    f"{_rpc_message(error)}"
                )
        self.sensor_baselines.clear()

    @staticmethod
    def _sensor_request_id(command: Mapping[str, Any]) -> str:
        request_id = command.get("request_id")
        if not isinstance(request_id, str) or not request_id.strip():
            raise BridgeProtocolError("sensor request_id must be a non-empty string")
        if len(request_id) > 128:
            raise BridgeProtocolError("sensor request_id is too long")
        return request_id

    def _write_sensor_response(
        self,
        command: Mapping[str, Any],
        *,
        status: str,
        values: Sequence[float] | None = None,
        rpc_code: str | None = None,
        message: str = "",
    ) -> None:
        sensor = str(command.get("sensor", "")).strip().lower()
        operation = str(command.get("operation", "")).strip().lower()
        header: dict[str, Any] = {
            "type": "sensor",
            "session": self.session,
            "request_id": self._sensor_request_id(command),
            "operation": operation,
            "sensor": sensor,
            "status": status,
            "message": message[:500],
        }
        raw_spec = SENSOR_SPECS.get(sensor)
        if raw_spec is not None:
            header["unit"] = raw_spec[1]
        if values is not None:
            header["values"] = [float(value) for value in values]
        if rpc_code:
            header["rpc_code"] = str(rpc_code)[:64]
        self.write_message(header)

    def _send_sensor_shake(
        self,
        command: Mapping[str, Any],
        *,
        metadata: Any,
    ) -> None:
        sensor, _, _, _ = self._sensor_spec(command)
        if sensor != "acceleration":
            raise BridgeProtocolError("sensor shake is only defined for acceleration")
        values = self._sensor_values(command)
        assert values is not None
        raw_duration = command.get("duration_ms")
        if isinstance(raw_duration, bool) or not isinstance(raw_duration, int):
            raise BridgeProtocolError("sensor duration_ms must be an integer")
        if not MIN_SENSOR_PULSE_MS <= raw_duration <= MAX_SENSOR_PULSE_MS:
            raise BridgeProtocolError(
                f"sensor duration_ms must be between {MIN_SENSOR_PULSE_MS} and {MAX_SENSOR_PULSE_MS}"
            )
        rate_hz = _finite_float(command.get("rate_hz"), name="sensor.rate_hz")
        if not MIN_SENSOR_RATE_HZ <= rate_hz <= MAX_SENSOR_RATE_HZ:
            raise BridgeProtocolError(
                f"sensor rate_hz must be between {MIN_SENSOR_RATE_HZ:g} and {MAX_SENSOR_RATE_HZ:g}"
            )
        sample_count = max(
            1,
            min(
                MAX_SENSOR_PULSE_SAMPLES,
                int(math.ceil(raw_duration / 1000.0 * rate_hz)),
            ),
        )
        interval = raw_duration / 1000.0 / sample_count
        baseline = self._get_sensor_values(command, metadata=metadata)
        pulse_message = self._sensor_message(command, values=values)
        reset_command = dict(command)
        reset_command["values"] = baseline
        attempted = False
        primary_error: BaseException | None = None
        restore_error: BaseException | None = None
        try:
            for _ in range(sample_count):
                if self.stop_event.is_set():
                    break
                attempted = True
                self.stub.setSensor(
                    pulse_message,
                    metadata=metadata,
                    timeout=DEFAULT_RPC_TIMEOUT,
                )
                # Event.wait is cancellable by RuntimeBridge shutdown and
                # remains bounded by the command's validated duration.
                if self.stop_event.wait(interval):
                    break
        except Exception as error:
            primary_error = error
        finally:
            if attempted:
                try:
                    self._set_sensor_values(
                        reset_command,
                        baseline,
                        metadata=metadata,
                    )
                except Exception as reset_error:
                    restore_error = reset_error
        if restore_error is not None:
            primary_detail = (
                f" Pulse RPC also failed: {_rpc_message(primary_error)}."
                if primary_error is not None else ""
            )
            raise SensorRestoreError(
                "The pre-pulse sensor value could not be restored."
                f"{primary_detail} Restore RPC failed: {_rpc_message(restore_error)}"
            )
        if primary_error is not None:
            raise primary_error
        if self.stop_event.is_set():
            return
        self._write_sensor_response(
            command,
            status="ok",
            values=baseline,
            message=f"bounded shake completed and restored its pre-pulse value after {sample_count} sample(s)",
        )

    def _send_sensor(self, command: Mapping[str, Any]) -> None:
        assert self.stub is not None
        operation = str(command.get("operation", "")).strip().lower()
        self._sensor_request_id(command)
        sensor, _, _, _ = self._sensor_spec(command)
        metadata = self.args.metadata
        if operation == "shake":
            self._send_sensor_shake(command, metadata=metadata)
            return
        if operation == "set":
            values = self._sensor_values(command)
            assert values is not None
            if sensor not in self.sensor_baselines:
                self.sensor_baselines[sensor] = self._get_sensor_values(
                    command,
                    metadata=metadata,
                )
            self._set_sensor_values(command, values, metadata=metadata)
            self._write_sensor_response(
                command,
                status="ok",
                values=values,
                message="setSensor accepted by the emulator service",
            )
            return
        if operation == "get":
            values = self._get_sensor_values(command, metadata=metadata)
            self._write_sensor_response(
                command,
                status="ok",
                values=values,
                message="getSensor returned the emulator service value",
            )
            return
        raise BridgeProtocolError(
            f"sensor operation {operation!r} must be set, get, or shake"
        )

    def _touch_message(self, command: Mapping[str, Any]) -> Any:
        points = command.get("touches", [])
        if not isinstance(points, list) or not points:
            raise BridgeProtocolError("touch command needs a non-empty touches array")
        if len(points) > MAX_TOUCHES:
            raise BridgeProtocolError(f"the emulator supports at most {MAX_TOUCHES} touch points")
        message = self.pb2.TouchEvent(display=max(0, _int(command.get("display"), name="display", default=0)))
        for point in points:
            if not isinstance(point, Mapping):
                raise BridgeProtocolError("touch points must be objects")
            touch = message.touches.add()
            touch.x = _int(point.get("x"), name="touch.x")
            touch.y = _int(point.get("y"), name="touch.y")
            touch.identifier = max(0, _int(point.get("identifier"), name="touch.identifier"))
            touch.pressure = max(0, _int(point.get("pressure"), name="touch.pressure", default=1))
            touch.touch_major = max(0, _int(point.get("touch_major"), name="touch_major", default=0))
            touch.touch_minor = max(0, _int(point.get("touch_minor"), name="touch_minor", default=0))
            touch.orientation = _int(point.get("orientation"), name="orientation", default=0)
            expiration = str(point.get("expiration", "never")).lower()
            if expiration in {"never", "never_expire", "1"}:
                touch.expiration = _enum_value(self.pb2.Touch, "NEVER_EXPIRE")
            else:
                touch.expiration = _enum_value(
                    self.pb2.Touch,
                    "EVENT_EXPIRATION_UNSPECIFIED",
                    ("EVENT_EXPIRATION_UNSPECIFIED",),
                )
        return message

    def _key_message(self, command: Mapping[str, Any]) -> Any:
        event_name = str(command.get("event_type", "keypress")).lower()
        explicit_code_type = "code_type" in command
        code_name = str(command.get("code_type", "Mac"))
        event_enum = {
            "keydown": "keydown",
            "keyup": "keyup",
            "keypress": "keypress",
        }.get(event_name)
        if event_enum is None:
            raise BridgeProtocolError(f"unknown key event type {event_name!r}")
        code_aliases = {"usb": ("Usb",), "evdev": ("Evdev",), "xkb": ("XKB",), "win": ("Win",), "mac": ("Mac",)}
        code_key = code_name if code_name in {"Usb", "Evdev", "XKB", "Win", "Mac"} else code_name.lower()
        code_candidates = code_aliases.get(code_key, (code_name, code_name.capitalize()))
        event_candidates = (event_enum, event_enum.capitalize())

        key_code = max(0, _int(command.get("code"), name="code", default=0))
        # KeyEventSender::doSend only reaches sendKeyCode when keycode() > 0.
        # Preserve the host's Mac intent in its command/ledger, but encode the
        # explicit Mac A key as its equivalent Evdev code at this protobuf
        # boundary. All other numeric codes and event phases remain untouched.
        if explicit_code_type and code_name.lower() == "mac" and key_code == 0:
            code_candidates = ("Evdev",)
            key_code = MAC_ZERO_EVDEV_KEYCODE

        message = self.pb2.KeyboardEvent(
            codeType=_enum_value(self.pb2.KeyboardEvent, code_candidates[0], code_candidates[1:]),
            eventType=_enum_value(self.pb2.KeyboardEvent, event_candidates[0], event_candidates[1:]),
            keyCode=key_code,
        )
        return message

    def _stream_input_messages(self, command: Mapping[str, Any]) -> list[Any]:
        """Convert one JSON command into one or more persistent-stream events."""

        kind = str(command.get("type", ""))
        if kind == "touch":
            event = self.pb2.InputEvent()
            event.touch_event.CopyFrom(self._touch_message(command))
            return [event]
        if kind == "key":
            event = self.pb2.InputEvent()
            event.key_event.CopyFrom(self._key_message(command))
            return [event]
        if kind == "key_named":
            key = command.get("key")
            if key not in {"GoBack", "GoHome", "AppSwitch", "Power"}:
                raise BridgeProtocolError("unknown Android system key")
            event = self.pb2.InputEvent()
            event.key_event.CopyFrom(
                self.pb2.KeyboardEvent(
                    key=key,
                    eventType=self.pb2.KeyboardEvent.keypress,
                )
            )
            return [event]
        if kind == "text":
            text = command.get("text")
            if not isinstance(text, str):
                raise BridgeProtocolError("text command needs a string")
            # The protobuf documentation warns that large text bursts can
            # overrun the emulator keyboard buffer. Let the existing unary
            # clipboard path handle long or non-ASCII input.
            if len(text.encode("utf-8")) > 512 or any(ord(char) > 126 for char in text):
                raise BridgeProtocolError("text requires the clipboard/unary path")
            event = self.pb2.InputEvent()
            event.key_event.CopyFrom(self.pb2.KeyboardEvent(text=text))
            return [event]
        if kind == "wheel":
            x = max(0, _int(command.get("x"), name="wheel.x"))
            y = max(0, _int(command.get("y"), name="wheel.y"))
            dx = max(-2048, min(2048, _int(command.get("dx"), name="wheel.dx")))
            dy = max(-2048, min(2048, _int(command.get("dy"), name="wheel.dy")))
            mouse = self.pb2.InputEvent()
            mouse.mouse_event.CopyFrom(
                self.pb2.MouseEvent(
                    x=x,
                    y=y,
                    display=max(0, _int(command.get("display"), name="display", default=0)),
                )
            )
            wheel = self.pb2.InputEvent()
            wheel.wheel_event.CopyFrom(
                self.pb2.WheelEvent(
                    dx=dx,
                    dy=dy,
                    display=max(0, _int(command.get("display"), name="display", default=0)),
                )
            )
            return [mouse, wheel]
        raise BridgeProtocolError(f"input command {kind!r} is not supported by streamInputEvent")

    @staticmethod
    def _streamable(command: Mapping[str, Any]) -> bool:
        kind = str(command.get("type", ""))
        if kind in {"touch", "key", "key_named", "wheel"}:
            return True
        if kind == "text":
            text = command.get("text")
            return isinstance(text, str) and len(text.encode("utf-8")) <= 512 and all(ord(char) <= 126 for char in text)
        return False

    def _stream_input_iterator(self, first: dict[str, Any]) -> Iterable[Any]:
        """Yield until an unsupported unary command becomes a stream barrier."""

        self.input_stream_started = True
        command: dict[str, Any] | None = first
        while command is not None and not self.stop_event.is_set():
            if not self._streamable(command):
                self.pending_unary_command = command
                return
            try:
                messages = self._stream_input_messages(command)
            except BridgeProtocolError as error:
                self.pending_unary_command = command
                self.input_stream_protocol_error = error
                return
            if not self.input_stream_commands or self.input_stream_commands[-1] is not command:
                self.input_stream_commands.append(command)
            for message in messages:
                # Once this counter is non-zero, a stream RPC failure may
                # have executed a prefix. Replaying the whole command batch
                # would duplicate a tap, key transition or text injection.
                self.input_stream_messages_yielded += 1
                yield message
            command = self.input_queue.get()

    @classmethod
    def _is_idempotent_release(cls, command: Mapping[str, Any]) -> bool:
        """Return whether repeating ``command`` only clears guest state."""

        kind = str(command.get("type", ""))
        if kind == "touch":
            return cls._is_touch_release(command)
        if kind == "key":
            return str(command.get("event_type", "keypress")).lower() == "keyup"
        return False

    @classmethod
    def _depends_on_uncertain_prefix(
        cls,
        command: Mapping[str, Any],
        uncertain_commands: Sequence[Mapping[str, Any]],
    ) -> bool:
        """Identify queued positive input whose state depends on the prefix.

        The stream has no per-event acknowledgement.  A queued touch update
        for an identifier mentioned by the uncertain prefix could therefore
        move or reassert a contact that recovery is trying to release.  The
        same applies to a key transition for an uncertain key.  Other input
        domains remain replayable because they were never passed to the
        stream iterator after the failed prefix; discarding the whole input
        queue would lose unrelated user actions.
        """

        if cls._is_idempotent_release(command):
            return False
        kind = str(command.get("type", ""))
        if kind == "touch":
            positive_ids: set[int] = set()
            points = command.get("touches", [])
            if isinstance(points, list):
                for point in points:
                    if not isinstance(point, Mapping):
                        continue
                    try:
                        if int(point.get("pressure", 1)) > 0:
                            positive_ids.add(max(0, int(point.get("identifier", 0))))
                    except (TypeError, ValueError):
                        continue
            if not positive_ids:
                return False
            uncertain_ids: set[int] = set()
            for prefix in uncertain_commands:
                if str(prefix.get("type", "")) != "touch":
                    continue
                prefix_points = prefix.get("touches", [])
                if not isinstance(prefix_points, list):
                    continue
                for point in prefix_points:
                    if not isinstance(point, Mapping):
                        continue
                    try:
                        uncertain_ids.add(max(0, int(point.get("identifier", 0))))
                    except (TypeError, ValueError):
                        continue
            return bool(positive_ids & uncertain_ids)
        if kind == "key":
            event_type = str(command.get("event_type", "keypress")).lower()
            if event_type == "keyup":
                return False
            try:
                identity = (
                    max(0, int(command.get("code", 0))),
                    str(command.get("code_type", "mac")),
                )
            except (TypeError, ValueError):
                return False
            for prefix in uncertain_commands:
                if str(prefix.get("type", "")) != "key":
                    continue
                prefix_event = str(prefix.get("event_type", "keypress")).lower()
                if prefix_event == "keyup":
                    continue
                try:
                    prefix_identity = (
                        max(0, int(prefix.get("code", 0))),
                        str(prefix.get("code_type", "mac")),
                    )
                except (TypeError, ValueError):
                    continue
                if identity == prefix_identity:
                    return True
            return False
        return False

    def _drain_after_uncertain_stream_prefix(
        self,
        uncertain_commands: Sequence[Mapping[str, Any]],
    ) -> tuple[list[dict[str, Any]], int]:
        """Filter the bounded post-prefix snapshot without a global reset.

        Idempotent releases and commands unrelated to the uncertain touch or
        key identities stay in their original order and are replayed through
        unary input.  Only dependent positive transitions are dropped.  This
        is deliberately a bounded snapshot: commands arriving after this
        method returns are handled by the normal unary path.

        Returns ``(replayable_commands, dropped_count)``.
        """

        candidates: list[dict[str, Any]] = []
        if self.pending_unary_command is not None:
            candidates.append(self.pending_unary_command)
            self.pending_unary_command = None
        candidates.extend(self.input_queue.drain())
        replayable: list[dict[str, Any]] = []
        dropped = 0
        for command in candidates:
            if self._depends_on_uncertain_prefix(command, uncertain_commands):
                dropped += 1
            else:
                replayable.append(command)
        return replayable, dropped

    def _requeue_stream_commands(
        self,
        *,
        replay_stream: bool,
        extra_commands: Sequence[dict[str, Any]] = (),
    ) -> list[dict[str, Any]]:
        """Requeue only commands known not to have reached the guest.

        The return value is a bounded batch that could not be prepended
        without blocking. The input worker sends that batch directly through
        unary RPCs, which preserves ordering relative to commands still in
        ``input_queue``. ``extra_commands`` is used for the filtered,
        post-prefix snapshot; it contains no dependent positive transitions.
        """

        commands = list(self.input_stream_commands) if replay_stream else []
        commands.extend(extra_commands)
        if self.pending_unary_command is not None:
            # The barrier was read after the streamed batch. Reinsert it after
            # that batch so a fallback cannot move clipboard/text ahead of a
            # touch-up or key-up that was already accepted by the iterator.
            if not commands or commands[-1] is not self.pending_unary_command:
                commands.append(self.pending_unary_command)
            self.pending_unary_command = None
        if commands and self.input_queue.put_front_batch(commands):
            commands = []
        self.input_stream_commands.clear()
        return commands

    @staticmethod
    def _uncertain_release_commands(commands: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
        """Build idempotent releases for events consumed before stream failure.

        A key-up or touch-up can safely be repeated. A key-down, touch move,
        text injection or wheel event cannot: repeating it can change game
        state. For uncertain touch commands, release every ID mentioned by the
        command; releasing an ID that was not accepted is harmless and leaves
        the guest in a known non-contact state.
        """

        touch_ids_by_display: dict[int, set[int]] = {}
        key_releases: set[tuple[int, str]] = set()
        for command in commands:
            kind = str(command.get("type", ""))
            if kind == "touch":
                points = command.get("touches", [])
                if not isinstance(points, list):
                    continue
                try:
                    display = max(0, int(command.get("display", 0)))
                except (TypeError, ValueError):
                    display = 0
                display_ids = touch_ids_by_display.setdefault(display, set())
                for point in points:
                    if not isinstance(point, Mapping):
                        continue
                    try:
                        display_ids.add(max(0, int(point.get("identifier", 0))))
                    except (TypeError, ValueError):
                        continue
            elif kind == "key":
                event_type = str(command.get("event_type", "keypress")).lower()
                if event_type not in {"keydown", "keyup"}:
                    continue
                try:
                    code = max(0, int(command.get("code", 0)))
                except (TypeError, ValueError):
                    continue
                key_type = str(command.get("code_type", "mac"))
                key_releases.add((code, key_type))

        recovery: list[dict[str, Any]] = []
        for display, touch_ids in sorted(touch_ids_by_display.items()):
            # sendTouch has a bounded MAX_TOUCHES payload. Split an unusual
            # uncertain stream batch into finite chunks rather than allowing
            # recovery itself to fail validation and leave a contact held.
            identifiers = sorted(touch_ids)
            for offset in range(0, len(identifiers), MAX_TOUCHES):
                recovery.append({
                    "type": "touch",
                    "display": display,
                    "touches": [
                        {
                            "identifier": identifier,
                            "x": 0,
                            "y": 0,
                            "pressure": 0,
                            "touch_major": 0,
                            "touch_minor": 0,
                            "orientation": 0,
                            "expiration": "never",
                        }
                        for identifier in identifiers[offset : offset + MAX_TOUCHES]
                    ],
                })
        recovery.extend(
            {
                "type": "key",
                "code": code,
                "event_type": "keyup",
                "code_type": code_type,
            }
            for code, code_type in sorted(key_releases)
        )
        return recovery

    @staticmethod
    def _is_touch_release(command: Mapping[str, Any]) -> bool:
        points = command.get("touches", [])
        if not isinstance(points, list) or not points:
            return False
        for point in points:
            if not isinstance(point, Mapping):
                return False
            try:
                if int(point.get("pressure", 1)) != 0:
                    return False
            except (TypeError, ValueError):
                return False
        return True

    def _send_touch_release_with_retries(
        self,
        command: Mapping[str, Any],
        *,
        first_error: BaseException | None = None,
    ) -> bool:
        """Attempt one idempotent touch release a bounded number of times.

        ``sendTouch`` is unary and has no guest-state acknowledgement.  A
        failed call therefore leaves delivery uncertain; retrying a pressure-0
        frame is safe, while replaying the original positive frame is not.
        ``first_error`` records an attempt that already happened so the total
        number of calls remains bounded.
        """

        attempts = 1 if first_error is not None else 0
        last_error = first_error
        while attempts < MAX_TOUCH_RECOVERY_ATTEMPTS:
            attempts += 1
            try:
                self.send_input(command)
                return True
            except self.grpc.RpcError as error:
                last_error = error
        if last_error is not None:
            self.error(
                "touch release recovery exhausted after "
                f"{attempts} attempt(s): {_rpc_message(last_error)}"
            )
        return False

    def _recover_touch_after_rpc_failure(
        self,
        command: Mapping[str, Any],
        *,
        first_error: BaseException | None = None,
    ) -> None:
        """Fail closed after an uncertain unary touch transition.

        The failed command is the only delivery evidence available at this
        layer.  Release every identifier mentioned by it, split by the
        protocol's point limit, and never replay its positive transition.
        """

        for index, release in enumerate(self._uncertain_release_commands([command])):
            # If the failed command was itself a release, count that failed
            # RPC toward the first release chunk's bounded retry budget. A
            # positive command has no safe replay attempt to count here.
            prior_error = first_error if index == 0 and self._is_touch_release(command) else None
            self._send_touch_release_with_retries(release, first_error=prior_error)

    def _send_known_safe_commands(self, commands: Sequence[Mapping[str, Any]]) -> None:
        """Send a short fallback batch before later queued commands.

        Touch commands in this path are release-only recovery frames.  Keep a
        failed release from aborting the rest of the bounded fail-closed
        cleanup; non-touch failures preserve the existing exception contract.
        """

        for command in commands:
            if str(command.get("type", "")) == "touch" and self._is_touch_release(command):
                self._send_touch_release_with_retries(command)
            else:
                self.send_input(command)

    def _send_input_with_transport(self, first: dict[str, Any]) -> None:
        """Use streamInputEvent when available, then fall back to unary RPCs."""

        if self.stream_input_enabled is False or not self._streamable(first):
            self.send_input(first)
            return
        # Install the first command before invoking gRPC. An UNIMPLEMENTED
        # server may reject the method before it ever asks the iterator for a
        # message; retaining this entry permits a lossless replay only when
        # the iterator yielded no event. Once a prefix was yielded, the
        # failure path deliberately drops uncertain non-idempotent commands.
        self.input_stream_commands = [first]
        self.input_stream_started = False
        self.input_stream_messages_yielded = 0
        self.input_stream_protocol_error = None
        try:
            # streamInputEvent is stream-unary. The iterator remains alive for
            # the player session and closes at a unary-only command boundary.
            self.stub.streamInputEvent(
                self._stream_input_iterator(first),
                metadata=self.args.metadata,
            )
            if self.input_stream_protocol_error is not None:
                # The generator stopped after recording a conversion error;
                # surface it through the existing bounded protocol-recovery
                # path instead of treating a normal stream return as success.
                raise self.input_stream_protocol_error
            self.stream_input_enabled = True
        except self.grpc.RpcError as error:
            message = _rpc_message(error)
            code = error.code() if callable(getattr(error, "code", None)) else None
            unimplemented = code == getattr(self.grpc.StatusCode, "UNIMPLEMENTED", object())
            uncertain = self.input_stream_messages_yielded > 0
            uncertain_commands = list(self.input_stream_commands) if uncertain else []
            if uncertain:
                # The server may have executed a prefix. Release the
                # uncertain events first, then replay only the bounded queue
                # snapshot entries that are unrelated to those touch/key
                # identities. Dependent positive transitions are discarded;
                # they could otherwise reassert a contact after recovery.
                replayable, dropped_dependent = self._drain_after_uncertain_stream_prefix(
                    uncertain_commands
                )
                safe_replay = self._requeue_stream_commands(
                    replay_stream=False,
                    extra_commands=replayable,
                )
                self._send_known_safe_commands(self._uncertain_release_commands(uncertain_commands))
            elif unimplemented:
                # An explicit UNIMPLEMENTED before the iterator is consumed
                # proves that no event reached the guest, so keep the
                # lossless unary fallback for the first command.
                dropped_dependent = 0
                safe_replay = self._requeue_stream_commands(replay_stream=True)
            else:
                # A transient transport failure before the first yield does
                # not establish a replay-safe contract. Preserve an
                # idempotent release, but do not replay a positive tap,
                # key-down, text or wheel command. The command is removed from
                # the stream ledger below; later stdin commands remain queued.
                dropped_dependent = 0 if self._is_idempotent_release(first) else 1
                self._requeue_stream_commands(replay_stream=False)
                safe_replay = [first] if self._is_idempotent_release(first) else []
            if safe_replay:
                self._send_known_safe_commands(safe_replay)
            if unimplemented:
                self.stream_input_enabled = False
                detail = "streamInputEvent unavailable (UNIMPLEMENTED); using unary input RPCs"
                if uncertain:
                    detail = (
                        "streamInputEvent returned UNIMPLEMENTED after an input prefix; "
                        "uncertain events were not replayed; using unary input RPCs"
                    )
                if uncertain and dropped_dependent:
                    detail += f"; dropped {dropped_dependent} dependent queued input command(s)"
                self.status(
                    "streaming",
                    detail,
                )
            elif not self.stop_event.is_set():
                # A transient failure after a prefix is intentionally
                # fail-closed: uncertain non-idempotent events are dropped,
                # while bounded key/touch releases restore a safe state.
                self.stream_input_enabled = False
                detail = "input stream interrupted; uncertain events were not replayed"
                if not uncertain:
                    detail = (
                        "input stream interrupted before any event; no positive input was replayed; "
                        "using unary input RPCs"
                    )
                if uncertain and dropped_dependent:
                    detail += f"; dropped {dropped_dependent} dependent queued input command(s)"
                self.status("streaming", f"{detail}: {message}")
        except AttributeError:
            uncertain = self.input_stream_messages_yielded > 0
            uncertain_commands = list(self.input_stream_commands) if uncertain else []
            if uncertain:
                replayable, dropped_dependent = self._drain_after_uncertain_stream_prefix(
                    uncertain_commands
                )
                safe_replay = self._requeue_stream_commands(
                    replay_stream=False,
                    extra_commands=replayable,
                )
                self._send_known_safe_commands(self._uncertain_release_commands(uncertain_commands))
            else:
                # AttributeError means this generated gRPC binding has no
                # stream method at all; no RPC was made, so unary replay is
                # known safe and remains the documented compatibility path.
                dropped_dependent = 0
                safe_replay = self._requeue_stream_commands(replay_stream=True)
            if safe_replay:
                self._send_known_safe_commands(safe_replay)
            self.stream_input_enabled = False
            detail = "streamInputEvent unavailable in this gRPC binding; using unary input RPCs"
            if uncertain:
                detail = (
                    "streamInputEvent binding failed after an input prefix; uncertain events "
                    "were not replayed; using unary input RPCs"
                )
                if dropped_dependent:
                    detail += f"; dropped {dropped_dependent} dependent queued input command(s)"
            self.status(
                "streaming",
                detail,
            )
        except BridgeProtocolError as error:
            uncertain = self.input_stream_messages_yielded > 0
            uncertain_commands = list(self.input_stream_commands) if uncertain else []
            if uncertain:
                replayable, dropped_dependent = self._drain_after_uncertain_stream_prefix(
                    uncertain_commands
                )
                safe_replay = self._requeue_stream_commands(
                    replay_stream=False,
                    extra_commands=replayable,
                )
                self._send_known_safe_commands(self._uncertain_release_commands(uncertain_commands))
            else:
                # A protocol conversion error is not evidence that the
                # guest accepted the first positive event. Keep only a
                # release; a later command can be retried through the unary
                # path once the stream is disabled.
                dropped_dependent = 0 if self._is_idempotent_release(first) else 1
                self._requeue_stream_commands(replay_stream=False)
                safe_replay = [first] if self._is_idempotent_release(first) else []
            if safe_replay:
                self._send_known_safe_commands(safe_replay)
            self.stream_input_enabled = False
            detail = (
                "input stream rejected; uncertain events were not replayed"
                if uncertain
                else "input stream rejected before any event; no positive input was replayed"
            )
            if uncertain and dropped_dependent:
                detail += f"; dropped {dropped_dependent} dependent queued input command(s)"
            self.status("streaming", f"{detail}; using unary input RPCs: {error}")
        finally:
            self.input_stream_commands.clear()
            self.input_stream_started = False
            self.input_stream_messages_yielded = 0
            self.input_stream_protocol_error = None

    def send_input(self, command: Mapping[str, Any]) -> None:
        assert self.stub is not None
        kind = str(command.get("type", ""))
        metadata = self.args.metadata
        if kind == "touch":
            self.stub.sendTouch(self._touch_message(command), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
        elif kind == "wheel":
            x = max(0, _int(command.get("x"), name="wheel.x"))
            y = max(0, _int(command.get("y"), name="wheel.y"))
            dx = max(-2048, min(2048, _int(command.get("dx"), name="wheel.dx")))
            dy = max(-2048, min(2048, _int(command.get("dy"), name="wheel.dy")))
            self.stub.sendMouse(self.pb2.MouseEvent(x=x, y=y), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
            self.stub.injectWheel(iter([self.pb2.WheelEvent(dx=dx, dy=dy)]), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
        elif kind == "key":
            self.stub.sendKey(self._key_message(command), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
        elif kind == "text":
            text = command.get("text")
            if not isinstance(text, str):
                raise BridgeProtocolError("text command needs a string")
            if len(text.encode("utf-8")) > 512 or any(ord(char) > 126 for char in text):
                # The emulator key translation API only guarantees printable
                # ASCII. Transfer Unicode/long input through Android's real
                # clipboard and Ctrl+V instead of silently dropping glyphs.
                self.stub.setClipboard(self.pb2.ClipData(text=text), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
                for code, event in [(29, "keydown"), (47, "keypress"), (29, "keyup")]:
                    self.stub.sendKey(self._key_message({"code": code, "code_type": "evdev", "event_type": event}), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
            else:
                self.stub.sendKey(self.pb2.KeyboardEvent(text=text), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
        elif kind == "key_named":
            key = command.get("key")
            if key not in {"GoBack", "GoHome", "AppSwitch", "Power"}:
                raise BridgeProtocolError("unknown Android system key")
            self.stub.sendKey(self.pb2.KeyboardEvent(key=key, eventType=self.pb2.KeyboardEvent.keypress), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
        elif kind in {"clipboard", "set_clipboard"}:
            text = command.get("text")
            if not isinstance(text, str):
                raise BridgeProtocolError("clipboard command needs a string")
            self.stub.setClipboard(self.pb2.ClipData(text=text), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
        elif kind == "clipboard_get":
            time.sleep(0.15)
            value = self.stub.getClipboard(self.pb2.google_dot_protobuf_dot_empty__pb2.Empty(), metadata=metadata, timeout=DEFAULT_RPC_TIMEOUT)
            self.write_message({"type": "clipboard", "session": self.session, "message": value.text[:65536]})
        elif kind == "sensor":
            self._queue_sensor_command(command)
        else:
            raise BridgeProtocolError(f"unknown input command {kind!r}")

    def _write_sensor_error(self, command: Mapping[str, Any], error: BaseException) -> None:
        request_id = command.get("request_id")
        if not isinstance(request_id, str):
            request_id = ""
        code: str | None = None
        if isinstance(error, SensorServiceError):
            code = error.code
            message = error.message
        else:
            code_getter = getattr(error, "code", None)
            raw_code = code_getter() if callable(code_getter) else None
            code = getattr(raw_code, "name", None) or (str(raw_code) if raw_code else None)
            rpc_error_type = getattr(self.grpc, "RpcError", ()) if self.grpc is not None else ()
            message = _rpc_message(error) if rpc_error_type and isinstance(error, rpc_error_type) else str(error)
        header: dict[str, Any] = {
            "type": "sensor",
            "session": self.session,
            "request_id": request_id,
            "operation": str(command.get("operation", "")).strip().lower(),
            "sensor": str(command.get("sensor", "")).strip().lower(),
            "status": "error",
            "message": message[:500],
        }
        if code:
            header["rpc_code"] = str(code)[:64]
        raw_spec = SENSOR_SPECS.get(header["sensor"])
        if raw_spec is not None:
            header["unit"] = raw_spec[1]
        self.write_message(header)

    def _queue_sensor_command(self, command: Mapping[str, Any]) -> bool:
        """Place one sensor operation on the bounded serialized sensor FIFO.

        Sensor pulses may occupy the gRPC service for the validated pulse
        window. They therefore do not run on the ordered touch/key writer.
        The sensor FIFO remains one writer so baseline capture, pulse writes,
        and restore cannot race with another sensor operation.
        """

        queued = dict(command)
        if self.stop_event.is_set():
            self._write_sensor_error(
                queued,
                SensorServiceError("CANCELLED", "sensor command cancelled during bridge shutdown"),
            )
            return False
        try:
            self.sensor_queue.put_nowait(queued)
            return True
        except queue.Full:
            self._write_sensor_error(
                queued,
                SensorServiceError("QUEUE_FULL", "bounded sensor command queue is full"),
            )
            return False

    def _cancel_queued_sensor_commands(self) -> None:
        """Publish cancellation for sensor commands that never reached RPC."""

        while True:
            try:
                command = self.sensor_queue.get_nowait()
            except queue.Empty:
                return
            try:
                if command is not None:
                    self._write_sensor_error(
                        command,
                        SensorServiceError(
                            "CANCELLED",
                            "sensor command cancelled during bridge shutdown",
                        ),
                    )
            finally:
                self.sensor_queue.task_done()

    def sensor_worker(self) -> None:
        """Serialize sensor RPCs without stalling the touch/key input writer."""

        while True:
            try:
                command = self.sensor_queue.get(timeout=0.1)
            except queue.Empty:
                if self.stop_event.is_set():
                    return
                continue
            try:
                if command is None:
                    return
                if self.stop_event.is_set():
                    self._write_sensor_error(
                        command,
                        SensorServiceError(
                            "CANCELLED",
                            "sensor command cancelled during bridge shutdown",
                        ),
                    )
                    continue
                try:
                    self._send_sensor(command)
                except self.grpc.RpcError as error:
                    self._write_sensor_error(command, error)
                except BridgeProtocolError as error:
                    self._write_sensor_error(command, error)
                except Exception as error:
                    # A malformed test double or an unexpected generated
                    # binding failure must not kill the worker and strand the
                    # remaining bounded sensor FIFO.
                    self._write_sensor_error(
                        command,
                        SensorServiceError("INTERNAL", str(error)),
                    )
            finally:
                self.sensor_queue.task_done()

    def input_worker(self) -> None:
        while not self.stop_event.is_set():
            command = self.pending_unary_command
            self.pending_unary_command = None
            if command is None:
                command = self.input_queue.get()
            if command is None:
                break
            try:
                self._send_input_with_transport(command)
            except self.grpc.RpcError as error:
                if str(command.get("type", "")) == "sensor":
                    self._write_sensor_error(command, error)
                    continue
                if str(command.get("type", "")) == "touch":
                    self._recover_touch_after_rpc_failure(
                        command,
                        first_error=error,
                    )
                if not self.stop_event.is_set():
                    self.error(f"input RPC failed: {_rpc_message(error)}")
            except BridgeProtocolError as error:
                if str(command.get("type", "")) == "sensor":
                    self._write_sensor_error(command, error)
                else:
                    self.error(str(error))

    def run(self) -> int:
        try:
            if not self.connect():
                if self.stop_event.is_set():
                    self._set_exit_reason("fatal_rpc")
                self._record_exit_reason()
                if self.metrics is not None:
                    self.metrics.stop()
                return 1
            self.stream_thread = threading.Thread(target=self.display_loop, name="orbit-grpc-frames", daemon=True)
            self.input_thread = threading.Thread(target=self.input_worker, name="orbit-grpc-input", daemon=True)
            if getattr(self.args, "transport", "pipe") == "iosurface":
                self.notification_thread = threading.Thread(
                    target=self.notification_stream_loop,
                    name="orbit-grpc-notifications",
                    daemon=True,
                )
                self.notification_thread.start()
            self.stream_thread.start()
            self.sensor_thread = threading.Thread(
                target=self.sensor_worker,
                name="orbit-grpc-sensors",
                daemon=True,
            )
            self.sensor_thread.start()
            self.input_thread.start()
            for line in sys.stdin:
                if self.stop_event.is_set():
                    break
                try:
                    command = json.loads(line)
                except json.JSONDecodeError:
                    self.error("input is not valid JSON")
                    continue
                if not isinstance(command, dict):
                    self.error("input command must be a JSON object")
                    continue
                if command.get("session") not in {None, self.session}:
                    self.error("stale input command rejected")
                    continue
                # ACKs must be handled before the input queue. Input RPCs can
                # block on the emulator and would otherwise prevent the
                # serialized MMAP producer from advancing.
                if command.get("type") == "frame-consumed":
                    try:
                        self.acknowledge_frame(command)
                    except BridgeProtocolError:
                        pass
                    continue
                if command.get("type") == "stop":
                    self._set_exit_reason("stop")
                    break
                if command.get("type") == "surface-compatibility":
                    try:
                        self.configure_surface_compatibility(command)
                    except BridgeProtocolError as error:
                        self.error(str(error))
                    continue
                self.input_queue.put(command)
            else:
                # Normal iteration termination means the host closed the
                # command pipe. This is a lifecycle signal, so the bridge
                # must exit rather than becoming an orphan keepalive owner.
                self._set_exit_reason("eof")
        except (BrokenPipeError, OSError):
            self._set_exit_reason("io_error")
        finally:
            self.stop_event.set()
            with self.mmap_ack_condition:
                self.mmap_ack_condition.notify_all()
            with self.surface_compatibility_condition:
                self.surface_compatibility_condition.notify_all()
            self.cancel_active_call()
            self.cancel_notification_call()
            self.input_queue.close()
            if self.stream_thread is not None:
                self.stream_thread.join(timeout=1.5)
            if self.input_thread is not None:
                self.input_thread.join(timeout=1.5)
            pending_sensor = self.pending_unary_command
            self.pending_unary_command = None
            if (
                pending_sensor is not None
                and str(pending_sensor.get("type", "")) == "sensor"
            ):
                self._write_sensor_error(
                    pending_sensor,
                    SensorServiceError(
                        "CANCELLED",
                        "sensor command cancelled during bridge shutdown",
                    ),
                )
            # No new sensor command can be queued after stop_event is set and
            # the ordered input worker has stopped. Signal the bounded sensor
            # FIFO, then let an in-flight pulse observe stop_event and restore
            # its captured baseline while the channel is still usable.
            try:
                self.sensor_queue.put_nowait(None)
            except queue.Full:
                self._cancel_queued_sensor_commands()
                self.sensor_queue.put_nowait(None)
            if self.sensor_thread is not None:
                self.sensor_thread.join(timeout=1.5)
            if self.sensor_thread is None or not self.sensor_thread.is_alive():
                self._restore_sensor_baselines()
            elif self.sensor_baselines:
                self.error(
                    "sensor baselines were not restored because the sensor worker "
                    "did not stop within the bounded shutdown window"
                )
            if self.channel is not None:
                self.channel.close()
            if self.notification_thread is not None:
                self.notification_thread.join(timeout=1.5)
            self._record_exit_reason()
            if self.metrics is not None:
                self.metrics.stop()
            self.status("stopped", "bridge stopped")
        return 0


def _load_grpc_modules() -> tuple[Any, Any, Any]:
    try:
        import grpc  # type: ignore
    except ImportError as error:  # pragma: no cover - exercised by packaging, not unit tests
        raise RuntimeError("grpcio is missing; run RuntimeBridge/bootstrap.sh") from error

    generated = pathlib.Path(__file__).resolve().parent / "generated"
    sys.path.insert(0, str(generated))
    try:
        import emulator_controller_pb2 as pb2  # type: ignore
        import emulator_controller_pb2_grpc as pb2_grpc  # type: ignore
    except ImportError as error:  # pragma: no cover - packaging guard
        raise RuntimeError("generated gRPC bindings are missing; run RuntimeBridge/bootstrap.sh") from error
    return grpc, pb2, pb2_grpc


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--grpc-port", type=int, required=True)
    parser.add_argument("--token-file")
    parser.add_argument("--session")
    parser.add_argument("--width", type=int, default=0)
    parser.add_argument("--height", type=int, default=0)
    parser.add_argument("--display", type=int, default=0)
    parser.add_argument("--source-row-order", choices=("top_down", "bottom_up"), default="top_down")
    parser.add_argument("--connect-timeout", type=float, default=DEFAULT_CONNECT_TIMEOUT)
    parser.add_argument("--transport", choices=("pipe", "mmap", "iosurface"), default="pipe")
    parser.add_argument("--mmap-path", help="native-owned private RGBA file for --transport mmap")
    parser.add_argument("--mmap-fps", type=float, default=DEFAULT_MMAP_FPS)
    parser.add_argument("--mmap-ack-timeout", type=float, default=DEFAULT_MMAP_ACK_TIMEOUT)
    parser.add_argument("--mmap-rpc-timeout", type=float, default=DEFAULT_RPC_TIMEOUT)
    parser.add_argument("--mmap-startup-grace", type=float, default=DEFAULT_MMAP_STARTUP_GRACE)
    parser.add_argument("--mmap-startup-retry-delay", type=float, default=DEFAULT_MMAP_STARTUP_RETRY_DELAY)
    parser.add_argument(
        "--metrics-path",
        type=_absolute_local_path,
        help="optional absolute local JSON path for capture-stage metrics",
    )
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        if not args.session:
            args.session = os.urandom(16).hex()
        args.metadata = _load_metadata_with_retry(
            args.token_file,
            grpc_port=args.grpc_port,
            timeout=args.connect_timeout,
        )
        grpc, pb2, pb2_grpc = _load_grpc_modules()
        bridge = RuntimeBridge(args, grpc, pb2, pb2_grpc)
        return bridge.run()
    except (BridgeProtocolError, OSError, RuntimeError) as error:
        # Before a RuntimeBridge instance exists there is no framed status
        # channel yet. Keep this text terse and credential-free for stderr.
        print(f"RuntimeBridge: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
