#!/usr/bin/env python3
"""Diagnose the real Android Emulator gRPC-to-frame path.

This is an attach/launch diagnostic for one explicitly selected Orbit AVD. It
never searches the default Android user directory, never uses ADB port 5037,
and never prints or stores the gRPC credential. The report distinguishes:

* ADB/device boot state;
* direct gRPC authentication and getScreenshot;
* direct gRPC streamScreenshot;
* the actual RuntimeBridge framed stdout protocol.

The default invocation is intentionally attach-only. A launch is permitted
only when ``--launch`` is supplied and no emulator with the exact selected
ports/AVD is already present. Only a process launched by this script is
stopped automatically. An attached process is left alone unless
``--stop-attached`` is explicitly supplied.
"""

from __future__ import annotations

import argparse
import base64
import configparser
import json
import os
import pathlib
import queue
import re
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any, Iterable


ROOT = pathlib.Path(__file__).resolve().parents[1]
RUNTIME_BRIDGE = ROOT / "RuntimeBridge" / "runtime_bridge.py"
DEFAULT_EMULATOR = pathlib.Path.home() / "Library/Android/sdk/emulator/emulator"
DEFAULT_ADB = pathlib.Path.home() / "Library/Android/sdk/platform-tools/adb"
DEFAULT_PYTHON_CANDIDATES = (
    ROOT / "RuntimeBridge/.runtime-venv/bin/python",
    pathlib.Path("/opt/homebrew/bin/python3"),
    pathlib.Path(sys.executable),
)
MAX_HEADER = 1 * 1024 * 1024
MAX_PAYLOAD = 256 * 1024 * 1024
MAX_DIMENSION = 8192
TOKEN_PATTERN = re.compile(r"[A-Za-z0-9_+=/.-]{12,}")


def now() -> float:
    return time.monotonic()


def scrub(text: str, token: str | None = None) -> str:
    """Remove credentials and common bearer/basic values from diagnostics."""

    value = str(text)
    if token:
        value = value.replace(token, "<redacted>")
    value = re.sub(r"(?i)(authorization\s*[:=]\s*(?:bearer|basic)\s+)[^\s,;]+", r"\1<redacted>", value)
    value = re.sub(r"(?i)(grpc\.token\s*[=:]\s*)[^\s\r\n]+", r"\1<redacted>", value)
    return value[:1000]


def scrub_report(value: Any, token: str | None) -> Any:
    """Recursively redact credentials before the JSON file is written."""

    if isinstance(value, dict):
        return {key: scrub_report(item, token) for key, item in value.items()}
    if isinstance(value, list):
        return [scrub_report(item, token) for item in value]
    if isinstance(value, str):
        return scrub(value, token)
    return value


def run_command(
    command: list[str],
    *,
    env: dict[str, str],
    timeout: float = 10.0,
    input_text: str | None = None,
) -> dict[str, Any]:
    started = now()
    try:
        completed = subprocess.run(
            command,
            input=input_text,
            text=True,
            capture_output=True,
            env=env,
            timeout=timeout,
            check=False,
        )
        return {
            "command": command,
            "returncode": completed.returncode,
            "stdout": completed.stdout[-4000:],
            "stderr": completed.stderr[-4000:],
            "duration_ms": round((now() - started) * 1000),
        }
    except subprocess.TimeoutExpired as error:
        return {
            "command": command,
            "returncode": None,
            "stdout": scrub(error.stdout or ""),
            "stderr": scrub(error.stderr or ""),
            "timeout": True,
            "duration_ms": round((now() - started) * 1000),
        }
    except OSError as error:
        return {
            "command": command,
            "returncode": None,
            "stdout": "",
            "stderr": scrub(f"{type(error).__name__}: {error}"),
            "duration_ms": round((now() - started) * 1000),
        }


def parse_properties(path: pathlib.Path) -> tuple[dict[str, str], str | None]:
    """Read a discovery INI without returning the token in the report."""

    values: dict[str, str] = {}
    token: str | None = None
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith(("#", ";")):
            continue
        key, sep, value = line.partition("=")
        if not sep:
            continue
        key = key.strip().lower()
        value = value.strip()
        if key in {"grpc.token", "token", "authorization"}:
            token = value
            values["token_present"] = "true"
            values["token_length"] = str(len(value))
            values["token_prefix"] = value.split(" ", 1)[0] if " " in value else "raw"
        elif key in {"grpc.port", "port.serial", "port.adb", "avd.id", "avd.name", "avd.dir", "emulator.version"}:
            values[key] = value
    return values, token


def choose_discovery(directory: pathlib.Path, grpc_port: int, expected_pid: int | None = None) -> tuple[pathlib.Path, dict[str, str], str]:
    if not directory.is_dir():
        raise RuntimeError(f"gRPC discovery directory is missing: {directory}")
    candidates = sorted(directory.glob("pid_*.ini"))
    if expected_pid is not None:
        # A stale pid file for the same gRPC port is unsafe: it can carry a
        # different token and makes the bridge report UNAUTHENTICATED while
        # the new emulator is still starting. Once a PID is known, accept only
        # that exact file.
        candidates = [p for p in candidates if p.name == f"pid_{expected_pid}.ini"]
    for candidate in candidates:
        try:
            values, token = parse_properties(candidate)
        except (OSError, UnicodeError):
            continue
        if values.get("grpc.port") == str(grpc_port) and token:
            return candidate, values, token
    raise RuntimeError(f"no pid_<PID>.ini with grpc.port={grpc_port} in {directory}")


def read_exact(stream: Any, size: int) -> bytes | None:
    if size < 0 or size > MAX_PAYLOAD + MAX_HEADER:
        raise RuntimeError(f"invalid read size {size}")
    chunks: list[bytes] = []
    remaining = size
    while remaining:
        chunk = stream.read(remaining)
        if not chunk:
            return None
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_bridge_packet(stream: Any) -> dict[str, Any] | None:
    prefix = read_exact(stream, 4)
    if prefix is None:
        return None
    header_length = struct.unpack(">I", prefix)[0]
    if header_length <= 0 or header_length > MAX_HEADER:
        raise RuntimeError(f"invalid bridge header length {header_length}")
    raw_header = read_exact(stream, header_length)
    if raw_header is None:
        raise RuntimeError("bridge stdout ended in header")
    try:
        header = json.loads(raw_header.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise RuntimeError(f"invalid bridge header: {error}") from error
    if not isinstance(header, dict):
        raise RuntimeError("bridge header is not an object")
    payload_length = int(header.get("payload_length", 0) or 0)
    if payload_length < 0 or payload_length > MAX_PAYLOAD:
        raise RuntimeError(f"invalid bridge payload length {payload_length}")
    payload = read_exact(stream, payload_length)
    if payload is None:
        raise RuntimeError("bridge stdout ended in payload")
    header["_observed_payload_length"] = len(payload)
    if header.get("type") == "frame":
        width = int(header.get("width", 0) or 0)
        height = int(header.get("height", 0) or 0)
        header["_dimension_valid"] = (
            0 < width <= MAX_DIMENSION
            and 0 < height <= MAX_DIMENSION
            and width * height * 4 == len(payload)
        )
    return header


def ps_emulator_process(avd_name: str, grpc_port: int, console_port: int) -> tuple[int, str] | None:
    result = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=False)
    for line in result.stdout.splitlines():
        match = re.match(r"\s*(\d+)\s+(.*)$", line)
        if not match:
            continue
        pid, command = int(match.group(1)), match.group(2)
        if (
            "qemu-system" in command
            and f"-avd {avd_name}" in command
            and f"-grpc {grpc_port}" in command
            and f"-port {console_port}" in command
        ):
            return pid, command
    return None


def wait_for_tcp(port: int, timeout: float) -> bool:
    import socket

    deadline = now() + max(0.0, timeout)
    while now() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                return True
        except OSError:
            time.sleep(0.2)
    return False


def import_grpc_modules() -> tuple[Any, Any, Any]:
    import grpc  # type: ignore

    generated = ROOT / "RuntimeBridge" / "generated"
    sys.path.insert(0, str(generated))
    import emulator_controller_pb2 as pb2  # type: ignore
    import emulator_controller_pb2_grpc as pb2_grpc  # type: ignore
    from google.protobuf import empty_pb2  # type: ignore

    return grpc, pb2, pb2_grpc, empty_pb2


def ensure_grpc_runtime() -> None:
    """Re-exec under the bundled venv when invoked as ``./script.py``.

    The source checkout's shebang commonly resolves to the host Python, while
    grpcio is intentionally installed only in RuntimeBridge/.runtime-venv.
    Re-exec is kept here instead of mutating a global Python installation.
    """

    try:
        import grpc  # type: ignore  # noqa: F401

        return
    except ImportError:
        pass
    candidate = choose_python()
    try:
        # A venv's ``bin/python`` normally resolves to the same framework
        # binary as the host interpreter, so comparing executable paths alone
        # would miss the venv's site-packages. Compare the active prefix too.
        candidate_prefix = candidate.parent.parent.resolve()
        active_prefix = pathlib.Path(sys.prefix).resolve()
        same_interpreter = candidate_prefix == active_prefix
    except OSError:
        same_interpreter = False
    if same_interpreter:
        raise RuntimeError("grpcio is missing from the selected RuntimeBridge Python")
    os.execv(str(candidate), [str(candidate), str(pathlib.Path(__file__).resolve()), *sys.argv[1:]])


def rpc_error(error: BaseException, token: str | None = None) -> dict[str, Any]:
    code_fn = getattr(error, "code", None)
    details_fn = getattr(error, "details", None)
    code = code_fn() if callable(code_fn) else None
    details = details_fn() if callable(details_fn) else str(error)
    return {"code": str(code), "details": scrub(str(details), token)}


def status_summary(status: Any) -> dict[str, Any]:
    # EmulatorStatus is deliberately summarized; status does not carry the
    # gRPC credential, and this keeps the report stable across SDK revisions.
    output: dict[str, Any] = {}
    for name in ("booted", "isBooted", "version", "androidVersion", "display", "hardware", "apiLevel"):
        if hasattr(status, name):
            value = getattr(status, name)
            if not callable(value):
                try:
                    output[name] = str(value) if not isinstance(value, (bool, int, float, str)) else value
                except Exception:
                    output[name] = "<unserializable>"
    try:
        output["set_fields"] = [field.name for field, _ in status.ListFields()]
    except Exception:
        pass
    return output


def png_dimensions(data: bytes) -> tuple[int, int] | None:
    if len(data) >= 24 and data[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", data[16:24])
    return None


def direct_grpc(
    *,
    grpc_port: int,
    token: str,
    token_scheme_hint: str,
    output_dir: pathlib.Path,
    timeout: float,
    boot_timeout: float | None = None,
) -> dict[str, Any]:
    grpc, pb2, pb2_grpc, empty_pb2 = import_grpc_modules()
    channel = grpc.insecure_channel(f"127.0.0.1:{grpc_port}")
    stub = pb2_grpc.EmulatorControllerStub(channel)
    schemes: list[str] = []
    # Try the discovery-indicated scheme first, then the compatibility scheme.
    for scheme in (token_scheme_hint.title(), "Bearer", "Basic"):
        if scheme not in schemes:
            schemes.append(scheme)
    report: dict[str, Any] = {"target": f"127.0.0.1:{grpc_port}", "auth_attempts": []}
    selected: tuple[str, Any] | None = None
    for scheme in schemes:
        metadata = (("authorization", f"{scheme} {token}"),)
        attempt: dict[str, Any] = {"scheme": scheme}
        try:
            status = stub.getStatus(empty_pb2.Empty(), metadata=metadata, timeout=timeout)
            attempt["get_status"] = "ok"
            attempt["status"] = status_summary(status)
            selected = (scheme, status)
            report["auth_attempts"].append(attempt)
            break
        except grpc.RpcError as error:
            attempt["get_status"] = "error"
            attempt["error"] = rpc_error(error, token)
            report["auth_attempts"].append(attempt)
    if selected is None:
        channel.close()
        report["selected_scheme"] = None
        return report

    selected_scheme = selected[0]
    metadata = (("authorization", f"{selected_scheme} {token}"),)
    report["selected_scheme"] = selected_scheme
    # The gRPC server advertises before Android has produced a visible frame
    # on a cold boot. Wait on the same authenticated status RPC so an empty
    # screenshot is not confused with a broken frame transport.
    boot_deadline = now() + max(0.0, boot_timeout if boot_timeout is not None else timeout)
    boot_wait_attempts = 0
    while hasattr(selected[1], "booted") and not bool(getattr(selected[1], "booted")) and now() < boot_deadline:
        time.sleep(0.5)
        boot_wait_attempts += 1
        try:
            selected = (selected_scheme, stub.getStatus(empty_pb2.Empty(), metadata=metadata, timeout=min(2.0, max(0.5, timeout))))
        except grpc.RpcError:
            continue
    report["boot_wait"] = {
        "attempts": boot_wait_attempts,
        "booted": bool(getattr(selected[1], "booted", False)),
        "timed_out": not bool(getattr(selected[1], "booted", False)),
    }
    png_path = output_dir / "display-diagnostic-screenshot.png"
    request_png = pb2.ImageFormat(format=pb2.ImageFormat.PNG, width=0, height=0, display=0)
    try:
        image = stub.getScreenshot(request_png, metadata=metadata, timeout=timeout)
        data = bytes(image.image)
        if data:
            png_path.write_bytes(data)
        report["get_screenshot"] = {
            "ok": True,
            "payload_bytes": len(data),
            "format": str(getattr(image.format, "format", "")),
            "width": int(getattr(image.format, "width", 0) or getattr(image, "width", 0)),
            "height": int(getattr(image.format, "height", 0) or getattr(image, "height", 0)),
            "png_dimensions": png_dimensions(data),
            "path": str(png_path) if data else None,
            "seq": int(getattr(image, "seq", 0)),
        }
    except grpc.RpcError as error:
        report["get_screenshot"] = {"ok": False, "error": rpc_error(error, token)}

    # Pull one actual stream item on a worker so an inactive display or an
    # indefinitely waiting RPC cannot block the diagnostic process.
    stream_result: queue.Queue[tuple[str, Any]] = queue.Queue(maxsize=1)
    request_rgba = pb2.ImageFormat(format=pb2.ImageFormat.RGBA8888, width=0, height=0, display=0)

    def stream_worker() -> None:
        call: Any = None
        try:
            call = stub.streamScreenshot(request_rgba, metadata=metadata)
            for image in call:
                try:
                    stream_result.put_nowait(("image", image))
                except queue.Full:
                    pass
                return
            stream_result.put_nowait(("ended", None))
        except BaseException as error:  # worker reports; main thread owns cleanup
            try:
                stream_result.put_nowait(("error", error))
            except queue.Full:
                pass
        finally:
            if call is not None:
                try:
                    call.cancel()
                except Exception:
                    pass

    worker = threading.Thread(target=stream_worker, name="display-diagnostic-grpc-stream", daemon=True)
    worker.start()
    try:
        kind, value = stream_result.get(timeout=timeout)
    except queue.Empty:
        kind, value = "timeout", None
    stream_info: dict[str, Any] = {"result": kind, "channel_receive_limit": "grpc-default"}
    if kind == "image":
        image = value
        data = bytes(image.image)
        width = int(getattr(image.format, "width", 0) or getattr(image, "width", 0))
        height = int(getattr(image.format, "height", 0) or getattr(image, "height", 0))
        stream_info.update(
            {
                "payload_bytes": len(data),
                "width": width,
                "height": height,
                "seq": int(getattr(image, "seq", 0)),
                "timestamp_us": int(getattr(image, "timestampUs", 0)),
                "dimension_valid": 0 < width <= MAX_DIMENSION and 0 < height <= MAX_DIMENSION and len(data) == width * height * 4,
            }
        )
    elif kind == "error":
        stream_info["error"] = rpc_error(value, token)
    report["stream_screenshot"] = stream_info

    # A 1080x2340 RGBA frame is 10,108,800 bytes. grpcio's default receive
    # limit is 4 MiB, so a successful getScreenshot(PNG) does not prove the
    # streaming path can carry a native frame. Retry once with the explicit
    # production-sized limit to separate transport sizing from emulator
    # display inactivity. This does not modify RuntimeBridge itself.
    large_channel = grpc.insecure_channel(
        f"127.0.0.1:{grpc_port}",
        options=[
            ("grpc.max_receive_message_length", MAX_PAYLOAD),
            ("grpc.max_send_message_length", MAX_PAYLOAD),
        ],
    )
    large_stub = pb2_grpc.EmulatorControllerStub(large_channel)
    large_stream: queue.Queue[tuple[str, Any]] = queue.Queue(maxsize=1)

    def large_stream_worker() -> None:
        call: Any = None
        try:
            call = large_stub.streamScreenshot(request_rgba, metadata=metadata)
            for image in call:
                try:
                    large_stream.put_nowait(("image", image))
                except queue.Full:
                    pass
                return
            large_stream.put_nowait(("ended", None))
        except BaseException as error:
            try:
                large_stream.put_nowait(("error", error))
            except queue.Full:
                pass
        finally:
            if call is not None:
                try:
                    call.cancel()
                except Exception:
                    pass

    large_thread = threading.Thread(target=large_stream_worker, name="display-diagnostic-large-stream", daemon=True)
    large_thread.start()
    try:
        large_kind, large_value = large_stream.get(timeout=timeout)
    except queue.Empty:
        large_kind, large_value = "timeout", None
    large_info: dict[str, Any] = {"result": large_kind, "channel_receive_limit": MAX_PAYLOAD}
    if large_kind == "image":
        image = large_value
        data = bytes(image.image)
        width = int(getattr(image.format, "width", 0) or getattr(image, "width", 0))
        height = int(getattr(image.format, "height", 0) or getattr(image, "height", 0))
        large_info.update(
            {
                "payload_bytes": len(data),
                "width": width,
                "height": height,
                "seq": int(getattr(image, "seq", 0)),
                "timestamp_us": int(getattr(image, "timestampUs", 0)),
                "dimension_valid": 0 < width <= MAX_DIMENSION and 0 < height <= MAX_DIMENSION and len(data) == width * height * 4,
            }
        )
    elif large_kind == "error":
        large_info["error"] = rpc_error(large_value, token)
    report["stream_screenshot_large_limit"] = large_info
    large_channel.close()
    channel.close()
    return report


def bridge_subprocess(
    *,
    python: pathlib.Path,
    grpc_port: int,
    token_file: pathlib.Path,
    env: dict[str, str],
    log_path: pathlib.Path,
    token: str | None,
    timeout: float,
) -> dict[str, Any]:
    command = [
        str(python),
        str(RUNTIME_BRIDGE),
        "--grpc-port",
        str(grpc_port),
        "--session",
        "display-diagnostic",
        "--token-file",
        str(token_file),
        "--connect-timeout",
        str(max(1.0, timeout)),
    ]
    started = now()
    with log_path.open("wb") as log:
        process = subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=log,
            env=env,
            cwd=str(ROOT),
        )
        assert process.stdout is not None
        packet_queue: queue.Queue[tuple[str, Any]] = queue.Queue(maxsize=64)

        def reader() -> None:
            try:
                while True:
                    packet = read_bridge_packet(process.stdout)
                    if packet is None:
                        packet_queue.put(("eof", None))
                        return
                    try:
                        packet_queue.put_nowait(("packet", packet))
                    except queue.Full:
                        # Diagnostics retain the first statuses and frames;
                        # the production bridge coalesces frames on its UI side.
                        pass
            except BaseException as error:
                try:
                    packet_queue.put_nowait(("reader_error", scrub(str(error))))
                except queue.Full:
                    pass

        thread = threading.Thread(target=reader, name="display-diagnostic-bridge-reader", daemon=True)
        thread.start()
        events: list[dict[str, Any]] = []
        first_frame: dict[str, Any] | None = None
        deadline = now() + max(1.0, timeout)
        reader_error: str | None = None
        while now() < deadline and first_frame is None:
            try:
                kind, value = packet_queue.get(timeout=min(0.5, max(0.05, deadline - now())))
            except queue.Empty:
                if process.poll() is not None:
                    break
                continue
            if kind == "packet":
                packet = dict(value)
                if len(events) < 24:
                    events.append({k: v for k, v in packet.items() if not k.startswith("_")})
                if packet.get("type") == "frame":
                    first_frame = {k: v for k, v in packet.items() if not k.startswith("_")}
                    first_frame["dimension_valid"] = bool(packet.get("_dimension_valid"))
            elif kind == "reader_error":
                reader_error = str(value)
                break
            elif kind == "eof":
                break
        if process.stdin is not None:
            try:
                process.stdin.write(b'{"type":"stop","session":"display-diagnostic"}\n')
                process.stdin.flush()
                process.stdin.close()
            except (BrokenPipeError, OSError):
                pass
        try:
            returncode = process.wait(timeout=3.0)
        except subprocess.TimeoutExpired:
            process.terminate()
            try:
                returncode = process.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                process.kill()
                returncode = process.wait(timeout=2.0)
        thread.join(timeout=0.5)
    log_text = ""
    try:
        log_text = scrub(log_path.read_text(encoding="utf-8", errors="replace"), token)
    except OSError:
        pass
    return {
        "command": command,
        "returncode": returncode,
        "duration_ms": round((now() - started) * 1000),
        "events": events,
        "first_frame": first_frame,
        "reader_error": reader_error,
        "stderr_tail": log_text,
        "log": str(log_path),
    }


def choose_python() -> pathlib.Path:
    for candidate in DEFAULT_PYTHON_CANDIDATES:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    raise RuntimeError("no RuntimeBridge Python interpreter found")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--instance-id", required=True)
    parser.add_argument("--avd-name", required=True)
    parser.add_argument("--avd-home", type=pathlib.Path, required=True)
    parser.add_argument("--user-home", type=pathlib.Path, required=True)
    parser.add_argument("--runtime-dir", type=pathlib.Path, required=True)
    parser.add_argument("--discovery-dir", type=pathlib.Path, default=pathlib.Path.home() / "Library/Caches/TemporaryItems/avd/running")
    parser.add_argument("--emulator", type=pathlib.Path, default=DEFAULT_EMULATOR)
    parser.add_argument("--adb", type=pathlib.Path, default=DEFAULT_ADB)
    parser.add_argument("--console-port", type=int, default=5554)
    parser.add_argument("--grpc-port", type=int, default=8554)
    parser.add_argument("--adb-port", type=int, default=5038)
    parser.add_argument("--output-dir", type=pathlib.Path, default=ROOT / "output")
    parser.add_argument("--timeout", type=float, default=15.0)
    parser.add_argument("--launch", action="store_true", help="launch the exact AVD if it is not already running")
    parser.add_argument("--stop-attached", action="store_true", help="stop an already running exact AVD after diagnostics")
    args = parser.parse_args(argv)

    # Keep the script convenient to run directly while keeping grpcio local to
    # the RuntimeBridge virtual environment.
    ensure_grpc_runtime()

    if args.adb_port == 5037:
        raise SystemExit("refusing default ADB port 5037; use the private 5038 port")
    args.output_dir.mkdir(parents=True, exist_ok=True)
    report_path = args.output_dir / "display-diagnostic.json"
    log_path = args.output_dir / "display-diagnostic.log"
    emulator_log_path = args.output_dir / "display-diagnostic-emulator.log"
    report: dict[str, Any] = {
        "schema": "orbit-display-diagnostic-v1",
        "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "instance_id": args.instance_id,
        "avd_name": args.avd_name,
        "avd_home": str(args.avd_home),
        "user_home": str(args.user_home),
        "runtime_dir": str(args.runtime_dir),
        "discovery_dir": str(args.discovery_dir),
        "ports": {"adb_server": args.adb_port, "console": args.console_port, "grpc": args.grpc_port},
        "files": {"bridge_log": str(log_path), "emulator_log": str(emulator_log_path)},
    }
    env = os.environ.copy()
    env.update(
        {
            "ANDROID_AVD_HOME": str(args.avd_home),
            "ANDROID_USER_HOME": str(args.user_home),
            "ANDROID_EMULATOR_HOME": str(args.user_home),
            "ANDROID_ADB_SERVER_PORT": str(args.adb_port),
            "ADB_SERVER_PORT": str(args.adb_port),
        }
    )
    if not args.emulator.is_file():
        report["fatal"] = f"emulator binary missing: {args.emulator}"
        report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        return 2

    process = ps_emulator_process(args.avd_name, args.grpc_port, args.console_port)
    launched_process: subprocess.Popen[bytes] | None = None
    attached_pid: int | None = process[0] if process else None
    adb_server_started_by_script = False
    report["existing_process"] = {"pid": process[0], "command": process[1]} if process else None
    if process is None and args.launch:
        # The emulator's ADB endpoint is consumed by the explicitly selected
        # private server. Starting it here avoids accidentally probing or
        # mutating the user's default 5037 server.
        if pathlib.Path(str(args.adb)).is_file():
            report["adb_server_start"] = run_command(
                [str(args.adb), "-P", str(args.adb_port), "start-server"],
                env=env,
                timeout=8.0,
            )
            adb_server_started_by_script = True
        if args.discovery_dir.exists():
            # A discovery file for a different process/AVD must never be
            # selected implicitly. It is okay to launch only with exact ports.
            try:
                stale = choose_discovery(args.discovery_dir, args.grpc_port)
                report["stale_discovery_before_launch"] = {
                    "file": str(stale[0]),
                    "pid_files_checked": True,
                }
            except RuntimeError:
                pass
        command = [
            str(args.emulator),
            "-avd",
            args.avd_name,
            "-port",
            str(args.console_port),
            "-grpc",
            str(args.grpc_port),
            "-grpc-use-token",
            "-idle-grpc-timeout",
            "300",
            "-no-window",
            "-no-boot-anim",
            "-gpu",
            "host",
            "-timezone",
            "Asia/Ho_Chi_Minh",
        ]
        with emulator_log_path.open("ab") as emulator_log:
            launched_process = subprocess.Popen(command, stdout=emulator_log, stderr=emulator_log, env=env, cwd=str(ROOT))
        report["launch"] = {"command": command, "pid": launched_process.pid}
        deadline = now() + args.timeout
        while now() < deadline:
            process = ps_emulator_process(args.avd_name, args.grpc_port, args.console_port)
            if process:
                attached_pid = process[0]
                break
            time.sleep(0.2)
        if process is None:
            report["fatal"] = "launched emulator did not expose the expected qemu process"
    elif process is None:
        report["fatal"] = "exact selected AVD is not running; rerun with --launch to start only this AVD"

    discovery: tuple[pathlib.Path, dict[str, str], str] | None = None
    if "fatal" not in report:
        discovery_deadline = now() + max(1.0, args.timeout)
        last_discovery_error: RuntimeError | None = None
        while discovery is None and now() < discovery_deadline:
            try:
                discovery = choose_discovery(args.discovery_dir, args.grpc_port, expected_pid=attached_pid)
            except RuntimeError as error:
                last_discovery_error = error
                time.sleep(0.2)
        if discovery is not None:
            report["discovery"] = {
                "file": str(discovery[0]),
                "properties": {k: v for k, v in discovery[1].items() if k not in {"token_length", "token_prefix"}},
                "token_present": True,
                "token_length": int(discovery[1].get("token_length", "0")),
                "token_prefix": discovery[1].get("token_prefix", "raw"),
            }
        else:
            report["discovery_error"] = scrub(str(last_discovery_error or "no discovery file"))
            report["fatal"] = "selected emulator has no matching pid_<PID>.ini discovery credential"

    # Always use the private ADB server. These probes are read-only guest
    # queries; they also make a boot/UID problem visible independently of gRPC.
    adb_env = dict(env)
    adb_env["HOME"] = str(args.user_home)
    adb = str(args.adb)
    report["adb"] = {}
    if pathlib.Path(adb).is_file():
        adb_base = [adb, "-P", str(args.adb_port)]
        serial = f"emulator-{args.console_port}"
        devices_result = run_command(adb_base + ["devices"], env=adb_env, timeout=5.0)
        # ADB registration trails the gRPC server during cold boot. Poll only
        # the private server and exact serial, retaining the last result.
        if args.launch and "\tdevice" not in devices_result.get("stdout", ""):
            adb_deadline = now() + min(30.0, max(1.0, args.timeout))
            while now() < adb_deadline and "\tdevice" not in devices_result.get("stdout", ""):
                time.sleep(0.5)
                devices_result = run_command(adb_base + ["devices"], env=adb_env, timeout=5.0)
        report["adb"]["devices"] = devices_result
        report["adb"]["id"] = run_command(adb_base + ["-s", serial, "shell", "id"], env=adb_env, timeout=5.0)
        report["adb"]["boot_completed"] = run_command(adb_base + ["-s", serial, "shell", "getprop", "sys.boot_completed"], env=adb_env, timeout=5.0)
        report["adb"]["model_props"] = run_command(adb_base + ["-s", serial, "shell", "getprop", "ro.product.model"], env=adb_env, timeout=5.0)
    else:
        report["adb"]["error"] = f"adb binary missing: {adb}"

    if discovery is not None:
        try:
            report["grpc_tcp_ready"] = wait_for_tcp(args.grpc_port, min(10.0, max(1.0, args.timeout)))
            python = choose_python()
            report["python"] = str(python)
            report["direct_grpc"] = direct_grpc(
                grpc_port=args.grpc_port,
                token=discovery[2],
                token_scheme_hint=discovery[1].get("token_prefix", "Bearer"),
                output_dir=args.output_dir,
                timeout=min(5.0, max(1.0, args.timeout)),
                boot_timeout=max(1.0, args.timeout),
            )
            report["runtime_bridge"] = bridge_subprocess(
                python=python,
                grpc_port=args.grpc_port,
                token_file=discovery[0],
                env=env,
                log_path=log_path,
                token=discovery[2],
                timeout=args.timeout,
            )
        except Exception as error:
            report["diagnostic_error"] = scrub(f"{type(error).__name__}: {error}")

    # Do not stop a process owned by another caller by default. If this script
    # launched it, clean it up; --stop-attached is an explicit opt-in for the
    # exact selected qemu process only. The private ADB server is handled the
    # same way, and default 5037 is never touched.
    cleanup: dict[str, Any] = {
        "requested": bool(launched_process or args.stop_attached),
        "performed": False,
        "private_adb_started_by_script": adb_server_started_by_script,
    }
    if launched_process is not None or args.stop_attached:
        serial = f"emulator-{args.console_port}"
        if pathlib.Path(adb).is_file():
            kill_result = run_command([adb, "-P", str(args.adb_port), "-s", serial, "emu", "kill"], env=adb_env, timeout=8.0)
            cleanup["adb_emu_kill"] = kill_result
        if launched_process is not None:
            try:
                launched_process.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                launched_process.terminate()
                try:
                    launched_process.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    launched_process.kill()
                    launched_process.wait(timeout=3.0)
            cleanup["launched_process_returncode"] = launched_process.returncode
        elif attached_pid is not None:
            # emu kill should be sufficient; only signal the exact qemu PID if
            # it remains, never a process selected by a broad name match.
            still = ps_emulator_process(args.avd_name, args.grpc_port, args.console_port)
            if still and still[0] == attached_pid:
                try:
                    os.kill(attached_pid, signal.SIGTERM)
                    cleanup["attached_sigterm_pid"] = attached_pid
                except OSError as error:
                    cleanup["attached_sigterm_error"] = scrub(str(error))
        if adb_server_started_by_script and pathlib.Path(adb).is_file():
            cleanup["adb_server_stop"] = run_command(
                [adb, "-P", str(args.adb_port), "kill-server"],
                env=adb_env,
                timeout=8.0,
            )
        cleanup["performed"] = True
    report["cleanup"] = cleanup
    report["finished_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    report_token = discovery[2] if discovery is not None else None
    report = scrub_report(report, report_token)
    report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps({"report": str(report_path), "fatal": report.get("fatal"), "direct_grpc": report.get("direct_grpc", {}).get("selected_scheme"), "bridge_frame": (report.get("runtime_bridge", {}).get("first_frame") or {}).get("dimension_valid")}, ensure_ascii=False))
    return 1 if report.get("fatal") else 0


if __name__ == "__main__":
    raise SystemExit(main())
