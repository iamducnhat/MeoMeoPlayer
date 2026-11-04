#!/usr/bin/env python3
"""Finish one source-built Android host-engine bring-up.

This is a one-shot continuation coordinator.  It watches one already-running
host build through the build script's status record, then prepares one fresh
host-engine receipt, runs the opt-in Android smoke test against a fresh guest,
and publishes a create-only acceptance record.  It never starts the host
build, changes app preferences, discovers or resets an ADB server, or creates
an AVD itself; the Swift smoke test owns its temporary runtime and cleanup.

The default wait is finite (12 hours).  Every child command is placed in its
own process group so a timeout or workspace drift can terminate only that
command and its descendants.  Child output is written to redacted run logs;
environment variables are never printed.
"""

from __future__ import annotations

import argparse
import datetime as dt
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from typing import Any, Callable, NoReturn


STATUS_SCHEMA = "meomeoplayer.android-engine-status.v1"
BUILD_PROVENANCE_SCHEMA = "meomeoplayer.android-engine-build-provenance.v1"
SMOKE_SCHEMA = "meomeoplayer.android-engine-smoke.v1"
COORDINATOR_SCHEMA = "meomeoplayer.android-bringup-coordinator.v1"
BRINGUP_RESULT_SCHEMA = "meomeoplayer.android-bringup-result.v1"
CLEANUP_SCHEMA = "meomeoplayer.android-engine-smoke-cleanup.v1"
COMPONENT = "aosp-android-emulator-host-engine"
MAX_JSON_BYTES = 32 * 1024 * 1024
HASH_CHUNK_BYTES = 1024 * 1024
DEFAULT_WAIT_HOURS = 12.0
DEFAULT_POLL_SECONDS = 10.0
DEFAULT_PREPARE_TIMEOUT = 3600.0
DEFAULT_SMOKE_TIMEOUT = 3600.0
DEFAULT_GATE_TIMEOUT = 300.0


class BringupError(RuntimeError):
    """A deterministic coordinator precondition or verification failure."""


class WorkspaceChanged(BringupError):
    """The protected repository inputs changed during the one-shot run."""


def raise_for_sigterm(signum: int, _frame: Any) -> NoReturn:
    """Turn coordinator SIGTERM into the same bounded interruption path as Ctrl-C."""

    try:
        signal_name = signal.Signals(signum).name
    except ValueError:
        signal_name = f"signal {signum}"
    raise KeyboardInterrupt(f"received {signal_name}")


def install_sigterm_handler() -> Any:
    previous = signal.getsignal(signal.SIGTERM)
    signal.signal(signal.SIGTERM, raise_for_sigterm)
    return previous


def fail(message: str) -> NoReturn:
    raise BringupError(message)


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def parse_time(value: Any, label: str) -> dt.datetime:
    if not isinstance(value, str) or not value.strip():
        fail(f"{label} is missing a timestamp")
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as exc:
        fail(f"{label} has an invalid timestamp: {exc}")
    if parsed.tzinfo is None:
        fail(f"{label} timestamp has no timezone")
    return parsed.astimezone(dt.timezone.utc)


def canonical(path: Path) -> Path:
    return Path(os.path.abspath(os.fspath(path.expanduser()))).resolve(strict=False)


def absolute_option_path(path: Path, label: str) -> Path:
    expanded = path.expanduser()
    if not expanded.is_absolute():
        fail(f"{label} must be an absolute path: {path}")
    return canonical(expanded)


def reject_sdk_path(path: Path, label: str) -> None:
    """Keep SwiftPM scratch data out of Xcode and Command Line Tools SDKs."""

    resolved = canonical(path)
    if "SDKs" in resolved.parts or any(part.endswith(".sdk") for part in resolved.parts):
        fail(f"{label} must not be an Apple SDK directory: {resolved}")
    command_line_tools = Path("/Library/Developer/CommandLineTools")
    try:
        resolved.relative_to(command_line_tools)
    except ValueError:
        pass
    else:
        fail(f"{label} must not be inside Command Line Tools: {resolved}")
    for ancestor in resolved.parents:
        if ancestor.name.endswith(".app") and "Developer" in resolved.parts and "Platforms" in resolved.parts:
            fail(f"{label} must not be inside an Xcode developer directory: {resolved}")


def resolve_runtime_cli(option: Path | None, repo_root: Path) -> Path:
    source = absolute_option_path(option, "--runtime-cli") if option is not None else canonical(repo_root / ".build" / "debug" / "MeoMeoRuntime")
    require_regular(source, "runtime CLI executable")
    if not os.access(source, os.X_OK):
        fail(f"runtime CLI executable is not executable: {source}")
    return source


def resolve_swift_build_dir(option: Path | None, *, create: bool = False) -> Path | None:
    if option is None:
        return None
    scratch = absolute_option_path(option, "--swift-build-dir")
    reject_sdk_path(scratch, "--swift-build-dir")
    if os.path.lexists(scratch):
        require_directory(scratch, "SwiftPM scratch directory")
    elif create:
        try:
            scratch.mkdir(mode=0o700, parents=True, exist_ok=False)
        except OSError as exc:
            fail(f"could not create SwiftPM scratch directory {scratch}: {exc}")
        require_directory(scratch, "SwiftPM scratch directory")
    else:
        fail(f"SwiftPM scratch directory does not exist: {scratch}")
    return scratch


def reject_symlink(path: Path, label: str) -> None:
    try:
        if path.is_symlink():
            fail(f"{label} must not be a symlink: {path}")
    except OSError as exc:
        fail(f"could not inspect {label} {path}: {exc}")


def require_regular(path: Path, label: str) -> Path:
    reject_symlink(path, label)
    try:
        info = path.stat()
    except OSError as exc:
        fail(f"{label} is unavailable at {path}: {exc}")
    if not stat.S_ISREG(info.st_mode):
        fail(f"{label} is not a regular file: {path}")
    return path


def require_directory(path: Path, label: str) -> Path:
    reject_symlink(path, label)
    try:
        info = path.stat()
    except OSError as exc:
        fail(f"{label} is unavailable at {path}: {exc}")
    if not stat.S_ISDIR(info.st_mode):
        fail(f"{label} is not a directory: {path}")
    return path


def require_absent(path: Path, label: str) -> None:
    if os.path.lexists(path):
        fail(f"{label} already exists; refusing to overwrite it: {path}")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as source:
            for block in iter(lambda: source.read(HASH_CHUNK_BYTES), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")
    return digest.hexdigest()


def load_json(path: Path, label: str) -> dict[str, Any]:
    require_regular(path, label)
    try:
        if path.stat().st_size > MAX_JSON_BYTES:
            fail(f"{label} is larger than the JSON safety limit: {path}")
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} is not a JSON object: {path}")
    return value


def required_string(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        fail(f"{label} must be a non-empty string")
    return value


def required_bool(value: Any, label: str) -> bool:
    if not isinstance(value, bool):
        fail(f"{label} must be boolean")
    return value


def json_bytes(value: Any, *, sort_keys: bool = True) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=sort_keys) + "\n").encode("utf-8")


def atomic_replace_json(
    path: Path, value: dict[str, Any], mode: int = 0o600, *, sort_keys: bool = True
) -> None:
    """Replace a coordinator file atomically, refusing a symlink destination."""

    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    reject_symlink(path, "atomic JSON destination")
    temporary: Path | None = None
    try:
        descriptor, temporary_name = tempfile.mkstemp(
            prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent)
        )
        temporary = Path(temporary_name)
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "wb") as output:
            output.write(json_bytes(value, sort_keys=sort_keys))
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        temporary = None
        os.chmod(path, mode)
    except OSError as exc:
        fail(f"could not atomically write {path}: {exc}")
    finally:
        if temporary is not None:
            try:
                temporary.unlink()
            except OSError:
                pass


def atomic_create_json(path: Path, value: dict[str, Any], mode: int = 0o600) -> None:
    """Create a JSON record exactly once; never replace an acceptance record."""

    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    reject_symlink(path, "create-only JSON destination")
    temporary: Path | None = None
    try:
        descriptor, temporary_name = tempfile.mkstemp(
            prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent)
        )
        temporary = Path(temporary_name)
        os.fchmod(descriptor, mode)
        with os.fdopen(descriptor, "wb") as output:
            output.write(json_bytes(value))
            output.flush()
            os.fsync(output.fileno())
        # link() is create-only on the same filesystem and therefore protects
        # the no-overwrite property if another process races this coordinator.
        os.link(temporary, path)
        temporary.unlink()
        temporary = None
        os.chmod(path, mode)
    except FileExistsError:
        fail(f"create-only JSON destination already exists: {path}")
    except OSError as exc:
        fail(f"could not create {path}: {exc}")
    finally:
        if temporary is not None:
            try:
                temporary.unlink()
            except OSError:
                pass


def atomic_copy(
    source: Path,
    destination: Path,
    mode: int = 0o600,
    *,
    source_label: str = "source file",
    destination_label: str = "copy destination",
) -> None:
    require_regular(source, source_label)
    reject_symlink(destination, destination_label)
    destination.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    temporary: Path | None = None
    try:
        descriptor, temporary_name = tempfile.mkstemp(
            prefix=f".{destination.name}.", suffix=".tmp", dir=str(destination.parent)
        )
        temporary = Path(temporary_name)
        os.fchmod(descriptor, mode)
        with source.open("rb") as input_file, os.fdopen(descriptor, "wb") as output:
            shutil.copyfileobj(input_file, output, length=HASH_CHUNK_BYTES)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, destination)
        temporary = None
        os.chmod(destination, mode)
    except OSError as exc:
        fail(f"could not copy {source} to {destination}: {exc}")
    finally:
        if temporary is not None:
            try:
                temporary.unlink()
            except OSError:
                pass


def relpath(path: Path, root: Path) -> str:
    try:
        return path.resolve(strict=False).relative_to(root.resolve(strict=False)).as_posix()
    except ValueError:
        return path.as_posix()


def workspace_fingerprint(repo_root: Path) -> dict[str, Any]:
    """Hash the source inputs that must remain stable during bring-up."""

    repo_root = canonical(repo_root)
    required = [repo_root / "Package.swift", repo_root / "Scripts" / "prepare-android-engine.py"]
    required.extend(sorted(repo_root.glob("Sources/**/*.swift")))
    required.extend(sorted(repo_root.glob("Tests/**/*.swift")))
    required.extend(sorted(repo_root.glob("RuntimeBridge/*.py")))
    required.extend(sorted(repo_root.glob("RuntimeBridge/generated/**/*.py")))
    required.append(repo_root / ".build" / "MemoryProbe" / "OrbitProbe.apk")
    unique: dict[str, Path] = {}
    for path in required:
        unique[relpath(path, repo_root)] = path
    entries: list[dict[str, Any]] = []
    for relative, path in sorted(unique.items()):
        require_regular(path, f"protected workspace input {relative}")
        info = path.stat()
        entries.append(
            {
                "path": relative,
                "bytes": info.st_size,
                "sha256": sha256_file(path),
            }
        )
    if not any(entry["path"].startswith("Sources/") for entry in entries):
        fail("protected workspace has no Swift sources")
    if not any(entry["path"].startswith("Tests/") for entry in entries):
        fail("protected workspace has no Swift tests")
    if not any(entry["path"] == "RuntimeBridge/runtime_bridge.py" for entry in entries):
        fail("protected workspace is missing RuntimeBridge/runtime_bridge.py")
    if not any(entry["path"].startswith("RuntimeBridge/generated/") for entry in entries):
        fail("protected workspace has no generated RuntimeBridge protocol modules")
    digest = hashlib.sha256(json.dumps(entries, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    return {"digest": digest, "files": entries}


def assert_workspace_unchanged(repo_root: Path, expected: dict[str, Any]) -> None:
    current = workspace_fingerprint(repo_root)
    if current["digest"] != expected.get("digest") or current["files"] != expected.get("files"):
        raise WorkspaceChanged(
            "protected source workspace changed after the bring-up fingerprint was captured"
        )


def validate_status_shape(status: dict[str, Any], status_path: Path) -> None:
    if status.get("schema") != STATUS_SCHEMA:
        fail(f"unsupported host status schema in {status_path}: {status.get('schema')!r}")
    if status.get("product") != "MeoMeoPlayer" or status.get("component") != COMPONENT:
        fail(f"host status is not the MeoMeoPlayer Android engine job: {status_path}")
    required_string(status.get("log_file"), "host status log_file")
    required_string(status.get("source_root"), "host status source_root")
    required_string(status.get("engine_root"), "host status engine_root")
    required_string(status.get("action"), "host status action")
    required_string(status.get("recorded_at_utc"), "host status recorded_at_utc")


def status_identity(status: dict[str, Any]) -> dict[str, Any]:
    """The fields that identify one external build job across status writes."""

    identity: dict[str, Any] = {}
    for key in ("product", "component", "action", "jobs", "manifest_branch", "log_file", "source_root", "engine_root"):
        if key in status:
            identity[key] = status[key]
    return identity


def resolve_status_path(value: Any, label: str) -> Path:
    return canonical(Path(required_string(value, label)))


def verify_initial_host_job(
    status: dict[str, Any], status_path: Path, build_log: Path, engine_root: Path
) -> tuple[dict[str, Any], dt.datetime]:
    validate_status_shape(status, status_path)
    if status.get("status") != "running":
        fail(
            "the continuation must capture an actively running host build; "
            f"current status is {status.get('status')!r}"
        )
    if status.get("action") != "build":
        fail(f"host status action is not build: {status.get('action')!r}")
    expected_log = canonical(build_log)
    status_log = resolve_status_path(status.get("log_file"), "host status log_file")
    if status_log != expected_log:
        fail(f"host build log does not match --build-log: status={status_log}, argument={expected_log}")
    require_regular(expected_log, "captured host build log")
    expected_source = canonical(engine_root / "source")
    status_source = resolve_status_path(status.get("source_root"), "host status source_root")
    if status_source != expected_source:
        fail(f"host source root does not match engine root: {status_source} != {expected_source}")
    status_engine = resolve_status_path(status.get("engine_root"), "host status engine_root")
    if status_engine != canonical(engine_root):
        fail(f"host engine root changed before capture: {status_engine}")
    recorded = parse_time(status.get("recorded_at_utc"), "captured host status")
    return status_identity(status), recorded


def verify_status_identity(
    status: dict[str, Any],
    status_path: Path,
    expected_identity: dict[str, Any],
    expected_log: Path,
    expected_source: Path,
    expected_engine_root: Path,
) -> None:
    validate_status_shape(status, status_path)
    current_identity = status_identity(status)
    for key, expected in expected_identity.items():
        if current_identity.get(key) != expected:
            fail(f"external host build identity changed for {key}: {expected!r} -> {current_identity.get(key)!r}")
    if resolve_status_path(status.get("log_file"), "host status log_file") != expected_log:
        fail("external host build log identity changed")
    if resolve_status_path(status.get("source_root"), "host status source_root") != expected_source:
        fail("external host source workspace changed")
    if resolve_status_path(status.get("engine_root"), "host status engine_root") != expected_engine_root:
        fail("external host engine root changed")
    require_regular(expected_log, "captured host build log")


def load_status_for_wait(status_path: Path) -> dict[str, Any] | None:
    try:
        return load_json(status_path, "host build status")
    except BringupError:
        # The build script writes this small record directly. A short partial
        # read is treated as transient during the wait; a persistent problem
        # eventually becomes the finite wait timeout failure.
        return None


def validate_build_provenance(path: Path, captured_time: dt.datetime) -> dict[str, Any]:
    provenance = load_json(path, "host build provenance")
    if provenance.get("schema") != BUILD_PROVENANCE_SCHEMA:
        fail(f"unsupported host build provenance schema: {provenance.get('schema')!r}")
    if provenance.get("product") != "MeoMeoPlayer" or provenance.get("component") != COMPONENT:
        fail("host build provenance is not a MeoMeoPlayer Android engine record")
    if provenance.get("target") != "darwin_aarch64" or provenance.get("configuration") != "release":
        fail("host build provenance is not a Darwin ARM64 release")
    source_root_value = provenance.get("source_root")
    if source_root_value is not None:
        if canonical(Path(required_string(source_root_value, "host provenance.source_root"))) != canonical(path.parent.parent / "source"):
            fail("host build provenance points at a different source checkout")
    recorded = parse_time(provenance.get("recorded_at_utc"), "host build provenance")
    if recorded < captured_time:
        fail(
            "host build provenance is older than the captured build job; "
            "refusing to consume a stale successful artifact"
        )
    artifact = provenance.get("artifact")
    if not isinstance(artifact, dict):
        fail("host build provenance has no artifact object")
    artifact_path = Path(required_string(artifact.get("path"), "host artifact.path")).expanduser()
    require_regular(artifact_path, "host release artifact")
    expected_hash = required_string(artifact.get("sha256"), "host artifact.sha256").lower()
    if len(expected_hash) != 64 or any(char not in "0123456789abcdef" for char in expected_hash):
        fail("host artifact.sha256 is not a hexadecimal SHA-256 digest")
    if sha256_file(artifact_path) != expected_hash:
        fail("host release artifact does not match its build provenance hash")
    return provenance


def wait_for_host_build(
    *,
    status_path: Path,
    build_log: Path,
    engine_root: Path,
    repo_root: Path,
    expected_identity: dict[str, Any],
    captured_time: dt.datetime,
    workspace: dict[str, Any],
    coordinator: "Coordinator",
    max_wait_seconds: float,
    poll_seconds: float,
) -> tuple[dict[str, Any], dict[str, Any]]:
    expected_log = canonical(build_log)
    expected_source = canonical(engine_root / "source")
    expected_engine_root = canonical(engine_root)
    deadline = time.monotonic() + max_wait_seconds
    last_status: dict[str, Any] | None = None
    last_note = "waiting for status"
    while time.monotonic() < deadline:
        assert_workspace_unchanged(repo_root, workspace)
        status = load_status_for_wait(status_path)
        if status is None:
            last_note = "host status is temporarily unavailable; waiting"
        else:
            verify_status_identity(
                status,
                status_path,
                expected_identity,
                expected_log,
                expected_source,
                expected_engine_root,
            )
            last_status = status
            state = status.get("status")
            if state == "failed":
                fail(f"external host build reported failed: {status.get('detail', '')}")
            if state == "built":
                status_time = parse_time(status.get("recorded_at_utc"), "built host status")
                if status_time < captured_time:
                    fail("built host status is older than the captured build job")
                provenance_path = canonical(engine_root / "provenance" / "build-provenance.json")
                provenance = validate_build_provenance(provenance_path, captured_time)
                assert_workspace_unchanged(repo_root, workspace)
                coordinator.update(
                    "host_build_built",
                    status="running",
                    host_status=status,
                    build_provenance_path=str(provenance_path),
                    build_provenance_sha256=sha256_file(provenance_path),
                )
                return status, provenance
            if state != "running":
                fail(f"external host build left running state without built result: {state!r}")
            last_note = "external host build is still running"
        coordinator.maybe_update_wait(last_note, last_status)
        time.sleep(min(max(poll_seconds, 0.2), 60.0))
    if last_status is not None:
        fail(f"timed out waiting for host build after {max_wait_seconds:.0f}s; last status={last_status.get('status')!r}")
    fail(f"timed out waiting for a readable host status after {max_wait_seconds:.0f}s")


REDACTION_PATTERNS = [
    (re.compile(r"(?i)(authorization\s*:\s*bearer\s+)[^\s]+"), r"\1<redacted>"),
    (re.compile(r"(?i)(\b(?:token|password|passwd|secret|credential|api[_-]?key)\s*[:=]\s*)[^\s,;]+"), r"\1<redacted>"),
    (re.compile(r"(?i)(\b(?:GITHUB|GOOGLE|AWS|AZURE)_[A-Z0-9_]*(?:TOKEN|KEY|SECRET|PASSWORD)\s*=)[^\s]+"), r"\1<redacted>"),
]


def redact_output(value: str) -> str:
    for pattern, replacement in REDACTION_PATTERNS:
        value = pattern.sub(replacement, value)
    return value


def terminate_owned_process(process: subprocess.Popen[bytes], grace_seconds: float = 5.0) -> None:
    """Terminate only the process group created by this coordinator."""

    if process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + grace_seconds
    while process.poll() is None and time.monotonic() < deadline:
        time.sleep(0.05)
    if process.poll() is None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass


def run_owned_command(
    argv: list[str],
    *,
    cwd: Path,
    env: dict[str, str] | None,
    timeout_seconds: float,
    log_path: Path,
    guard: Callable[[], None] | None = None,
    allow_nonzero: bool = False,
) -> int:
    """Run one command without a shell, with bounded output and owned cleanup."""

    if not argv or any(not isinstance(item, str) or not item for item in argv):
        fail("child command contains an invalid argument")
    require_directory(cwd, "child command working directory")
    log_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    reject_symlink(log_path, "child command log")
    try:
        log_file = log_path.open("wb")
    except OSError as exc:
        fail(f"could not open child command log {log_path}: {exc}")
    try:
        process = subprocess.Popen(
            argv,
            cwd=str(cwd),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            close_fds=True,
        )
    except OSError as exc:
        log_file.close()
        fail(f"could not start child command {argv[0]}: {exc}")

    assert process.stdout is not None
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    pending = b""
    start = time.monotonic()
    next_guard = start
    failure: BringupError | None = None

    def write_lines(data: bytes, final: bool = False) -> None:
        nonlocal pending
        pending += data
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            log_file.write(redact_output(line.decode("utf-8", "replace")).encode("utf-8") + b"\n")
        if final and pending:
            log_file.write(redact_output(pending.decode("utf-8", "replace")).encode("utf-8"))
            pending = b""
        log_file.flush()

    try:
        while True:
            now = time.monotonic()
            if now >= start + timeout_seconds:
                failure = BringupError(
                    f"child command timed out after {timeout_seconds:.0f}s; log preserved at {log_path}"
                )
                terminate_owned_process(process)
                break
            if guard is not None and now >= next_guard:
                try:
                    guard()
                except BringupError as exc:
                    failure = exc
                    terminate_owned_process(process)
                    break
                next_guard = now + 1.0
            events = selector.select(timeout=0.25)
            for key, _ in events:
                try:
                    chunk = os.read(key.fileobj.fileno(), 8192)
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        chunk = b""
                    else:
                        failure = BringupError(f"could not read child output: {exc}")
                        terminate_owned_process(process)
                        chunk = b""
                if chunk:
                    write_lines(chunk)
                else:
                    try:
                        selector.unregister(key.fileobj)
                    except Exception:
                        pass
            if process.poll() is not None and not selector.get_map():
                break
        if failure is None:
            write_lines(b"", final=True)
            return_code = process.wait()
        else:
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                terminate_owned_process(process, grace_seconds=0.5)
            return_code = process.returncode if process.returncode is not None else -1
    except BaseException:
        # Ctrl-C and other Python-level interruptions must not leave a child
        # process or its private descendants running behind the coordinator.
        terminate_owned_process(process)
        raise
    finally:
        try:
            selector.close()
        except Exception:
            pass
        try:
            process.stdout.close()
        except Exception:
            pass
        write_lines(b"", final=True)
        log_file.flush()
        os.fsync(log_file.fileno())
        log_file.close()

    if failure is not None:
        raise failure
    if return_code != 0 and not allow_nonzero:
        fail(f"child command exited with status {return_code}; log preserved at {log_path}")
    return return_code


class ExclusiveBringupLock:
    def __init__(self, bringup_root: Path) -> None:
        self.bringup_root = bringup_root
        self.lock_path = bringup_root / ".lock"
        self.descriptor: int | None = None

    def acquire(self) -> None:
        self.bringup_root.mkdir(mode=0o700, parents=True, exist_ok=True)
        reject_symlink(self.bringup_root, "bring-up directory")
        try:
            self.descriptor = os.open(
                self.lock_path,
                os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0),
                0o600,
            )
            os.chmod(self.lock_path, 0o600)
            fcntl.flock(self.descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            if self.descriptor is not None:
                os.close(self.descriptor)
                self.descriptor = None
            if exc.errno in (errno.EACCES, errno.EAGAIN):
                fail(f"another Android engine bring-up is already running: {self.lock_path}")
            fail(f"could not acquire bring-up lock {self.lock_path}: {exc}")

    def close(self) -> None:
        if self.descriptor is not None:
            try:
                fcntl.flock(self.descriptor, fcntl.LOCK_UN)
            finally:
                os.close(self.descriptor)
                self.descriptor = None

    def __enter__(self) -> "ExclusiveBringupLock":
        self.acquire()
        return self

    def __exit__(self, *_: object) -> None:
        self.close()


class Coordinator:
    def __init__(
        self,
        report_path: Path,
        *,
        run_id: str,
        repo_root: Path,
        engine_root: Path,
        run_dir: Path,
        build_log: Path,
        workspace: dict[str, Any],
        captured_identity: dict[str, Any],
        captured_time: dt.datetime,
        cleanup_executable: Path,
        cleanup_executable_sha256: str,
        cleanup_source: Path,
        cleanup_source_sha256: str,
        swift_build_dir: Path | None,
    ) -> None:
        self.report_path = report_path
        self.last_wait_write = 0.0
        self.data: dict[str, Any] = {
            "schema": COORDINATOR_SCHEMA,
            "product": "MeoMeoPlayer",
            "component": COMPONENT,
            "status": "running",
            "stage": "starting",
            "run_id": run_id,
            "started_at_utc": utc_now(),
            "updated_at_utc": utc_now(),
            "repo_root": str(repo_root),
            "engine_root": str(engine_root),
            "run_directory": str(run_dir),
            "build_log": str(build_log),
            "captured_host_job": captured_identity,
            "captured_host_job_time": captured_time.isoformat().replace("+00:00", "Z"),
            "workspace_fingerprint": workspace,
            "cleanup_executable": {
                "path": str(cleanup_executable),
                "sha256": cleanup_executable_sha256,
                "source": str(cleanup_source),
                "source_sha256": cleanup_source_sha256,
            },
            "swift_build_dir": str(swift_build_dir) if swift_build_dir is not None else None,
            "claims": {
                "custom_os": False,
                "custom_guest_built": False,
                "game_compatibility": False,
                "play_store": False,
                "play_integrity": False,
            },
        }
        self.write()

    def write(self) -> None:
        self.data["updated_at_utc"] = utc_now()
        atomic_replace_json(self.report_path, self.data)

    def update(self, stage: str, *, status: str | None = None, **fields: Any) -> None:
        self.data["stage"] = stage
        if status is not None:
            self.data["status"] = status
        self.data.update(fields)
        self.write()

    def maybe_update_wait(self, detail: str, host_status: dict[str, Any] | None) -> None:
        now = time.monotonic()
        if now - self.last_wait_write < 30.0:
            return
        self.last_wait_write = now
        self.data["stage"] = "waiting_for_host_build"
        self.data["wait_detail"] = detail
        if host_status is not None:
            self.data["last_host_status"] = {
                "status": host_status.get("status"),
                "recorded_at_utc": host_status.get("recorded_at_utc"),
                "detail": host_status.get("detail"),
            }
        self.write()


def load_receipt_for_verification(path: Path) -> dict[str, Any]:
    receipt = load_json(path, "Android engine receipt")
    if receipt.get("schema") != "meomeoplayer.android-engine-receipt.v1":
        fail(f"unsupported Android engine receipt schema: {receipt.get('schema')!r}")
    for key in ("engine_path", "engine_sha256", "zip_sha256", "source_provenance_sha256", "pinned_manifest_sha256"):
        required_string(receipt.get(key), f"receipt.{key}")
    if receipt.get("target") not in (None, "darwin_aarch64"):
        fail(f"receipt target is not darwin_aarch64: {receipt.get('target')!r}")
    if receipt.get("configuration") not in (None, "release"):
        fail(f"receipt configuration is not release: {receipt.get('configuration')!r}")
    for key in ("custom_guest_built", "game_compatibility", "play_store", "play_integrity"):
        if receipt.get(key) is True:
            fail(f"receipt contains prohibited positive claim: {key}")
    claims = receipt.get("claims")
    if claims is not None:
        if not isinstance(claims, dict):
            fail("receipt.claims is not an object")
        for key in ("customGuestBuilt", "game", "store", "integrity"):
            if claims.get(key) is True:
                fail(f"receipt contains prohibited positive claim: claims.{key}")
    engine_path = canonical(Path(receipt["engine_path"]))
    require_regular(engine_path, "receipt engine")
    actual_engine = sha256_file(engine_path)
    if actual_engine.lower() != receipt["engine_sha256"].lower():
        fail("prepared engine hash does not match its receipt")
    return receipt


def validate_smoke_report(report_path: Path, receipt_path: Path, receipt: dict[str, Any], started_ns: int) -> dict[str, Any]:
    require_regular(report_path, "Android engine smoke report")
    if report_path.stat().st_mtime_ns <= started_ns:
        fail("Android engine smoke report is stale; it was not written by this run")
    report = load_json(report_path, "Android engine smoke report")
    if report.get("schema") != SMOKE_SCHEMA:
        fail(f"unsupported Android engine smoke schema: {report.get('schema')!r}")
    if report.get("status") != "passed":
        fail(f"Android engine smoke did not pass: {report.get('status')!r}")
    reported_receipt = canonical(Path(required_string(report.get("receipt_path"), "smoke.receipt_path")))
    if reported_receipt != canonical(receipt_path):
        fail("Android engine smoke report points to a different receipt")
    reported_engine = canonical(Path(required_string(report.get("engine_path"), "smoke.engine_path")))
    receipt_engine = canonical(Path(receipt["engine_path"]))
    if reported_engine != receipt_engine:
        fail("Android engine smoke report points to a different engine")
    if required_string(report.get("engine_sha256"), "smoke.engine_sha256").lower() != receipt["engine_sha256"].lower():
        fail("Android engine smoke engine hash does not match the receipt")
    for report_key, receipt_key in (
        ("zip_sha256", "zip_sha256"),
        ("source_provenance_sha256", "source_provenance_sha256"),
        ("pinned_manifest_sha256", "pinned_manifest_sha256"),
    ):
        if required_string(report.get(report_key), f"smoke.{report_key}").lower() != str(receipt[receipt_key]).lower():
            fail(f"Android engine smoke {report_key} does not match the receipt")
    if report.get("root_uid") != 0:
        fail("Android engine smoke did not verify guest UID 0")
    if report.get("display_transport", "").lower() != "mmap" or report.get("display_frame_verified") is not True:
        fail("Android engine smoke did not verify an MMAP display frame")
    memory = report.get("memory_read")
    if not isinstance(memory, dict) or memory.get("status", "").lower() != "complete" or memory.get("bytes") != 32:
        fail("Android engine smoke did not verify a complete 32-byte memory read")
    prefix = required_string(memory.get("prefix"), "smoke.memory_read.prefix").lower()
    if not prefix.startswith("7f454c46"):
        fail("Android engine smoke memory read is not an ELF header")
    if report.get("native_touch_verified") is not True:
        fail("Android engine smoke did not verify native touch")
    if report.get("runtime_cleaned") is not True or report.get("avd_cleaned") is not True:
        fail("Android engine smoke did not verify cleanup")
    for key in ("custom_guest_built", "game_compatibility", "play_store", "play_integrity"):
        if report.get(key) is True:
            fail(f"Android engine smoke contains prohibited positive claim: {key}")
    claims = report.get("claims")
    if claims is not None:
        if not isinstance(claims, dict):
            fail("smoke.claims is not an object")
        for key in ("customGuestBuilt", "game", "store", "integrity"):
            if claims.get(key) is True:
                fail(f"Android engine smoke contains prohibited positive claim: claims.{key}")
    return report


def parse_cleanup_result(log_path: Path) -> dict[str, Any] | None:
    """Extract only the known cleanup result object from redacted CLI output."""

    try:
        text = log_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    decoder = json.JSONDecoder()
    for match in re.finditer(r"\{", text):
        try:
            value, _ = decoder.raw_decode(text[match.start() :])
        except json.JSONDecodeError:
            continue
        if isinstance(value, dict) and value.get("schema") == CLEANUP_SCHEMA:
            return value
    return None


def cleanup_owned_guest_after_smoke(
    *,
    cleanup_binary: Path,
    cleanup_binary_sha256: str,
    smoke_report_path: Path,
    run_dir: Path,
    timeout_seconds: float,
) -> dict[str, Any]:
    """Clean only the guest named by a previously emitted own smoke report.

    The smoke process group has already been terminated before this callback is
    entered. The coordinator-owned, hash-sealed CLI copy is the only
    executable used; no path from the JSON report or mutable workspace is
    executed. Missing/partial reports and no-live-guest results are recorded
    as bounded, non-destructive outcomes.
    """

    result: dict[str, Any] = {
        "attempted": False,
        "status": "not_attempted",
        "smoke_report_path": str(smoke_report_path),
        "cleanup_executable": str(cleanup_binary),
        "cleanup_executable_sha256": cleanup_binary_sha256,
        "claims": {
            "custom_guest_built": False,
            "game_compatibility": False,
            "play_store": False,
            "play_integrity": False,
        },
    }
    if not os.path.lexists(smoke_report_path):
        result.update({"status": "no_report", "detail": "The smoke process emitted no report."})
        return result
    try:
        require_regular(smoke_report_path, "failed smoke report")
    except BringupError as exc:
        result.update({"status": "invalid_report_path", "detail": redact_output(str(exc))})
        return result

    try:
        require_regular(cleanup_binary, "sealed smoke cleanup executable")
        if not os.access(cleanup_binary, os.X_OK):
            fail(f"sealed smoke cleanup executable is not executable: {cleanup_binary}")
        if not re.fullmatch(r"[0-9a-fA-F]{64}", cleanup_binary_sha256):
            fail("sealed smoke cleanup executable has an invalid expected SHA-256")
        actual_cleanup_hash = sha256_file(cleanup_binary)
        if actual_cleanup_hash.lower() != cleanup_binary_sha256.lower():
            result.update(
                {
                    "status": "cleanup_executable_changed",
                    "detail": "The private cleanup executable no longer matches its launch-time SHA-256.",
                    "actual_sha256": actual_cleanup_hash,
                }
            )
            return result
    except BringupError as exc:
        result.update({"status": "cleanup_unavailable", "detail": redact_output(str(exc))})
        return result

    cleanup_log = run_dir / "android-cleanup.log"
    result["attempted"] = True
    result["cleanup_log"] = str(cleanup_log)
    try:
        exit_code = run_owned_command(
            [str(cleanup_binary), "android-cleanup", str(smoke_report_path)],
            cwd=run_dir,
            env=os.environ.copy(),
            timeout_seconds=timeout_seconds,
            log_path=cleanup_log,
            allow_nonzero=True,
        )
    except BringupError as exc:
        result.update({"status": "cleanup_failed", "detail": redact_output(str(exc))})
        return result

    result["exit_code"] = exit_code
    machine_result = parse_cleanup_result(cleanup_log)
    if machine_result is None:
        result.update({"status": "cleanup_failed", "detail": "The cleanup CLI emitted no recognized result."})
        return result
    result["cli_result"] = machine_result
    cli_status = machine_result.get("status")
    if machine_result.get("schema") != CLEANUP_SCHEMA:
        result.update({"status": "cleanup_failed", "detail": "The cleanup CLI returned an unknown schema."})
    elif cli_status in ("stopped", "no_owned_running_guest") and exit_code == 0:
        result["status"] = cli_status
    else:
        result.update({"status": "cleanup_failed", "detail": f"Cleanup CLI returned status {cli_status!r} with exit {exit_code}."})
    return result


def make_bringup_result(
    *,
    run_id: str,
    host_status: dict[str, Any],
    provenance_path: Path,
    provenance_sha256: str,
    receipt_path: Path,
    receipt: dict[str, Any],
    smoke_path: Path,
    smoke: dict[str, Any],
    gate_log: Path,
    repo_root: Path,
    run_dir: Path,
) -> dict[str, Any]:
    return {
        "schema": BRINGUP_RESULT_SCHEMA,
        "product": "MeoMeoPlayer",
        "component": COMPONENT,
        "status": "passed",
        "created_at_utc": utc_now(),
        "run_id": run_id,
        "scope": "Source-built AOSP Android host engine plus own root/MMAP/memory/touch smoke only.",
        "repo_root": str(repo_root),
        "bringup_run_directory": str(run_dir),
        "host_status": {
            "status": host_status.get("status"),
            "recorded_at_utc": host_status.get("recorded_at_utc"),
            "log_file": host_status.get("log_file"),
            "source_root": host_status.get("source_root"),
        },
        "build_provenance": {
            "path": str(provenance_path),
            "sha256": provenance_sha256,
        },
        "receipt": {
            "path": str(receipt_path),
            "engine_path": receipt.get("engine_path"),
            "engine_sha256": receipt.get("engine_sha256"),
            "zip_sha256": receipt.get("zip_sha256"),
            "source_provenance_sha256": receipt.get("source_provenance_sha256"),
            "pinned_manifest_sha256": receipt.get("pinned_manifest_sha256"),
        },
        "smoke_report": {
            "path": str(smoke_path),
            "status": smoke.get("status"),
            "root_uid": smoke.get("root_uid"),
            "display_transport": smoke.get("display_transport"),
            "display_frame_verified": smoke.get("display_frame_verified"),
            "memory_read": smoke.get("memory_read"),
            "native_touch_verified": smoke.get("native_touch_verified"),
            "runtime_cleaned": smoke.get("runtime_cleaned"),
            "avd_cleaned": smoke.get("avd_cleaned"),
        },
        "shared_swift_gate_log": str(gate_log),
        "claims": {
            "custom_os": False,
            "custom_guest_built": False,
            "game_compatibility": False,
            "play_store": False,
            "play_integrity": False,
        },
    }


def make_flat_acceptance(smoke: dict[str, Any], run_id: str) -> dict[str, Any]:
    """Publish the exact flat smoke schema consumed by Swift acceptance code."""

    if smoke.get("schema") != SMOKE_SCHEMA or smoke.get("status") != "passed":
        fail("cannot create the default acceptance record from a non-passed smoke report")
    acceptance = dict(smoke)
    acceptance["acceptance_recorded_at_utc"] = utc_now()
    acceptance["bringup_run_id"] = run_id
    acceptance["acceptance_scope"] = (
        "Source-built AOSP Android host engine plus own root/MMAP/memory/touch smoke only."
    )
    return acceptance


def update_post_acceptance_metadata(repo_root: Path) -> dict[str, Any]:
    """Record only the verified smoke milestone in the existing JSON facts.

    This function is called after the create-only acceptance record exists. It
    validates the existing false compatibility flags first and preserves all
    unrelated JSON keys. A failure is intentionally reported as a warning by
    the coordinator; it can never remove or invalidate the acceptance record.
    """

    development_path = repo_root / "output" / "native" / "development-verification.json"
    scope_path = repo_root / "architecture" / "runtime-implementation-scope.json"
    development = load_json(development_path, "development verification")
    scope = load_json(scope_path, "runtime implementation scope")

    host = development.get("androidHostEngine")
    if not isinstance(host, dict):
        fail("development verification is missing androidHostEngine")
    for key in ("status",):
        if key not in host:
            fail(f"development verification is missing androidHostEngine.{key}")
    if "independentAndroidBootObserved" not in development:
        fail("development verification is missing independentAndroidBootObserved")
    for key in ("lienQuanCompatibilityVerified", "playStoreVerified", "playIntegrityVerified"):
        if development.get(key) is not False:
            fail(f"development verification {key} is not false; refusing to change facts")

    native_development = scope.get("native_runtime_development")
    if not isinstance(native_development, dict):
        fail("runtime implementation scope is missing native_runtime_development")
    host_scope = native_development.get("android_host_engine")
    if not isinstance(host_scope, dict):
        fail("runtime implementation scope is missing android_host_engine")
    if "status" not in host_scope:
        fail("runtime implementation scope is missing android_host_engine.status")
    if "independent_android_guest_boot_observed" not in native_development:
        fail("runtime implementation scope is missing independent_android_guest_boot_observed")

    stamp = utc_now()
    host["status"] = "built_android_smoke_passed"
    host["smokeReport"] = "output/native/android-engine-smoke.json"
    host["bootObserved"] = True
    development["independentAndroidBootObserved"] = True
    development["recordedAtUTC"] = stamp
    host_scope["status"] = "built_android_smoke_passed"
    host_scope.pop("last_build_failure", None)
    native_development["independent_android_guest_boot_observed"] = True
    scope["updated_at_utc"] = stamp

    development_mode = stat.S_IMODE(development_path.stat().st_mode)
    scope_mode = stat.S_IMODE(scope_path.stat().st_mode)
    atomic_replace_json(development_path, development, mode=development_mode, sort_keys=False)
    atomic_replace_json(scope_path, scope, mode=scope_mode, sort_keys=False)
    return {
        "status": "updated",
        "recorded_at_utc": stamp,
        "development_verification": str(development_path),
        "runtime_scope": str(scope_path),
    }


def default_engine_root() -> Path:
    return Path.home() / "Library" / "Developer" / "MeoMeoPlayer" / "AndroidEngine"


def default_coordinator_path(repo_root: Path) -> Path:
    return repo_root / "output" / "native" / "android-bringup-coordinator.json"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-log", type=Path, help="exact log path captured by the already-running host build")
    parser.add_argument("--engine-root", type=Path, default=default_engine_root(), help="host-engine root (default: ~/Library/Developer/MeoMeoPlayer/AndroidEngine)")
    parser.add_argument("--status-path", type=Path, help="host status JSON (default: <engine-root>/status.json)")
    parser.add_argument("--coordinator-report", type=Path, help="atomic coordinator report (default: output/native/android-bringup-coordinator.json)")
    parser.add_argument("--runtime-cli", type=Path, help="absolute existing executable MeoMeoRuntime used for the shared gate and sealed cleanup copy")
    parser.add_argument("--swift-build-dir", type=Path, help="absolute existing SwiftPM scratch directory passed as --scratch-path to AndroidEngineSmokeTests")
    parser.add_argument("--wait-hours", type=float, default=DEFAULT_WAIT_HOURS, help="finite host-build wait budget (default: 12)")
    parser.add_argument("--poll-seconds", type=float, default=DEFAULT_POLL_SECONDS, help="host status polling interval (default: 10)")
    parser.add_argument("--prepare-timeout-seconds", type=float, default=DEFAULT_PREPARE_TIMEOUT)
    parser.add_argument("--smoke-timeout-seconds", type=float, default=DEFAULT_SMOKE_TIMEOUT)
    parser.add_argument("--gate-timeout-seconds", type=float, default=DEFAULT_GATE_TIMEOUT)
    parser.add_argument("--dry-run", action="store_true", help="validate the captured job and protected workspace without waiting or running children")
    parser.add_argument("--self-test", action="store_true", help="run deterministic synthetic coordinator checks; never touches the project runtime")
    return parser.parse_args(argv)


def validate_numeric_args(args: argparse.Namespace) -> None:
    for name in ("wait_hours", "poll_seconds", "prepare_timeout_seconds", "smoke_timeout_seconds", "gate_timeout_seconds"):
        value = getattr(args, name)
        if not isinstance(value, (int, float)) or value <= 0:
            fail(f"--{name.replace('_', '-')} must be positive")


def run_dry_run(args: argparse.Namespace, repo_root: Path, engine_root: Path, status_path: Path, build_log: Path) -> int:
    status = load_json(status_path, "host build status")
    identity, captured_time = verify_initial_host_job(status, status_path, build_log, engine_root)
    workspace = workspace_fingerprint(repo_root)
    cleanup_source = resolve_runtime_cli(args.runtime_cli, repo_root)
    cleanup_source_sha256 = sha256_file(cleanup_source)
    swift_build_dir = resolve_swift_build_dir(args.swift_build_dir, create=False)
    paths = {
        "build_provenance": str(canonical(engine_root / "provenance" / "build-provenance.json")),
        "receipt": str(canonical(engine_root / "provenance" / "android-engine-receipt.json")),
        "acceptance": str(canonical(engine_root / "provenance" / "android-engine-acceptance.json")),
        "bringup": str(canonical(engine_root / "provenance" / "bringup")),
    }
    print(
        json.dumps(
            {
                "status": "dry-run-passed",
                "scope": "Preflight only; no host wait, receipt, Swift test, VM, SDK, ADB, or app preference action.",
                "captured_host_job": identity,
                "captured_host_job_time": captured_time.isoformat().replace("+00:00", "Z"),
                "workspace_fingerprint": workspace,
                "cleanup_executable": {
                    "source": str(cleanup_source),
                    "sha256": cleanup_source_sha256,
                    "sealed_copy": "created only during the real coordinator run directory setup",
                },
                "swift_build_dir": str(swift_build_dir) if swift_build_dir is not None else None,
                "paths": paths,
            },
            indent=2,
            sort_keys=True,
        )
    )
    return 0


def run_self_tests() -> int:
    """Exercise drift/precondition gates with temporary synthetic records."""

    checks: list[str] = []
    previous_sigterm = signal.getsignal(signal.SIGTERM)
    try:
        try:
            raise_for_sigterm(signal.SIGTERM, None)
        except KeyboardInterrupt as exc:
            if "SIGTERM" not in str(exc):
                fail(f"self-test SIGTERM handler had an unexpected message: {exc!r}")
            checks.append("sigterm-interruption")
    finally:
        signal.signal(signal.SIGTERM, previous_sigterm)

    with tempfile.TemporaryDirectory(prefix="meomeoplayer-bringup-selftest-") as temporary:
        root = Path(temporary)
        (root / "Sources" / "Demo").mkdir(parents=True)
        (root / "Tests" / "Demo").mkdir(parents=True)
        (root / "Scripts").mkdir()
        (root / "RuntimeBridge" / "generated").mkdir(parents=True)
        (root / "Package.swift").write_text("// synthetic\n", encoding="utf-8")
        (root / "Scripts" / "prepare-android-engine.py").write_text("# synthetic\n", encoding="utf-8")
        (root / "Sources" / "Demo" / "Demo.swift").write_text("struct Demo {}\n", encoding="utf-8")
        (root / "Tests" / "Demo" / "DemoTests.swift").write_text("// synthetic\n", encoding="utf-8")
        (root / "RuntimeBridge" / "runtime_bridge.py").write_text("# synthetic bridge\n", encoding="utf-8")
        (root / "RuntimeBridge" / "generated" / "emulator_controller_pb2.py").write_text("# synthetic proto\n", encoding="utf-8")
        (root / "RuntimeBridge" / "generated" / "emulator_controller_pb2_grpc.py").write_text("# synthetic grpc proto\n", encoding="utf-8")
        (root / ".build" / "MemoryProbe").mkdir(parents=True)
        (root / ".build" / "MemoryProbe" / "OrbitProbe.apk").write_bytes(b"synthetic-apk")
        timeout_log = root / "owned-timeout.log"
        try:
            run_owned_command(
                ["/usr/bin/python3", "-c", "import time; time.sleep(60)"],
                cwd=root,
                env={},
                timeout_seconds=0.2,
                log_path=timeout_log,
            )
        except BringupError:
            if not timeout_log.is_file():
                fail("self-test owned-timeout did not preserve its bounded log")
            checks.append("owned-timeout")
        else:
            fail("self-test owned-timeout did not terminate the child")
        original = workspace_fingerprint(root)
        (root / "Sources" / "Demo" / "Demo.swift").write_text("struct Demo { let changed = true }\n", encoding="utf-8")
        try:
            assert_workspace_unchanged(root, original)
        except WorkspaceChanged:
            checks.append("workspace-change")
        else:
            fail("self-test workspace-change did not fail")

        status = {
            "schema": STATUS_SCHEMA,
            "product": "MeoMeoPlayer",
            "component": COMPONENT,
            "status": "running",
            "action": "build",
            "jobs": 2,
            "manifest_branch": "emu-main-dev",
            "log_file": str(root / "build.log"),
            "source_root": str(root / "source"),
            "engine_root": str(root),
            "recorded_at_utc": utc_now(),
        }
        (root / "build.log").write_text("synthetic\n", encoding="utf-8")
        mismatch = dict(status)
        mismatch["log_file"] = str(root / "other.log")
        try:
            verify_status_identity(
                mismatch,
                root / "status.json",
                status_identity(status),
                canonical(root / "build.log"),
                canonical(root / "source"),
                canonical(root),
            )
        except BringupError:
            checks.append("host-job-mismatch")
        else:
            fail("self-test host-job-mismatch did not fail")

        existing_receipt = root / "receipt.json"
        existing_receipt.write_text("existing\n", encoding="utf-8")
        try:
            require_absent(existing_receipt, "receipt")
        except BringupError:
            checks.append("preexisting-receipt")
        else:
            fail("self-test preexisting-receipt did not fail")

        stale = root / "stale-report.json"
        stale.write_text(json.dumps({"status": "passed"}), encoding="utf-8")
        try:
            validate_smoke_report(stale, root / "receipt.json", {}, time.time_ns())
        except BringupError:
            checks.append("stale-report")
        else:
            fail("self-test stale-report did not fail")

        create_only = root / "acceptance.json"
        create_only.write_text("existing\n", encoding="utf-8")
        try:
            atomic_create_json(create_only, {"status": "would-overwrite"})
        except BringupError:
            checks.append("preexisting-acceptance")
        else:
            fail("self-test preexisting-acceptance did not fail")

        flat_acceptance_path = root / "android-engine-acceptance.json"
        flat_acceptance = make_flat_acceptance(
            {"schema": SMOKE_SCHEMA, "status": "passed"},
            "synthetic-run",
        )
        atomic_create_json(flat_acceptance_path, flat_acceptance)
        published_flat_acceptance = load_json(flat_acceptance_path, "synthetic acceptance")
        if (
            published_flat_acceptance.get("schema") != SMOKE_SCHEMA
            or published_flat_acceptance.get("status") != "passed"
            or published_flat_acceptance.get("bringup_run_id") != "synthetic-run"
            or published_flat_acceptance.get("schema") == BRINGUP_RESULT_SCHEMA
        ):
            fail(f"self-test flat acceptance schema was invalid: {published_flat_acceptance!r}")
        checks.append("flat-acceptance-schema")

        skip_report = root / "skip-report.json"
        skip_report.write_text(json.dumps({"schema": SMOKE_SCHEMA, "status": "skipped"}), encoding="utf-8")
        try:
            validate_smoke_report(skip_report, root / "receipt.json", {}, 0)
        except BringupError:
            checks.append("skipped-report")
        else:
            fail("self-test skipped-report did not fail")

        cleanup_run = root / "bringup"
        cleanup_run.mkdir()
        cleanup_missing = cleanup_owned_guest_after_smoke(
            cleanup_binary=root / "missing-runtime",
            cleanup_binary_sha256="0" * 64,
            smoke_report_path=root / "missing-smoke.json",
            run_dir=cleanup_run,
            timeout_seconds=1,
        )
        if cleanup_missing.get("status") != "no_report":
            fail(f"self-test missing cleanup report had unexpected status: {cleanup_missing!r}")
        checks.append("cleanup-no-report")

        starting_report = cleanup_run / "starting-smoke.json"
        starting_report.write_text(json.dumps({"schema": SMOKE_SCHEMA, "status": "starting"}), encoding="utf-8")
        sealed_cleanup = cleanup_run / "MeoMeoRuntime-cleanup"
        sealed_cleanup.write_bytes(b"synthetic-cleanup-binary")
        os.chmod(sealed_cleanup, 0o700)
        cleanup_hash_mismatch = cleanup_owned_guest_after_smoke(
            cleanup_binary=sealed_cleanup,
            cleanup_binary_sha256="0" * 64,
            smoke_report_path=starting_report,
            run_dir=cleanup_run,
            timeout_seconds=1,
        )
        if cleanup_hash_mismatch.get("status") != "cleanup_executable_changed":
            fail(f"self-test cleanup hash mismatch had unexpected status: {cleanup_hash_mismatch!r}")
        checks.append("cleanup-sealed-hash")

        cleanup_starting = cleanup_owned_guest_after_smoke(
            cleanup_binary=root / "missing-runtime",
            cleanup_binary_sha256="0" * 64,
            smoke_report_path=starting_report,
            run_dir=cleanup_run,
            timeout_seconds=1,
        )
        if cleanup_starting.get("status") != "cleanup_unavailable":
            fail(f"self-test starting cleanup report had unexpected status: {cleanup_starting!r}")
        checks.append("cleanup-starting-report")
    expected = [
        "sigterm-interruption",
        "owned-timeout",
        "workspace-change",
        "host-job-mismatch",
        "preexisting-receipt",
        "stale-report",
        "preexisting-acceptance",
        "flat-acceptance-schema",
        "skipped-report",
        "cleanup-no-report",
        "cleanup-sealed-hash",
        "cleanup-starting-report",
    ]
    if checks != expected:
        fail(f"self-test checks were incomplete: {checks!r}")
    print(json.dumps({"status": "self-test-passed", "scope": "Synthetic gates only; no real boot claimed.", "checks": checks}, indent=2))
    return 0


def run_pipeline(args: argparse.Namespace, repo_root: Path, engine_root: Path, status_path: Path, build_log: Path, report_path: Path) -> int:
    require_directory(repo_root, "repository root")
    require_directory(engine_root, "Android engine root")
    status = load_json(status_path, "host build status")
    identity, captured_time = verify_initial_host_job(status, status_path, build_log, engine_root)
    workspace = workspace_fingerprint(repo_root)
    cleanup_source = resolve_runtime_cli(args.runtime_cli, repo_root)
    cleanup_source_sha256 = sha256_file(cleanup_source)
    swift_build_dir = resolve_swift_build_dir(args.swift_build_dir, create=True)

    provenance_path = canonical(engine_root / "provenance" / "build-provenance.json")
    receipt_path = canonical(engine_root / "provenance" / "android-engine-receipt.json")
    acceptance_path = canonical(engine_root / "provenance" / "android-engine-acceptance.json")
    require_absent(receipt_path, "receipt")
    require_absent(acceptance_path, "acceptance")

    bringup_root = canonical(engine_root / "provenance" / "bringup")
    run_id = str(uuid.uuid4())
    run_dir = bringup_root / run_id
    lock = ExclusiveBringupLock(bringup_root)
    with lock:
        run_dir.mkdir(mode=0o700, parents=True, exist_ok=False)
        os.chmod(run_dir, 0o700)
        sealed_cleanup_binary = run_dir / "MeoMeoRuntime-cleanup"
        atomic_copy(
            cleanup_source,
            sealed_cleanup_binary,
            mode=0o700,
            source_label="known smoke cleanup executable",
            destination_label="sealed smoke cleanup executable",
        )
        sealed_cleanup_sha256 = sha256_file(sealed_cleanup_binary)
        if sealed_cleanup_sha256.lower() != cleanup_source_sha256.lower():
            fail("sealed smoke cleanup executable hash does not match the launch-time source hash")
        if not os.access(sealed_cleanup_binary, os.X_OK):
            fail(f"sealed smoke cleanup executable is not executable: {sealed_cleanup_binary}")
        coordinator = Coordinator(
            report_path,
            run_id=run_id,
            repo_root=repo_root,
            engine_root=engine_root,
            run_dir=run_dir,
            build_log=canonical(build_log),
            workspace=workspace,
            captured_identity=identity,
            captured_time=captured_time,
            cleanup_executable=sealed_cleanup_binary,
            cleanup_executable_sha256=sealed_cleanup_sha256,
            cleanup_source=cleanup_source,
            cleanup_source_sha256=cleanup_source_sha256,
            swift_build_dir=swift_build_dir,
        )
        coordinator.data["lock_path"] = str(lock.lock_path)
        coordinator.write()
        smoke_report_path: Path | None = None
        smoke_command_started = False
        acceptance_created = False
        try:
            coordinator.update("waiting_for_host_build", wait_budget_seconds=args.wait_hours * 3600.0)
            host_status, _ = wait_for_host_build(
                status_path=status_path,
                build_log=canonical(build_log),
                engine_root=engine_root,
                repo_root=repo_root,
                expected_identity=identity,
                captured_time=captured_time,
                workspace=workspace,
                coordinator=coordinator,
                max_wait_seconds=args.wait_hours * 3600.0,
                poll_seconds=args.poll_seconds,
            )
            assert_workspace_unchanged(repo_root, workspace)
            require_absent(receipt_path, "receipt")
            require_absent(acceptance_path, "acceptance")

            coordinator.update("preparing_receipt", build_status=host_status)
            prepare_log = run_dir / "prepare-android-engine.log"
            host_destination = canonical(engine_root / "host" / run_id)
            require_absent(host_destination, "host extraction destination")
            run_owned_command(
                [
                    "/usr/bin/python3",
                    str(repo_root / "Scripts" / "prepare-android-engine.py"),
                    "--build-provenance",
                    str(provenance_path),
                    "--destination",
                    str(host_destination),
                    "--output",
                    str(receipt_path),
                ],
                cwd=repo_root,
                env=os.environ.copy(),
                timeout_seconds=args.prepare_timeout_seconds,
                log_path=prepare_log,
                guard=lambda: assert_workspace_unchanged(repo_root, workspace),
            )
            assert_workspace_unchanged(repo_root, workspace)
            receipt = load_receipt_for_verification(receipt_path)

            smoke_report_path = run_dir / "smoke.json"
            if os.path.lexists(smoke_report_path):
                fail(f"fresh smoke report path already exists: {smoke_report_path}")
            coordinator.update(
                "running_swift_smoke",
                receipt_path=str(receipt_path),
                smoke_report_path=str(smoke_report_path),
                prepare_log=str(prepare_log),
                swift_build_dir=str(swift_build_dir) if swift_build_dir is not None else None,
            )
            smoke_started_ns = time.time_ns()
            smoke_command_started = True
            smoke_env = os.environ.copy()
            smoke_env.update(
                {
                    "MEOMEOPLAYER_RUN_ANDROID_ENGINE_SMOKE": "1",
                    "MEOMEOPLAYER_ANDROID_ENGINE_RECEIPT_PATH": str(receipt_path),
                    "MEOMEOPLAYER_ANDROID_ENGINE_SMOKE_REPORT_PATH": str(smoke_report_path),
                }
            )
            swift_log = run_dir / "swift-android-engine-smoke.log"
            swift_smoke_command = [
                "/usr/bin/xcrun",
                "swift",
                "test",
                "--build-system",
                "native",
                "--jobs",
                "2",
                "--filter",
                "AndroidEngineSmokeTests",
            ]
            if swift_build_dir is not None:
                swift_smoke_command.extend(["--scratch-path", str(swift_build_dir)])
            run_owned_command(
                swift_smoke_command,
                cwd=repo_root,
                env=smoke_env,
                timeout_seconds=args.smoke_timeout_seconds,
                log_path=swift_log,
                guard=lambda: assert_workspace_unchanged(repo_root, workspace),
            )
            assert_workspace_unchanged(repo_root, workspace)
            smoke = validate_smoke_report(smoke_report_path, receipt_path, receipt, smoke_started_ns)

            coordinator.update("verifying_shared_swift_gate", smoke_report_path=str(smoke_report_path), swift_log=str(swift_log))
            gate_binary = cleanup_source
            require_regular(gate_binary, "shared Swift android-verify executable")
            if not os.access(gate_binary, os.X_OK):
                fail(f"shared Swift android-verify executable is not executable: {gate_binary}")
            gate_log = run_dir / "android-verify.log"
            run_owned_command(
                [str(gate_binary), "android-verify", str(receipt_path), str(smoke_report_path)],
                cwd=repo_root,
                env=os.environ.copy(),
                timeout_seconds=args.gate_timeout_seconds,
                log_path=gate_log,
                guard=lambda: assert_workspace_unchanged(repo_root, workspace),
            )
            assert_workspace_unchanged(repo_root, workspace)

            coordinator.update("publishing_acceptance", gate_log=str(gate_log))
            bringup_result = make_bringup_result(
                run_id=run_id,
                host_status=host_status,
                provenance_path=provenance_path,
                provenance_sha256=sha256_file(provenance_path),
                receipt_path=receipt_path,
                receipt=receipt,
                smoke_path=smoke_report_path,
                smoke=smoke,
                gate_log=gate_log,
                repo_root=repo_root,
                run_dir=run_dir,
            )
            bringup_result_path = run_dir / "bringup-result.json"
            atomic_replace_json(bringup_result_path, bringup_result, mode=0o600)
            review_report = repo_root / "output" / "native" / "android-engine-smoke.json"
            atomic_copy(smoke_report_path, review_report, mode=0o600)
            acceptance = make_flat_acceptance(smoke, run_id)
            atomic_create_json(acceptance_path, acceptance, mode=0o600)
            acceptance_created = True
            metadata_warning: str | None = None
            try:
                metadata = update_post_acceptance_metadata(repo_root)
            except Exception as exc:
                metadata = {"status": "warning"}
                metadata_warning = redact_output(str(exc))
            coordinator.update(
                "passed",
                status="passed",
                receipt_path=str(receipt_path),
                acceptance_path=str(acceptance_path),
                smoke_report_path=str(smoke_report_path),
                review_report_path=str(review_report),
                shared_gate_log=str(gate_log),
                bringup_result_path=str(bringup_result_path),
                false_claims=True,
                metadata_update=metadata,
                **({"metadata_warning": metadata_warning} if metadata_warning is not None else {}),
            )
            print(json.dumps({"status": "passed", "run_id": run_id, "acceptance": str(acceptance_path), "smoke_report": str(smoke_report_path)}, indent=2))
            return 0
        except (Exception, KeyboardInterrupt) as exc:
            message = redact_output(str(exc) or "interrupted by user")
            cleanup_result: dict[str, Any] | None = None
            if smoke_command_started and not acceptance_created and smoke_report_path is not None:
                try:
                    cleanup_result = cleanup_owned_guest_after_smoke(
                        cleanup_binary=sealed_cleanup_binary,
                        cleanup_binary_sha256=sealed_cleanup_sha256,
                        smoke_report_path=smoke_report_path,
                        run_dir=run_dir,
                        timeout_seconds=args.gate_timeout_seconds,
                    )
                except BaseException as cleanup_error:
                    cleanup_result = {
                        "attempted": False,
                        "status": "cleanup_failed",
                        "detail": redact_output(str(cleanup_error) or "cleanup interrupted"),
                        "smoke_report_path": str(smoke_report_path),
                    }
                coordinator.update(
                    "cleanup_after_smoke_failure",
                    status="failed",
                    failure=message,
                    cleanup=cleanup_result,
                )
            coordinator.update("failed", status="failed", failure=message, **({"cleanup": cleanup_result} if cleanup_result is not None else {}))
            print(f"finish-android-engine-bringup: {message}", file=sys.stderr)
            return 2


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    if args.self_test:
        if args.build_log is not None or args.dry_run:
            fail("--self-test cannot be combined with --build-log or --dry-run")
        return run_self_tests()
    validate_numeric_args(args)
    if args.build_log is None:
        fail("--build-log is required unless --self-test is used")
    repo_root = canonical(Path(__file__).resolve().parent.parent)
    engine_root = canonical(args.engine_root)
    status_path = canonical(args.status_path or engine_root / "status.json")
    build_log = canonical(args.build_log)
    report_path = canonical(args.coordinator_report or default_coordinator_path(repo_root))
    if args.dry_run:
        return run_dry_run(args, repo_root, engine_root, status_path, build_log)
    previous_sigterm = install_sigterm_handler()
    try:
        return run_pipeline(args, repo_root, engine_root, status_path, build_log, report_path)
    finally:
        signal.signal(signal.SIGTERM, previous_sigterm)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BringupError as exc:
        print(f"finish-android-engine-bringup: {redact_output(str(exc))}", file=sys.stderr)
        raise SystemExit(2)
