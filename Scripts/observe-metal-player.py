#!/usr/bin/env python3
"""Bounded host-only observer for one visible MeoMeoPlayer Metal instance.

The observer does not use ADB, launch or stop processes, access the guest, or
change runtime state.  It fences one per-instance player PID and the selected
runtime session, then records host CPU/RSS and the optional current physical
footprint via ``proc_pid_rusage`` plus the player-owned Metal metrics file.
The metrics file is diagnostic evidence from the Metal display bridge;
the observer never turns received-frame counts into FPS.
"""
from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import dataclasses
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
from typing import Any, Mapping, Sequence
from urllib.parse import unquote, urlparse


SCHEMA = "meomeoplayer.metal-player-observer.v1"
DEFAULT_SESSION = Path(os.path.expanduser(
    "~/Library/Application Support/MeoMeoPlayer/Runtime/instances/"
    "D53B5E9D-2953-4C9F-AAB0-2B74824B9E73/runtime/session.json"
))
PLAYER_BUNDLE_NAME = "MeoMeo Android Device.app"
PLAYER_EXECUTABLE_NAME = "MeoMeoPlayer"
MAX_DURATION_SECONDS = 3_600
MAX_INTERVAL_SECONDS = 30.0
MIN_INTERVAL_SECONDS = 0.5
METRICS_GRACE_SECONDS = 10.0
METRICS_MAX_AGE_SECONDS = 5.0
# The formal soak invocation uses a two-second cadence.  This cap keeps even
# a long run's raw host observations bounded while retaining the complete
# 10-15 minute window and a little headroom for a final gate.
MAX_OBSERVATIONS = 1_801
MIN_SOAK_SECONDS = 900
CHECKPOINT_INTERVAL_SECONDS = 30.0
MAX_RECENT_INTERVALS = 64
EXPECTED_ACTIVITY_RUNS = 9
ACTIVITY_REPORT_SCHEMA = "meomeoplayer.android-performance-workloads.v1"
UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-"
    r"[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$"
)

# These definitions intentionally mirror the macOS 27 SDK's
# ``sys/resource.h`` and ``libproc.h`` contract:
#
#   int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);
#   RUSAGE_INFO_V0 == 0;
#   struct rusage_info_v0 {
#       uint8_t  ri_uuid[16];
#       uint64_t ri_user_time;
#       uint64_t ri_system_time;
#       uint64_t ri_pkg_idle_wkups;
#       uint64_t ri_interrupt_wkups;
#       uint64_t ri_pageins;
#       uint64_t ri_wired_size;
#       uint64_t ri_resident_size;
#       uint64_t ri_phys_footprint;
#       uint64_t ri_proc_start_abstime;
#       uint64_t ri_proc_exit_abstime;
#   };
#
# The v0 buffer is used deliberately: it provides current physical footprint
# without invoking a peak/allocation profiler or freezing the target.
RUSAGE_INFO_V0 = 0
PHYSICAL_FOOTPRINT_SOURCE = (
    "libproc.proc_pid_rusage:RUSAGE_INFO_V0.ri_phys_footprint"
)


class _RusageInfoV0(ctypes.Structure):
    _fields_ = [
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
    ]


@dataclasses.dataclass(frozen=True)
class PhysicalFootprint:
    bytes: int | None
    source: str | None
    unavailable_reason: str | None = None


_libproc: Any | None = None
_libproc_load_error: str | None = None


class ObserverError(RuntimeError):
    pass


def _load_libproc() -> Any | None:
    """Load libproc once, returning ``None`` when the optional API is unavailable."""
    global _libproc, _libproc_load_error
    if _libproc is not None or _libproc_load_error is not None:
        return _libproc
    if sys.platform != "darwin":
        _libproc_load_error = f"unsupported platform: {sys.platform}"
        return None
    try:
        library_name = ctypes.util.find_library("proc") or "/usr/lib/libproc.dylib"
        library = ctypes.CDLL(library_name, use_errno=True)
        function = library.proc_pid_rusage
        function.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
        function.restype = ctypes.c_int
        _libproc = library
        return library
    except (OSError, AttributeError) as error:
        _libproc_load_error = redact(error)
        return None


def read_physical_footprint(pid: int) -> PhysicalFootprint:
    """Read current physical footprint without profiling or suspending ``pid``.

    ``proc_pid_rusage`` is a point-in-time accounting query.  It does not
    freeze the target and is intentionally independent of RSS from ``ps``.
    This measurement is optional: a platform/API/permission failure is
    represented in the observation and never invalidates identity or metrics
    gates.
    """
    if pid <= 0:
        return PhysicalFootprint(None, None, "pid must be positive")
    library = _load_libproc()
    if library is None:
        return PhysicalFootprint(
            None,
            None,
            _libproc_load_error or "libproc is unavailable",
        )
    info = _RusageInfoV0()
    ctypes.set_errno(0)
    try:
        result = library.proc_pid_rusage(
            int(pid), RUSAGE_INFO_V0, ctypes.byref(info)
        )
    except (OSError, ctypes.ArgumentError) as error:
        return PhysicalFootprint(None, None, redact(error))
    if result != 0:
        error_number = ctypes.get_errno()
        reason = f"proc_pid_rusage failed: return={result} errno={error_number}"
        if error_number:
            reason += f" ({os.strerror(error_number)})"
        return PhysicalFootprint(None, None, reason)
    return PhysicalFootprint(
        int(info.ri_phys_footprint), PHYSICAL_FOOTPRINT_SOURCE, None
    )


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds").replace(
        "+00:00", "Z"
    )


def redact(value: Any, limit: int = 8_192) -> str:
    text = str(value)
    if len(text) <= limit:
        return text
    return text[: max(0, limit - 20)] + "\n[output truncated]"


def atomic_write(path: Path, value: Mapping[str, Any]) -> None:
    """Write the report with replace semantics and private permissions."""
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        os.chmod(path.parent, 0o700)
    except OSError:
        pass
    payload = (json.dumps(value, indent=2, ensure_ascii=False, sort_keys=True) + "\n").encode()
    descriptor, temporary = tempfile.mkstemp(
        prefix=f".{path.name}.", suffix=".tmp", dir=path.parent
    )
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
    except BaseException:
        try:
            os.close(descriptor)
        except OSError:
            pass
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as error:
        raise ObserverError(f"could not read executable: {path}") from error
    return digest.hexdigest()


def decode_file_url(value: Any, label: str) -> Path:
    if not isinstance(value, str) or not value:
        raise ObserverError(f"session {label} is missing")
    parsed = urlparse(value)
    if parsed.scheme:
        if parsed.scheme != "file" or parsed.netloc not in ("", "localhost"):
            raise ObserverError(f"session {label} is not a local file URL")
        raw = unquote(parsed.path)
    else:
        raw = value
    path = Path(raw)
    if not path.is_absolute():
        raise ObserverError(f"session {label} is not absolute")
    try:
        return path.resolve(strict=True)
    except OSError as error:
        raise ObserverError(f"session {label} does not exist") from error


@dataclasses.dataclass(frozen=True)
class SessionIdentity:
    session_file: Path
    device_id: str
    epoch: str
    qemu_pid: int
    avd_name: str
    qemu_executable_path: Path | None

    def key(self) -> tuple[Any, ...]:
        return (
            str(self.session_file), self.device_id, self.epoch, self.qemu_pid,
            self.avd_name, str(self.qemu_executable_path) if self.qemu_executable_path else None,
        )

    def public_dict(self) -> dict[str, Any]:
        return {
            "session_file": str(self.session_file),
            "device_id": self.device_id,
            "epoch": self.epoch,
            "qemu_pid": self.qemu_pid,
            "avd_name": self.avd_name,
            "qemu_executable_path": str(self.qemu_executable_path) if self.qemu_executable_path else None,
        }


@dataclasses.dataclass(frozen=True)
class ActivitySnapshot:
    """Validated state of the optional owned workload report."""

    state: str
    report_status: str | None
    session_file: str | None
    device_id: str | None
    epoch: str | None
    qemu_pid: int | None
    completed_runs: int | None
    total_runs: int | None
    error: str | None = None

    @property
    def allows_stale_metrics(self) -> bool:
        return self.state == "complete"

    def public_dict(self) -> dict[str, Any]:
        return {
            "state": self.state,
            "report_status": self.report_status,
            "session_file": self.session_file,
            "device_id": self.device_id,
            "epoch": self.epoch,
            "qemu_pid": self.qemu_pid,
            "completed_runs": self.completed_runs,
            "total_runs": self.total_runs,
            "allows_stale_metrics": self.allows_stale_metrics,
            "error": self.error,
        }


def _pending_activity_snapshot(error: str) -> ActivitySnapshot:
    return ActivitySnapshot(
        state="pending",
        report_status=None,
        session_file=None,
        device_id=None,
        epoch=None,
        qemu_pid=None,
        completed_runs=None,
        total_runs=None,
        error=redact(error),
    )


def read_activity_report(
    path: Path,
    session: SessionIdentity,
    *,
    allow_pending: bool,
) -> ActivitySnapshot:
    """Read and fence an owned workload report to the selected session.

    The workload runner writes this file atomically. Before it has loaded the
    session it may contain only its initial ``running`` envelope; that state
    is tolerated during the observer's initial grace period. Once the report
    carries a session identity, its path, device, epoch, and QEMU PID must
    match exactly. A stale metrics snapshot is accepted only after the report
    is complete and all nine expected runs are complete.
    """

    try:
        report_path = path.expanduser().resolve(strict=True)
        raw = json.loads(report_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        if allow_pending:
            return _pending_activity_snapshot(f"workload report is not ready: {error}")
        raise ObserverError(f"could not read workload activity report: {error}") from error
    if not isinstance(raw, dict):
        if allow_pending:
            return _pending_activity_snapshot("workload report is not a JSON object")
        raise ObserverError("workload activity report is not a JSON object")
    if raw.get("schema") != ACTIVITY_REPORT_SCHEMA:
        raise ObserverError("workload activity report has an unexpected schema")

    report_status = raw.get("status")
    if not isinstance(report_status, str) or report_status not in {"running", "complete", "failed"}:
        raise ObserverError("workload activity report has an invalid status")
    nested = raw.get("session")
    if not isinstance(nested, dict):
        if allow_pending and report_status == "running":
            return _pending_activity_snapshot("workload report has not published its session identity")
        raise ObserverError("workload activity report has no session identity")

    reported_session_file = nested.get("session_file")
    try:
        reported_path = decode_file_url(reported_session_file, "workload session_file")
    except ObserverError:
        raise
    if reported_path != session.session_file:
        raise ObserverError("workload report session path does not match selected session")

    device_id = nested.get("device_id")
    epoch = nested.get("epoch")
    process_id = nested.get("process_id")
    if device_id != session.device_id:
        raise ObserverError("workload report device does not match selected session")
    if epoch != session.epoch:
        raise ObserverError("workload report epoch does not match selected session")
    if isinstance(process_id, bool):
        raise ObserverError("workload report process_id is invalid")
    try:
        qemu_pid = int(process_id)
    except (TypeError, ValueError) as error:
        raise ObserverError("workload report process_id is invalid") from error
    if qemu_pid != session.qemu_pid:
        raise ObserverError("workload report QEMU PID does not match selected session")

    progress = raw.get("progress")
    completed_runs = progress.get("completed") if isinstance(progress, dict) else None
    total_runs = progress.get("total") if isinstance(progress, dict) else None
    if (
        (completed_runs is None) != (total_runs is None)
        or any(
            isinstance(value, bool) or not isinstance(value, int) or value < 0
            for value in (completed_runs, total_runs)
            if value is not None
        )
    ):
        raise ObserverError("workload report progress is invalid")
    runs = raw.get("runs")
    if not isinstance(runs, list):
        raise ObserverError("workload report runs is invalid")
    for run in runs:
        if not isinstance(run, dict):
            raise ObserverError("workload report contains an invalid run")
        run_epoch = run.get("session_epoch")
        if run_epoch != session.epoch:
            raise ObserverError("workload run epoch does not match selected session")

    completed_count = sum(1 for run in runs if isinstance(run, dict) and run.get("status") == "complete")
    if report_status == "failed":
        state = "failed"
    elif report_status == "complete":
        if (
            total_runs != EXPECTED_ACTIVITY_RUNS
            or completed_runs != EXPECTED_ACTIVITY_RUNS
            or len(runs) != EXPECTED_ACTIVITY_RUNS
            or completed_count != EXPECTED_ACTIVITY_RUNS
        ):
            raise ObserverError("workload report is complete but does not contain all nine completed runs")
        state = "complete"
    else:
        state = "running"
    return ActivitySnapshot(
        state=state,
        report_status=report_status,
        session_file=str(reported_path),
        device_id=device_id,
        epoch=epoch,
        qemu_pid=qemu_pid,
        completed_runs=completed_runs,
        total_runs=total_runs,
    )


def load_session(path: Path) -> SessionIdentity:
    try:
        session_file = path.expanduser().resolve(strict=True)
        raw = json.loads(session_file.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise ObserverError("could not read selected session.json") from error
    if not isinstance(raw, dict) or not isinstance(raw.get("session"), dict):
        raise ObserverError("session.json has no nested live session record")
    nested = raw["session"]
    device_id = nested.get("deviceID")
    epoch = nested.get("epoch")
    qemu_pid = nested.get("processID")
    avd_name = raw.get("avdName")
    if not isinstance(device_id, str) or not UUID_RE.fullmatch(device_id):
        raise ObserverError("session deviceID is not a UUID")
    if not isinstance(epoch, str) or not UUID_RE.fullmatch(epoch):
        raise ObserverError("session epoch is not a UUID")
    if isinstance(qemu_pid, bool):
        raise ObserverError("session processID is invalid")
    try:
        qemu_pid = int(qemu_pid)
    except (TypeError, ValueError) as error:
        raise ObserverError("session processID is invalid") from error
    if qemu_pid <= 0 or not isinstance(avd_name, str) or not avd_name or any(c.isspace() for c in avd_name):
        raise ObserverError("session processID/avdName is invalid")
    qemu_path = None
    if raw.get("process_executable_path") is not None:
        qemu_path = decode_file_url(raw["process_executable_path"], "process_executable_path")
    return SessionIdentity(session_file, device_id, epoch, qemu_pid, avd_name, qemu_path)


@dataclasses.dataclass(frozen=True)
class ProcessIdentity:
    pid: int
    parent_pid: int
    start_time: str
    executable_path: Path
    command: str
    cpu_percent: float | None
    rss_kib: int | None
    vsz_kib: int | None
    executable_sha256: str | None
    observed_at_utc: str
    physical_footprint_bytes: int | None = None
    physical_footprint_source: str | None = None
    physical_footprint_unavailable_reason: str | None = None

    def key(self) -> tuple[Any, ...]:
        return (self.pid, self.start_time, str(self.executable_path))

    def matches(self, other: "ProcessIdentity") -> bool:
        if self.key() != other.key():
            return False
        if self.executable_sha256 and other.executable_sha256:
            return self.executable_sha256 == other.executable_sha256
        return True

    def public_dict(self) -> dict[str, Any]:
        return {
            "pid": self.pid,
            "parent_pid": self.parent_pid,
            "start_time": self.start_time,
            "executable_path": str(self.executable_path),
            "command": self.command,
            "cpu_percent": self.cpu_percent,
            "rss_kib": self.rss_kib,
            "vsz_kib": self.vsz_kib,
            "executable_sha256": self.executable_sha256,
            "observed_at_utc": self.observed_at_utc,
            "physical_footprint_bytes": self.physical_footprint_bytes,
            "physical_footprint_source": self.physical_footprint_source,
            "physical_footprint_unavailable_reason": self.physical_footprint_unavailable_reason,
        }


def parse_ps_process_row(payload: str, *, expected_path: Path) -> ProcessIdentity:
    """Parse one ``ps`` row with a command path that may contain spaces."""
    fields = payload.strip().split(maxsplit=10)
    # pid ppid weekday month day time year %cpu rss vsz command
    if len(fields) != 11:
        raise ObserverError("process ps row has an unexpected shape")
    try:
        pid, parent_pid = int(fields[0]), int(fields[1])
        cpu = float(fields[7])
        rss = int(fields[8])
        vsz = int(fields[9])
    except ValueError as error:
        raise ObserverError("process ps row contains invalid resource fields") from error
    command = fields[10].strip()
    expected = str(expected_path)
    if command != expected and not command.startswith(expected + " "):
        raise ObserverError("process executable path does not match selected canonical path")
    return ProcessIdentity(
        pid=pid,
        parent_pid=parent_pid,
        start_time=" ".join(fields[2:7]),
        executable_path=expected_path,
        command=command,
        cpu_percent=cpu if math.isfinite(cpu) else None,
        rss_kib=rss if rss >= 0 else None,
        vsz_kib=vsz if vsz >= 0 else None,
        executable_sha256=None,
        observed_at_utc=utc_now(),
    )


def inspect_process(pid: int, expected_path: Path, *, include_hash: bool) -> ProcessIdentity:
    try:
        os.kill(pid, 0)
    except OSError as error:
        raise ObserverError(f"process {pid} is not alive") from error
    try:
        result = subprocess.run(
            ["ps", "-p", str(pid), "-o", "pid=,ppid=,lstart=,%cpu=,rss=,vsz=,command="],
            capture_output=True, text=True, timeout=5, check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise ObserverError(f"could not inspect process {pid}") from error
    if result.returncode or not result.stdout.strip():
        raise ObserverError(f"process {pid} is not present in ps")
    identity = parse_ps_process_row(result.stdout.splitlines()[0], expected_path=expected_path)
    if identity.pid != pid:
        raise ObserverError(f"ps returned a different PID for process {pid}")
    digest = sha256_file(expected_path) if include_hash else None
    footprint = read_physical_footprint(pid)
    return dataclasses.replace(
        identity,
        executable_sha256=digest,
        physical_footprint_bytes=footprint.bytes,
        physical_footprint_source=footprint.source,
        physical_footprint_unavailable_reason=footprint.unavailable_reason,
    )


def canonical_player_paths(
    session: SessionIdentity, player_bundle: Path | None = None,
) -> tuple[Path, Path]:
    """Return the selected bundle and its exact player executable.

    The default lookup remains tied to the selected session UUID. An explicit
    bundle is only an alternate root for a caller-owned fixture; it must still
    be an absolute ``.app`` directory containing the exact
    ``Contents/MacOS/MeoMeoPlayer`` role. The executable must resolve inside
    the selected bundle so the process path, PID, start time, and hash fences
    remain unchanged.
    """
    if player_bundle is None:
        root = Path.home() / "Library/Application Support/MeoMeoPlayer/Instances" / session.device_id.lower()
        try:
            root = root.resolve(strict=True)
            bundle = (root / PLAYER_BUNDLE_NAME).resolve(strict=True)
        except OSError as error:
            raise ObserverError("selected instance display bundle is unavailable") from error
    else:
        if not isinstance(player_bundle, Path):
            raise ObserverError("--player-bundle is not a filesystem path")
        if not player_bundle.is_absolute():
            raise ObserverError("--player-bundle must be an absolute path")
        if player_bundle.suffix != ".app":
            raise ObserverError("--player-bundle must point to a .app bundle")
        try:
            bundle = player_bundle.resolve(strict=True)
        except OSError as error:
            raise ObserverError("--player-bundle does not exist") from error
        if not bundle.is_dir():
            raise ObserverError("--player-bundle is not a directory bundle")
        if bundle.suffix != ".app":
            raise ObserverError("--player-bundle resolves outside a .app bundle")

    executable_candidate = bundle / "Contents" / "MacOS" / PLAYER_EXECUTABLE_NAME
    try:
        executable = executable_candidate.resolve(strict=True)
    except OSError as error:
        if player_bundle is None:
            raise ObserverError("selected instance display executable is unavailable") from error
        raise ObserverError(
            "--player-bundle path mismatch: expected "
            f"Contents/MacOS/{PLAYER_EXECUTABLE_NAME}"
        ) from error
    if player_bundle is not None:
        try:
            executable.relative_to(bundle)
        except ValueError as error:
            raise ObserverError(
                "--player-bundle path mismatch: executable resolves outside the bundle"
            ) from error
    if not bundle.is_dir() or not executable.is_file() or not os.access(executable, os.X_OK):
        if player_bundle is None:
            raise ObserverError("selected instance display executable is unavailable")
        raise ObserverError(
            "--player-bundle path mismatch: expected an executable "
            f"at Contents/MacOS/{PLAYER_EXECUTABLE_NAME}"
        )
    return bundle, executable


def inspect_player(
    session: SessionIdentity,
    pid: int,
    *,
    include_hash: bool,
    player_bundle: Path | None = None,
) -> ProcessIdentity:
    _bundle, executable = canonical_player_paths(session, player_bundle)
    return inspect_process(pid, executable, include_hash=include_hash)


def inspect_qemu(session: SessionIdentity, *, include_hash: bool) -> ProcessIdentity:
    executable = session.qemu_executable_path
    if executable is None:
        raise ObserverError("session has no canonical QEMU executable path")
    identity = inspect_process(session.qemu_pid, executable, include_hash=include_hash)
    if session.avd_name not in identity.command:
        raise ObserverError("QEMU process does not match selected AVD")
    return identity


def parse_iso_timestamp(value: Any) -> dt.datetime | None:
    # Swift JSONEncoder's default Date strategy is seconds since the
    # 2001-01-01 reference date.  Accept that representation as well as the
    # ISO form used by some test/diagnostic writers.
    if finite_number(value):
        try:
            return dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc) + dt.timedelta(seconds=float(value))
        except (OverflowError, ValueError):
            return None
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def finite_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value))


def metric_value(raw: Mapping[str, Any], *names: str) -> Any:
    for name in names:
        if name in raw:
            return raw[name]
    return None


@dataclasses.dataclass(frozen=True)
class MetricsSnapshot:
    status: str
    file_mtime_utc: str | None
    freshness_seconds: float | None
    generated_at: Any
    generated_age_seconds: float | None
    received: int | None
    uploaded: int | None
    submitted: int | None
    completed: int | None
    presented: int | None
    dropped_or_coalesced: int | None
    errors: int | None
    last_presented_time: float | None
    recent_intervals_ms: tuple[float, ...]
    total_allocation: int | float | None
    error: str | None = None
    unique_content_presented: int | None = None
    staging_bytes: int | None = None
    allocation_bytes: int | None = None
    presented_window_fps: float | None = None
    unique_content_presented_window_fps: float | None = None
    presented_interval_p50_ms: float | None = None
    presented_interval_p95_ms: float | None = None
    recent_presented_times: tuple[float, ...] = ()
    recent_unique_content_times: tuple[float, ...] = ()
    # Optional presentation-path diagnostics.  These fields are deliberately
    # independent from the original transport counters: an older metrics
    # writer simply leaves them absent, while a newer writer may report a
    # genuine zero.  Keep the distinction in the observer output so a missing
    # diagnostic is never mistaken for a clean zero-present window.
    draw_calls: int | None = None
    draw_attempts: int | None = None
    draw_retry_exhausted: int | None = None
    drawable_acquired: int | None = None
    drawable_unavailable: int | None = None
    present_call_count: int | None = None
    presented_callback_count: int | None = None
    presented_time_zero_count: int | None = None
    render_pass_descriptor_unavailable: int | None = None
    draw_skipped_for_visibility: int | None = None
    visibility_transitions: int | None = None
    presentation_visibility: str | None = None
    application_visible: bool | None = None
    window_visible: bool | None = None
    window_occlusion_visible: bool | None = None
    window_miniaturized: bool | None = None
    window_in_live_resize: bool | None = None
    view_hidden: bool | None = None
    visible_rect_is_empty: bool | None = None
    suspended: bool | None = None
    suspension_reason: str | None = None

    def public_dict(self, *, include_raw_windows: bool = False) -> dict[str, Any]:
        result = {
            "status": self.status,
            "file_mtime_utc": self.file_mtime_utc,
            "freshness_seconds": self.freshness_seconds,
            "generated_at": self.generated_at,
            "generated_age_seconds": self.generated_age_seconds,
            "received": self.received,
            "uploaded": self.uploaded,
            "submitted": self.submitted,
            "completed": self.completed,
            "presented": self.presented,
            "unique_content_presented": self.unique_content_presented,
            "dropped_or_coalesced": self.dropped_or_coalesced,
            "errors": self.errors,
            "last_presented_time": self.last_presented_time,
            "recent_presented_timestamp_count": len(self.recent_presented_times),
            "recent_unique_content_timestamp_count": len(self.recent_unique_content_times),
            "recent_interval_count": len(self.recent_intervals_ms),
            "total_allocation": self.total_allocation,
            "staging_bytes": self.staging_bytes,
            "allocation_bytes": self.allocation_bytes,
            "presented_window_fps": self.presented_window_fps,
            "unique_content_presented_window_fps": self.unique_content_presented_window_fps,
            "presented_interval_p50_ms": self.presented_interval_p50_ms,
            "presented_interval_p95_ms": self.presented_interval_p95_ms,
            "draw_calls": self.draw_calls,
            "draw_attempts": self.draw_attempts,
            "draw_retry_exhausted": self.draw_retry_exhausted,
            "drawable_acquired": self.drawable_acquired,
            "drawable_unavailable": self.drawable_unavailable,
            "present_call_count": self.present_call_count,
            "presented_callback_count": self.presented_callback_count,
            "presented_time_zero_count": self.presented_time_zero_count,
            "render_pass_descriptor_unavailable": self.render_pass_descriptor_unavailable,
            "draw_skipped_for_visibility": self.draw_skipped_for_visibility,
            "visibility_transitions": self.visibility_transitions,
            "presentation_visibility": self.presentation_visibility,
            "application_visible": self.application_visible,
            "window_visible": self.window_visible,
            "window_occlusion_visible": self.window_occlusion_visible,
            "window_miniaturized": self.window_miniaturized,
            "window_in_live_resize": self.window_in_live_resize,
            "view_hidden": self.view_hidden,
            "visible_rect_is_empty": self.visible_rect_is_empty,
            "suspended": self.suspended,
            "suspension_reason": self.suspension_reason,
            "error": self.error,
        }
        if include_raw_windows:
            result["recent_presented_times"] = list(self.recent_presented_times)
            result["recent_unique_content_times"] = list(self.recent_unique_content_times)
            result["recent_intervals_ms"] = list(self.recent_intervals_ms)
        return result


def read_metrics(path: Path, now: dt.datetime | None = None) -> MetricsSnapshot:
    now = now or dt.datetime.now(dt.timezone.utc)
    if not path.exists():
        return MetricsSnapshot("missing", None, None, None, None, None, None, None, None, None, None, None, None, (), None, "metrics file is not present")
    try:
        stat = path.stat()
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        return MetricsSnapshot("invalid", None, None, None, None, None, None, None, None, None, None, None, None, (), None, redact(error))
    if not isinstance(raw, dict):
        return MetricsSnapshot("invalid", None, None, None, None, None, None, None, None, None, None, None, None, (), None, "metrics JSON is not an object")
    file_time = dt.datetime.fromtimestamp(stat.st_mtime, tz=dt.timezone.utc)
    freshness = max(0.0, (now - file_time).total_seconds())
    generated_raw = metric_value(raw, "generatedAt", "generated_at", "utc")
    generated = parse_iso_timestamp(generated_raw)
    generated_age = max(0.0, (now - generated).total_seconds()) if generated else None

    def counter(*names: str) -> int | None:
        value = metric_value(raw, *names)
        return int(value) if isinstance(value, int) and not isinstance(value, bool) and value >= 0 else None

    def values(*names: str) -> tuple[float, ...]:
        raw_values = metric_value(raw, *names)
        if not isinstance(raw_values, list):
            return ()
        parsed: list[float] = []
        for value in raw_values[-MAX_RECENT_INTERVALS:]:
            if finite_number(value) and float(value) >= 0:
                parsed.append(float(value))
        return tuple(parsed)

    recent_times = values(
        "recentPresentedTimes", "recent_presented_times", "recentPresentedTimestamps",
        "recent_presented_timestamps", "presentedTimes", "presented_times",
        "presentedTimestamps", "presented_timestamps",
    )
    recent_unique_times = values(
        "recentUniqueContentPresentedTimes", "recent_unique_content_presented_times",
        "recentUniqueContentPresentedTimestamps", "recent_unique_content_presented_timestamps",
        "uniqueContentPresentedTimes", "unique_content_presented_times",
        "uniqueContentPresentedTimestamps", "unique_content_presented_timestamps",
    )
    last_time_raw = metric_value(raw, "lastPresentedTime", "last_presented_time")
    last_time = float(last_time_raw) if finite_number(last_time_raw) and float(last_time_raw) >= 0 else None
    if last_time is None and recent_times:
        last_time = recent_times[-1]
    intervals = values("recentIntervals", "recent_intervals")
    allocation = metric_value(
        raw, "totalAllocation", "total_allocation", "totalAllocationBytes", "total_allocation_bytes",
        "allocationBytes", "allocation_bytes",
    )
    if not finite_number(allocation) or float(allocation) < 0:
        allocation = None
    staging = metric_value(raw, "stagingBytes", "staging_bytes")
    allocation_bytes = metric_value(raw, "allocationBytes", "allocation_bytes")
    staging_bytes = int(staging) if isinstance(staging, int) and not isinstance(staging, bool) and staging >= 0 else None
    allocation_bytes_value = (
        int(allocation_bytes)
        if isinstance(allocation_bytes, int) and not isinstance(allocation_bytes, bool) and allocation_bytes >= 0
        else None
    )
    def optional_float(*names: str) -> float | None:
        value = metric_value(raw, *names)
        return float(value) if finite_number(value) and float(value) >= 0 else None

    def optional_counter(*names: str) -> int | None:
        """Read a non-negative integer diagnostic without coercion.

        Metrics are written by a separate process, so diagnostic fields are
        treated as untrusted input.  In particular, ``False``, ``1.0`` and
        numeric strings must not silently become counters.  The first present
        spelling wins, matching ``metric_value`` and preserving a malformed
        canonical field as ``None`` instead of hiding it behind an alias.
        """
        value = metric_value(raw, *names)
        return (
            int(value)
            if isinstance(value, int) and not isinstance(value, bool) and value >= 0
            else None
        )

    def optional_bool(*names: str) -> bool | None:
        value = metric_value(raw, *names)
        return value if isinstance(value, bool) else None

    def optional_string(*names: str) -> str | None:
        value = metric_value(raw, *names)
        return value if isinstance(value, str) else None

    return MetricsSnapshot(
        status="valid", file_mtime_utc=file_time.isoformat().replace("+00:00", "Z"),
        freshness_seconds=freshness, generated_at=generated_raw,
        generated_age_seconds=generated_age,
        received=counter("received"), uploaded=counter("uploaded"), submitted=counter("submitted"),
        completed=counter("completed"), presented=counter("presented", "presentedCount", "presented_count"),
        dropped_or_coalesced=counter("droppedOrCoalesced", "dropped_or_coalesced"),
        errors=counter("errors"), last_presented_time=last_time,
        recent_intervals_ms=intervals, total_allocation=allocation,
        unique_content_presented=counter(
            "uniqueContentPresented", "unique_content_presented", "uniqueContentCount"
        ),
        staging_bytes=staging_bytes, allocation_bytes=allocation_bytes_value,
        presented_window_fps=optional_float("presentedWindowFPS", "presented_window_fps"),
        unique_content_presented_window_fps=optional_float(
            "uniqueContentPresentedWindowFPS", "unique_content_presented_window_fps"
        ),
        presented_interval_p50_ms=optional_float(
            "presentedIntervalP50Milliseconds", "presented_interval_p50_milliseconds"
        ),
        presented_interval_p95_ms=optional_float(
            "presentedIntervalP95Milliseconds", "presented_interval_p95_milliseconds"
        ),
        recent_presented_times=recent_times,
        recent_unique_content_times=recent_unique_times,
        # ``drawAttempts`` was the name used by the first presentation
        # diagnostics writer; ``drawCalls`` is the public name of the same
        # bounded counter.  Accept both while exposing both spellings so
        # reports remain readable across the transition.
        draw_calls=optional_counter(
            "drawCalls", "draw_calls", "drawAttempts", "draw_attempts"
        ),
        draw_attempts=optional_counter(
            "drawAttempts", "draw_attempts", "drawCalls", "draw_calls"
        ),
        draw_retry_exhausted=optional_counter(
            "drawRetryExhausted", "draw_retry_exhausted"
        ),
        drawable_acquired=optional_counter("drawableAcquired", "drawable_acquired"),
        drawable_unavailable=optional_counter("drawableUnavailable", "drawable_unavailable"),
        present_call_count=optional_counter("presentCallCount", "present_call_count"),
        presented_callback_count=optional_counter(
            "presentedCallbackCount", "presented_callback_count"
        ),
        presented_time_zero_count=optional_counter(
            "presentedTimeZeroCount", "presented_time_zero_count"
        ),
        render_pass_descriptor_unavailable=optional_counter(
            "renderPassDescriptorUnavailable", "render_pass_descriptor_unavailable"
        ),
        draw_skipped_for_visibility=optional_counter(
            "drawSkippedForVisibility", "draw_skipped_for_visibility"
        ),
        visibility_transitions=optional_counter(
            "visibilityTransitions", "visibility_transitions"
        ),
        presentation_visibility=optional_string(
            "presentationVisibility", "presentation_visibility"
        ),
        application_visible=optional_bool("applicationVisible", "application_visible"),
        window_visible=optional_bool("windowVisible", "window_visible"),
        window_occlusion_visible=optional_bool(
            "windowOcclusionVisible", "window_occlusion_visible"
        ),
        window_miniaturized=optional_bool(
            "windowMiniaturized", "window_miniaturized"
        ),
        window_in_live_resize=optional_bool(
            "windowInLiveResize", "window_in_live_resize"
        ),
        view_hidden=optional_bool("viewHidden", "view_hidden"),
        visible_rect_is_empty=optional_bool(
            "visibleRectIsEmpty", "visible_rect_is_empty", "visibleRectEmpty", "visible_rect_empty"
        ),
        suspended=optional_bool(
            "suspended", "isSuspended", "presentationSuspended", "renderingSuspended",
            "suspension", "is_suspended", "presentation_suspended", "rendering_suspended",
        ),
        suspension_reason=optional_string(
            "suspensionReason", "suspendedReason", "suspension_reason", "suspended_reason"
        ),
    )


def metrics_freshness_policy(
    metrics: MetricsSnapshot,
    elapsed: float,
    activity: ActivitySnapshot | None,
) -> dict[str, Any]:
    """Apply the observer's freshness gate without inventing frame evidence.

    The normal observer remains strict: after the ten-second startup allowance
    a valid metrics file must have been rewritten within five seconds.  A
    caller may supply the exact owned workload report to prove that the nine
    runs have finished; only then can an otherwise valid but older metrics file
    be recorded as an idle snapshot.  Process and session fencing still happen
    independently in ``MetalPlayerObserver``.
    """
    if elapsed <= METRICS_GRACE_SECONDS:
        return {
            "metrics_freshness_mode": "startup_grace",
            "metrics_stale_allowed": False,
            "activity_state": activity.state if activity else None,
        }
    if metrics.status != "valid":
        raise ObserverError(f"Metal metrics became unavailable after grace: {metrics.error}")
    stale = metrics.freshness_seconds is None or metrics.freshness_seconds > METRICS_MAX_AGE_SECONDS
    if not stale:
        return {
            "metrics_freshness_mode": "strict",
            "metrics_stale_allowed": False,
            "activity_state": activity.state if activity else None,
        }
    if activity is None or not activity.allows_stale_metrics:
        state = activity.state if activity else "unfenced"
        raise ObserverError(
            f"Metal metrics are stale ({metrics.freshness_seconds!r}s > "
            f"{METRICS_MAX_AGE_SECONDS}s); workload activity state is {state}"
        )
    policy = {
        "metrics_freshness_mode": "recorded_idle_snapshot",
        "metrics_stale_allowed": True,
        "activity_state": activity.state,
        "recorded_idle_snapshot_reason": "all_expected_workload_runs_complete",
    }
    visibility_hidden = (
        metrics.application_visible is False
        or metrics.window_visible is False
        or metrics.window_occlusion_visible is False
        or metrics.window_miniaturized is True
        or metrics.window_in_live_resize is True
        or metrics.view_hidden is True
        or metrics.visible_rect_is_empty is True
        or metrics.suspended is True
        or metrics.presentation_visibility in {"hidden", "occluded", "suspended"}
    )
    if visibility_hidden:
        # This is an annotation about the supplied snapshot, not a pass for
        # an active workload.  A foreground/occlusion gate remains incomplete
        # when the snapshot says the presentation surface was unavailable.
        policy.update({
            "recorded_idle_snapshot_visibility": "expected_nopresentation",
            "foreground_visibility_gate": "incomplete",
        })
    return policy


def counter_delta(current: int | None, previous: int | None) -> int | None:
    if current is None or previous is None or current < previous:
        return None
    return current - previous


def new_unique_timestamps(values: Sequence[float], previous_last: float | None) -> tuple[float, ...]:
    """Return only strictly newer, de-duplicated timestamps from a rolling window."""
    selected: list[float] = []
    seen: set[float] = set()
    for value in values:
        if not finite_number(value) or value <= 0:
            continue
        numeric = float(value)
        if previous_last is not None and numeric <= previous_last:
            continue
        if numeric in seen:
            continue
        seen.add(numeric)
        selected.append(numeric)
    selected.sort()
    return tuple(selected)


def derive_presentation_metrics(
    current: MetricsSnapshot, previous: MetricsSnapshot | None,
) -> dict[str, Any]:
    presented_delta = counter_delta(
        current.presented, previous.presented if previous else None
    )
    unique_content_delta = counter_delta(
        current.unique_content_presented,
        previous.unique_content_presented if previous else None,
    )
    timestamp_delta = None
    timestamp_duplicate = False
    if previous and current.last_presented_time is not None and previous.last_presented_time is not None:
        delta = current.last_presented_time - previous.last_presented_time
        if delta > 0 and math.isfinite(delta):
            timestamp_delta = delta
        elif delta == 0:
            timestamp_duplicate = True
    fps = None
    effective_delta = unique_content_delta if unique_content_delta is not None else presented_delta
    if effective_delta is not None and timestamp_delta and timestamp_delta > 0:
        fps = effective_delta / timestamp_delta
    recent_fps = None
    if current.recent_intervals_ms:
        positive = [value for value in current.recent_intervals_ms if value > 0]
        if positive:
            positive.sort()
            median = positive[len(positive) // 2]
            recent_fps = 1_000.0 / median
    return {
        "presented_counter_delta": presented_delta,
        "unique_content_presented_counter_delta": unique_content_delta,
        "deduplicated_presented_counter_delta": effective_delta,
        "presented_timestamp_delta_seconds": timestamp_delta,
        "presented_timestamp_delta_fps": fps,
        "recent_interval_fps": recent_fps,
        "reported_presented_window_fps": current.presented_window_fps,
        "reported_unique_content_presented_window_fps": current.unique_content_presented_window_fps,
        "presented_timestamp_duplicate": timestamp_duplicate,
        "fps_scope": "deduplicated unique-content counter delta divided by positive lastPresentedTime delta when available; reported window FPS is retained separately; received is not FPS",
    }


def parse_duration(value: str) -> int:
    try:
        duration = int(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("duration must be an integer number of seconds") from error
    if not 1 <= duration <= MAX_DURATION_SECONDS:
        raise argparse.ArgumentTypeError(f"duration must be between 1 and {MAX_DURATION_SECONDS} seconds")
    return duration


def parse_interval(value: str) -> float:
    try:
        interval = float(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("interval must be a number of seconds") from error
    if not math.isfinite(interval) or not MIN_INTERVAL_SECONDS <= interval <= MAX_INTERVAL_SECONDS:
        raise argparse.ArgumentTypeError(
            f"interval must be between {MIN_INTERVAL_SECONDS} and {MAX_INTERVAL_SECONDS} seconds"
        )
    return interval


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--player-pid", type=int, help="exact per-instance player PID")
    parser.add_argument(
        "--player-bundle", type=Path, default=None,
        help=(
            "explicit absolute .app bundle for a caller-owned disposable "
            "fixture; it must contain Contents/MacOS/MeoMeoPlayer"
        ),
    )
    parser.add_argument("--metrics-path", type=Path, help="player Metal metrics JSON path")
    parser.add_argument("--session", type=Path, default=DEFAULT_SESSION)
    parser.add_argument(
        "--activity-report",
        type=Path,
        help=(
            "optional exact owned workloads.json report; it must identify the "
            "selected session and contain all nine completed runs before stale "
            "metrics can be recorded as an idle snapshot"
        ),
    )
    parser.add_argument("--output", type=Path)
    parser.add_argument("--duration", type=parse_duration, default=600)
    parser.add_argument("--interval", type=parse_interval, default=2.0)
    parser.add_argument("--self-test", action="store_true", help="run offline parser/derivation tests")
    return parser


def validate_arguments(args: argparse.Namespace, parser: argparse.ArgumentParser) -> None:
    if args.player_bundle is not None:
        if not args.player_bundle.is_absolute():
            parser.error("--player-bundle must be an absolute path")
        if args.player_bundle.suffix != ".app":
            parser.error("--player-bundle must point to a .app bundle")
    if args.self_test:
        return
    if args.player_pid is None or args.player_pid <= 0:
        parser.error("--player-pid must be positive")
    if args.metrics_path is None or args.output is None:
        parser.error("--metrics-path and --output are required")
    metrics = args.metrics_path.expanduser()
    output = args.output.expanduser()
    activity = args.activity_report.expanduser() if args.activity_report else None
    if not metrics.is_absolute() or not output.is_absolute():
        parser.error("--metrics-path and --output must be absolute paths")
    if activity is not None and not activity.is_absolute():
        parser.error("--activity-report must be an absolute path")
    try:
        if metrics.resolve(strict=False) == output.resolve(strict=False):
            parser.error("--output must differ from --metrics-path")
        if activity is not None and activity.resolve(strict=False) in {
            metrics.resolve(strict=False), output.resolve(strict=False)
        }:
            parser.error("--activity-report must differ from metrics and output paths")
    except OSError as error:
        parser.error(f"could not resolve output paths: {error}")
    estimated_observations = math.ceil(args.duration / args.interval) + 2
    if estimated_observations > MAX_OBSERVATIONS:
        parser.error(
            f"duration/interval would exceed the {MAX_OBSERVATIONS}-observation bound"
        )


class MetalPlayerObserver:
    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.output = args.output.expanduser().resolve()
        self.metrics_path = args.metrics_path.expanduser().resolve()
        self.player_bundle = args.player_bundle.expanduser() if args.player_bundle else None
        self.activity_report = (
            args.activity_report.expanduser().resolve(strict=False)
            if args.activity_report is not None
            else None
        )
        self.report: dict[str, Any] = {
            "schema": SCHEMA,
            "status": "running",
            "started_at_utc": utc_now(),
            "finished_at_utc": None,
            "requested": {
                "player_pid": args.player_pid,
                "player_bundle": str(args.player_bundle) if args.player_bundle else None,
                "metrics_path": str(self.metrics_path),
                "session": str(args.session.expanduser().resolve()),
                "activity_report": str(self.activity_report) if self.activity_report else None,
                "duration_seconds": args.duration,
                "interval_seconds": args.interval,
            },
            "minimum_soak_seconds": MIN_SOAK_SECONDS,
            "checkpoint_interval_seconds": CHECKPOINT_INTERVAL_SECONDS,
            "stopped_by_owner": False,
            "scope": (
                "host-only player/QEMU identity and resource observations plus the player-owned "
                "Metal metrics file; received counts are not received FPS or presented FPS"
            ),
            "resource_measurements": {
                "physical_footprint": {
                    "field": "ri_phys_footprint",
                    "unit": "bytes",
                    "source": PHYSICAL_FOOTPRINT_SOURCE,
                    "optional": True,
                    "peak_claim": False,
                },
                "rss": {
                    "field": "rss_kib",
                    "unit": "KiB",
                    "source": "ps",
                    "optional": True,
                },
            },
            "limits": [
                "does not use ADB or inspect guest state",
                "does not start, stop, relaunch, or reconfigure any process",
                "does not freeze, suspend, sample, or profile the target process",
                "metrics freshness is required only after the initial 10-second allowance",
                "an activity report may relax freshness only after all nine owned runs complete; it never fabricates frame or presentation evidence",
                "presented timestamp FPS is diagnostic and does not prove scan-out",
                "physical footprint is a current point-in-time value; no peak is claimed",
            ],
            "session": None,
            "player": {"expected": None},
            "observations": [],
            "failures": [],
        }
        self.session: SessionIdentity | None = None
        self.expected_player: ProcessIdentity | None = None
        self.expected_qemu: ProcessIdentity | None = None
        self.previous_metrics: MetricsSnapshot | None = None
        self.previous_presented_timestamp: float | None = None
        self.previous_unique_content_timestamp: float | None = None
        self.activity: ActivitySnapshot | None = None
        self.started_monotonic = 0.0
        self.stop_requested = False
        self.stop_signal: int | None = None
        self.last_checkpoint_monotonic = 0.0

    def request_stop(self, signum: int, _frame: Any) -> None:
        """Record only our own stop signal; all I/O remains in the run loop."""
        if signum in (signal.SIGINT, signal.SIGTERM):
            self.stop_requested = True
            self.stop_signal = signum

    def write(self, *, force: bool = True) -> None:
        atomic_write(self.output, self.report)
        if self.started_monotonic:
            self.last_checkpoint_monotonic = time.monotonic()

    def checkpoint_if_due(self) -> None:
        if not self.started_monotonic:
            return
        if time.monotonic() - self.last_checkpoint_monotonic >= CHECKPOINT_INTERVAL_SECONDS:
            self.report["last_checkpoint_at_utc"] = utc_now()
            self.write(force=True)

    def fail(self, message: str) -> None:
        self.report["failures"].append({"at_utc": utc_now(), "message": redact(message)})
        self.report["status"] = "failed"
        self.report["finished_at_utc"] = utc_now()
        self.report["last_checkpoint_at_utc"] = utc_now()
        self.write(force=True)

    def setup(self) -> None:
        self.session = load_session(self.args.session)
        self.report["session"] = self.session.public_dict()
        player = inspect_player(
            self.session,
            self.args.player_pid,
            include_hash=True,
            player_bundle=self.player_bundle,
        )
        qemu = inspect_qemu(self.session, include_hash=True)
        self.expected_player = player
        self.expected_qemu = qemu
        self.report["player"]["expected"] = player.public_dict()
        self.report["qemu"] = {"expected": qemu.public_dict()}
        self.write()

    def check_session(self) -> SessionIdentity:
        if self.session is None:
            raise ObserverError("observer session was not initialized")
        current = load_session(self.session.session_file)
        if current.key() != self.session.key():
            raise ObserverError("runtime session instance or epoch changed")
        return current

    def check_processes(self, session: SessionIdentity) -> tuple[ProcessIdentity, ProcessIdentity]:
        if self.expected_player is None or self.expected_qemu is None:
            raise ObserverError("observer process fences were not initialized")
        player = inspect_player(
            session,
            self.args.player_pid,
            include_hash=False,
            player_bundle=self.player_bundle,
        )
        if not self.expected_player.matches(player):
            raise ObserverError("selected player process was replaced or its start identity changed")
        qemu = inspect_qemu(session, include_hash=False)
        if not self.expected_qemu.matches(qemu):
            raise ObserverError("selected QEMU process was replaced or its start identity changed")
        return player, qemu

    def check_metrics(self, elapsed: float) -> tuple[MetricsSnapshot, dict[str, Any]]:
        metrics = read_metrics(self.metrics_path)
        self.activity = None
        if self.activity_report is not None:
            if self.session is None:
                raise ObserverError("observer session was not initialized")
            self.activity = read_activity_report(
                self.activity_report,
                self.session,
                allow_pending=elapsed <= METRICS_GRACE_SECONDS,
            )
        freshness = metrics_freshness_policy(metrics, elapsed, self.activity)
        derived = derive_presentation_metrics(metrics, self.previous_metrics)
        new_presented = new_unique_timestamps(
            metrics.recent_presented_times, self.previous_presented_timestamp
        )
        new_unique_content = new_unique_timestamps(
            metrics.recent_unique_content_times, self.previous_unique_content_timestamp
        )
        if metrics.recent_presented_times:
            self.previous_presented_timestamp = max(metrics.recent_presented_times)
        if metrics.recent_unique_content_times:
            self.previous_unique_content_timestamp = max(metrics.recent_unique_content_times)
        derived["new_presented_timestamps"] = list(new_presented)
        derived["new_unique_content_timestamps"] = list(new_unique_content)
        derived.update(freshness)
        self.previous_metrics = metrics
        return metrics, derived

    def observe_once(self) -> None:
        elapsed = max(0.0, time.monotonic() - self.started_monotonic)
        session = self.check_session()
        player, qemu = self.check_processes(session)
        metrics, derived = self.check_metrics(elapsed)
        observation = {
            "index": len(self.report["observations"]),
            "elapsed_seconds": elapsed,
            "observed_at_utc": utc_now(),
            "session_epoch": session.epoch,
            "player": player.public_dict(),
            "qemu": qemu.public_dict(),
            # The rolling arrays remain in memory for derivation. Persist only
            # scalar/summary metrics plus timestamps that were not present in
            # the preceding observation, keeping the report append-like.
            "metrics": {**metrics.public_dict(include_raw_windows=False), **derived},
        }
        if self.activity is not None:
            observation["activity"] = self.activity.public_dict()
        observations = self.report["observations"]
        if len(observations) >= MAX_OBSERVATIONS:
            raise ObserverError("observation bound exceeded")
        observations.append(observation)
        self.report["last_observation"] = observation
        self.checkpoint_if_due()

    def final_gate(self) -> None:
        """Recheck process hashes after the last scheduled observation."""
        session = self.check_session()
        if self.expected_player is None or self.expected_qemu is None:
            raise ObserverError("observer process fences were not initialized")
        player = inspect_player(
            session,
            self.args.player_pid,
            include_hash=True,
            player_bundle=self.player_bundle,
        )
        qemu = inspect_qemu(session, include_hash=True)
        if not self.expected_player.matches(player):
            raise ObserverError("selected player executable or identity changed at final gate")
        if not self.expected_qemu.matches(qemu):
            raise ObserverError("selected QEMU executable or identity changed at final gate")
        self.report["final_gate"] = {
            "observed_at_utc": utc_now(),
            "session_epoch": session.epoch,
            "player": player.public_dict(),
            "qemu": qemu.public_dict(),
        }

    def run(self) -> int:
        self.write()
        previous_handlers = {
            signal.SIGINT: signal.getsignal(signal.SIGINT),
            signal.SIGTERM: signal.getsignal(signal.SIGTERM),
        }
        signal.signal(signal.SIGINT, self.request_stop)
        signal.signal(signal.SIGTERM, self.request_stop)
        try:
            self.setup()
            self.started_monotonic = time.monotonic()
            self.last_checkpoint_monotonic = self.started_monotonic
            deadline = self.started_monotonic + self.args.duration
            next_tick = self.started_monotonic
            while not self.stop_requested:
                now = time.monotonic()
                if now >= deadline:
                    break
                self.observe_once()
                next_tick += self.args.interval
                sleep_for = min(max(0.0, next_tick - time.monotonic()), max(0.0, deadline - time.monotonic()))
                if sleep_for > 0:
                    try:
                        time.sleep(sleep_for)
                    except InterruptedError:
                        pass
            # Final process/session/metrics gate catches a death immediately
            # after the last scheduled sample.
            self.observe_once()
            self.final_gate()
            actual_duration = max(0.0, time.monotonic() - self.started_monotonic)
            self.report["actual_duration_seconds"] = actual_duration
            self.report["minimum_soak_seconds_met"] = actual_duration >= MIN_SOAK_SECONDS
            if self.stop_requested:
                self.report["status"] = "stopped"
                self.report["stopped_by_owner"] = True
                self.report["stop_signal"] = self.stop_signal
            else:
                self.report["status"] = "complete"
            self.report["last_checkpoint_at_utc"] = utc_now()
            self.report["finished_at_utc"] = utc_now()
            self.write()
            return 0
        except (ObserverError, OSError, ValueError) as error:
            if self.started_monotonic:
                self.report["actual_duration_seconds"] = max(
                    0.0, time.monotonic() - self.started_monotonic
                )
                self.report["minimum_soak_seconds_met"] = (
                    self.report["actual_duration_seconds"] >= MIN_SOAK_SECONDS
                )
            try:
                self.fail(str(error))
            except OSError:
                # Preserve the original observer error if the report path
                # itself became unavailable.
                pass
            return 2
        finally:
            for signum, handler in previous_handlers.items():
                signal.signal(signum, handler)


def run_self_test() -> None:
    executable = Path("/Users/test/MeoMeo Android Device.app/Contents/MacOS/MeoMeoPlayer")
    row = " 93368 1 Mon Oct 19 16:01:31 2026 0.5 1234 5678 " + str(executable)
    parsed = parse_ps_process_row(row, expected_path=executable)
    assert parsed.pid == 93368
    assert parsed.start_time == "Mon Oct 19 16:01:31 2026"
    assert parsed.rss_kib == 1234
    assert parsed.vsz_kib == 5678
    same = dataclasses.replace(parsed, executable_sha256="a" * 64)
    assert same.matches(dataclasses.replace(same, observed_at_utc="later"))
    assert not same.matches(dataclasses.replace(same, pid=93369))
    assert not same.matches(dataclasses.replace(same, start_time="Mon Oct 19 16:02:31 2026"))
    assert not same.matches(dataclasses.replace(same, executable_sha256="b" * 64))
    current = MetricsSnapshot(
        "valid", "now", 0.1, None, None, 10, 10, 10, 10, 10, 0, 0,
        10.0, (16.666, 16.667), 4096,
    )
    previous = dataclasses.replace(current, presented=8, last_presented_time=9.95)
    derived = derive_presentation_metrics(current, previous)
    assert derived["presented_counter_delta"] == 2
    assert abs(derived["presented_timestamp_delta_fps"] - 40.0) < 0.0001
    duplicate = dataclasses.replace(current, presented=10, last_presented_time=10.0)
    duplicate_derived = derive_presentation_metrics(duplicate, current)
    assert duplicate_derived["presented_timestamp_duplicate"] is True
    stale = dataclasses.replace(current, freshness_seconds=6.0)
    running_activity = ActivitySnapshot(
        state="running", report_status="running", session_file="/tmp/session.json",
        device_id="device-id", epoch="epoch-id", qemu_pid=1234,
        completed_runs=None, total_runs=None,
    )
    try:
        metrics_freshness_policy(stale, 20.0, running_activity)
    except ObserverError:
        pass
    else:
        raise AssertionError("running activity must not relax stale metrics")
    complete_activity = dataclasses.replace(
        running_activity,
        state="complete", report_status="complete", completed_runs=9, total_runs=9,
    )
    idle_policy = metrics_freshness_policy(stale, 20.0, complete_activity)
    assert idle_policy["metrics_freshness_mode"] == "recorded_idle_snapshot"
    assert idle_policy["metrics_stale_allowed"] is True
    assert MAX_OBSERVATIONS == 1_801
    assert MIN_SOAK_SECONDS == 900
    print("observe-metal-player.py self-test: PASS")


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.self_test:
        run_self_test()
        return 0
    validate_arguments(args, parser)
    return MetalPlayerObserver(args).run()


if __name__ == "__main__":
    raise SystemExit(main())
