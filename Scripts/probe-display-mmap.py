#!/usr/bin/env python3
"""Read-only ImageTransport.MMAP capability probe for an owned emulator.

The probe reads one MeoMeoPlayer session record, verifies the matching
emulator process and discovery file, then calls getScreenshot and
streamScreenshot with a private file-backed MMAP transport. It never sends
guest input and never prints or stores the gRPC credential.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import mmap
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from typing import Any
from urllib.parse import unquote, urlparse


ROOT = pathlib.Path(__file__).resolve().parents[1]
DEFAULT_SESSION = pathlib.Path(
    os.path.expanduser(
        "~/Library/Application Support/MeoMeoPlayer/Runtime/instances/"
        "9078FD8A-507F-43B3-80A0-74912EF8BD02/runtime/session.json"
    )
)
DEFAULT_OUTPUT = ROOT / "output/native/display-mmap-probe.json"
DEFAULT_TIMEOUT = 20.0
EXTRA_FILE_BYTES = 1024


def file_url_path(value: str) -> pathlib.Path:
    parsed = urlparse(value)
    if parsed.scheme != "file":
        raise RuntimeError(f"session path is not a file URL: {parsed.scheme!r}")
    return pathlib.Path(unquote(parsed.path)).resolve()


def session_values(path: pathlib.Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as handle:
        root = json.load(handle)
    session = root.get("session")
    if not isinstance(session, dict):
        raise RuntimeError("session.json has no nested live session record")
    required = ("processID", "grpcPort", "epoch", "deviceID")
    missing = [key for key in required if session.get(key) in (None, "")]
    if missing:
        raise RuntimeError(f"live session record is missing: {', '.join(missing)}")
    return {
        "process_id": int(session["processID"]),
        "grpc_port": int(session["grpcPort"]),
        "avd_name": str(root["avdName"]),
        "epoch": str(session["epoch"]),
        "device_id": str(session["deviceID"]),
        "runtime_directory": file_url_path(str(root["runtimeDirectory"])),
        "avd_directory": file_url_path(str(root["avdDirectory"])),
    }


def process_command(pid: int) -> str:
    try:
        result = subprocess.run(
            ["ps", "-p", str(pid), "-o", "command="],
            check=True,
            capture_output=True,
            text=True,
            timeout=3,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise RuntimeError(f"could not inspect emulator process {pid}") from error
    command = result.stdout.strip()
    if not command:
        raise RuntimeError(f"emulator process {pid} is not running")
    return command


def parse_discovery(path: pathlib.Path, expected_port: int) -> dict[str, str]:
    values: dict[str, str] = {}
    with path.open(encoding="utf-8") as handle:
        for raw_line in handle:
            key, separator, value = raw_line.partition("=")
            if not separator:
                continue
            key = key.strip().lower()
            if key == "grpc.token":
                # Keep the credential only in memory and never put it in the
                # result object or an exception message.
                values[key] = value.strip()
            elif key in {"grpc.port", "emulator.version", "emulator.build", "avd.id", "avd.name"}:
                values[key] = value.strip().strip('"')
    if int(values.get("grpc.port", "-1")) != expected_port:
        raise RuntimeError("discovery grpc port does not match session")
    token = values.get("grpc.token", "")
    if not token:
        raise RuntimeError("matching discovery file has no gRPC token")
    return values


def metadata_from_token(token: str) -> tuple[tuple[str, str], ...]:
    lowered = token.lower()
    if lowered.startswith("bearer "):
        token = token[7:].strip()
        scheme = "Bearer"
    elif lowered.startswith("basic "):
        token = token[6:].strip()
        scheme = "Basic"
    else:
        scheme = "Bearer"
    if not token:
        raise RuntimeError("gRPC token is empty")
    return (("authorization", f"{scheme} {token}"),)


def image_dimensions(image: Any) -> tuple[int, int]:
    image_format = image.format
    width = int(getattr(image_format, "width", 0) or getattr(image, "width", 0))
    height = int(getattr(image_format, "height", 0) or getattr(image, "height", 0))
    return width, height


def inspect_mapped_frame(
    mapped: mmap.mmap,
    image: Any,
    capacity: int,
    requested_width: int,
    requested_height: int,
) -> dict[str, Any]:
    width, height = image_dimensions(image)
    image_field_bytes = len(bytes(image.image))
    if width <= 0 or height <= 0:
        return {
            "valid": False,
            "reason": "empty-display-frame",
            "metadata_width": width,
            "metadata_height": height,
            "image_field_bytes": image_field_bytes,
            "seq": int(image.seq),
        }
    pixel_bytes = width * height * 4
    if pixel_bytes <= 0 or pixel_bytes > capacity or pixel_bytes > requested_width * requested_height * 4:
        raise RuntimeError(
            f"MMAP frame dimensions exceed the allocated RGBA region: {width}x{height}"
        )
    mapped.seek(0)
    pixels = mapped.read(pixel_bytes)
    if len(pixels) != pixel_bytes:
        raise RuntimeError(f"MMAP returned {len(pixels)} bytes; expected {pixel_bytes}")
    nonzero_bytes = sum(1 for byte in pixels if byte)
    # A fully zero-filled region is indistinguishable from a failed write for
    # this probe. A real black screenshot still has non-zero alpha bytes.
    if nonzero_bytes == 0:
        raise RuntimeError("MMAP region remained zero-filled")
    alpha_nonzero = sum(1 for byte in pixels[3::4] if byte)
    return {
        "valid": True,
        "metadata_width": width,
        "metadata_height": height,
        "image_field_bytes": image_field_bytes,
        "mapped_pixel_bytes": len(pixels),
        "nonzero_bytes": nonzero_bytes,
        "nonzero_alpha_bytes": alpha_nonzero,
        "sha256": hashlib.sha256(pixels).hexdigest(),
        "seq": int(image.seq),
        "timestamp_us": int(image.timestampUs),
    }


def transient_code(error: Any, grpc: Any) -> bool:
    try:
        code = error.code()
    except (AttributeError, RuntimeError):
        return False
    return code in {
        grpc.StatusCode.UNAVAILABLE,
        grpc.StatusCode.DEADLINE_EXCEEDED,
        grpc.StatusCode.FAILED_PRECONDITION,
    }


def error_summary(error: BaseException) -> str:
    # Do not include metadata or discovery-file contents in the artifact.
    text = str(error).replace("\n", " ").strip()
    for marker in ("authorization", "grpc.token", "Bearer ", "Basic "):
        if marker.lower() in text.lower():
            return "gRPC probe failed with a redacted authentication diagnostic"
    return text[:500] or type(error).__name__


def make_request(pb2: Any, file_path: pathlib.Path, width: int, height: int) -> Any:
    transport = pb2.ImageTransport(
        channel=pb2.ImageTransport.MMAP,
        handle=file_path.resolve().as_uri(),
    )
    return pb2.ImageFormat(
        format=pb2.ImageFormat.RGBA8888,
        width=width,
        height=height,
        display=0,
        transport=transport,
    )


def create_mmap_file(path: pathlib.Path, capacity: int) -> tuple[Any, mmap.mmap]:
    handle = path.open("w+b", buffering=0)
    os.fchmod(handle.fileno(), 0o600)
    handle.truncate(capacity)
    handle.flush()
    mapped = mmap.mmap(handle.fileno(), capacity, access=mmap.ACCESS_READ)
    return handle, mapped


def probe_get_screenshot(
    stub: Any,
    request: Any,
    mapped: mmap.mmap,
    capacity: int,
    width: int,
    height: int,
    metadata: tuple[tuple[str, str], ...],
    deadline: float,
    grpc: Any,
) -> dict[str, Any]:
    last_error: BaseException | None = None
    while time.monotonic() < deadline:
        try:
            image = stub.getScreenshot(
                request,
                metadata=metadata,
                timeout=max(0.2, min(5.0, deadline - time.monotonic())),
            )
            result = inspect_mapped_frame(mapped, image, capacity, width, height)
            if result["valid"]:
                return result
            last_error = RuntimeError(result["reason"])
        except grpc.RpcError as error:
            last_error = error
            if not transient_code(error, grpc):
                break
        time.sleep(0.15)
    if last_error is None:
        raise TimeoutError("getScreenshot MMAP timed out")
    raise RuntimeError(f"getScreenshot MMAP failed: {error_summary(last_error)}") from last_error


def probe_stream_screenshot(
    stub: Any,
    request: Any,
    mapped: mmap.mmap,
    capacity: int,
    width: int,
    height: int,
    metadata: tuple[tuple[str, str], ...],
    deadline: float,
    grpc: Any,
) -> dict[str, Any]:
    call = None
    last_empty: dict[str, Any] | None = None
    try:
        call = stub.streamScreenshot(
            request,
            metadata=metadata,
            timeout=max(0.2, deadline - time.monotonic()),
        )
        while time.monotonic() < deadline:
            try:
                image = next(call)
            except StopIteration:
                break
            result = inspect_mapped_frame(mapped, image, capacity, width, height)
            if result["valid"]:
                return result
            last_empty = result
    except grpc.RpcError as error:
        raise RuntimeError(f"streamScreenshot MMAP failed: {error_summary(error)}") from error
    finally:
        if call is not None:
            try:
                call.cancel()
            except (AttributeError, RuntimeError):
                pass
    if last_empty is not None:
        raise RuntimeError("streamScreenshot returned only empty display frames")
    raise TimeoutError("streamScreenshot MMAP timed out without a frame")


def load_modules() -> tuple[Any, Any, Any]:
    try:
        import grpc
        from google.protobuf import empty_pb2
    except ImportError as error:
        raise RuntimeError("bundled Python runtime is missing grpcio/protobuf") from error
    generated = ROOT / "RuntimeBridge/generated"
    sys.path.insert(0, str(generated))
    try:
        import emulator_controller_pb2 as pb2
        import emulator_controller_pb2_grpc as pb2_grpc
    except ImportError as error:
        raise RuntimeError("generated emulator controller bindings are missing") from error
    return grpc, pb2, pb2_grpc, empty_pb2


def run_probe(session_path: pathlib.Path, output_path: pathlib.Path, timeout: float) -> dict[str, Any]:
    started_at = datetime.now(timezone.utc).isoformat()
    result: dict[str, Any] = {
        "probe": "ImageTransport.MMAP",
        "started_at_utc": started_at,
        "session_file": str(session_path),
        "supported": False,
        "transport": "file-backed-mmap",
    }
    values = session_values(session_path)
    pid = values["process_id"]
    grpc_port = values["grpc_port"]
    command = process_command(pid)
    if values["avd_name"] not in command or f"-grpc {grpc_port}" not in command:
        raise RuntimeError("live process does not match the requested MeoMeoPlayer session")
    discovery = pathlib.Path.home() / "Library/Caches/TemporaryItems/avd/running" / f"pid_{pid}.ini"
    if not discovery.is_file():
        raise RuntimeError(f"matching gRPC discovery file is missing for process {pid}")
    discovery_values = parse_discovery(discovery, grpc_port)
    result.update(
        {
            "process_id": pid,
            "grpc_port": grpc_port,
            "avd_name": values["avd_name"],
            "device_id": values["device_id"],
            "emulator_version": discovery_values.get("emulator.version"),
            "emulator_build": discovery_values.get("emulator.build"),
            "requested_width": 1600,
            "requested_height": 900,
        }
    )

    grpc, pb2, pb2_grpc, empty_pb2 = load_modules()
    channel = grpc.insecure_channel(
        f"127.0.0.1:{grpc_port}",
        options=[("grpc.max_receive_message_length", 256 * 1024 * 1024 + 65536)],
    )
    metadata = metadata_from_token(discovery_values["grpc.token"])
    stub = pb2_grpc.EmulatorControllerStub(channel)
    try:
        status = stub.getStatus(empty_pb2.Empty(), metadata=metadata, timeout=min(5.0, timeout))
        result["status_booted"] = bool(status.booted)
        width = int(result["requested_width"])
        height = int(result["requested_height"])
        capacity = width * height * 4 + EXTRA_FILE_BYTES
        result["allocation_bytes"] = capacity
        total_deadline = time.monotonic() + timeout
        with tempfile.TemporaryDirectory(prefix="meomeoplayer-display-mmap-probe-") as temp_dir:
            temp_root = pathlib.Path(temp_dir)
            os.chmod(temp_root, 0o700)
            get_path = temp_root / "get-screenshot.rgba"
            get_handle, get_mapped = create_mmap_file(get_path, capacity)
            try:
                get_result = probe_get_screenshot(
                    stub,
                    make_request(pb2, get_path, width, height),
                    get_mapped,
                    capacity,
                    width,
                    height,
                    metadata,
                    total_deadline,
                    grpc,
                )
            finally:
                get_mapped.close()
                get_handle.close()
            stream_path = temp_root / "stream-screenshot.rgba"
            stream_handle, stream_mapped = create_mmap_file(stream_path, capacity)
            try:
                stream_result = probe_stream_screenshot(
                    stub,
                    make_request(pb2, stream_path, width, height),
                    stream_mapped,
                    capacity,
                    width,
                    height,
                    metadata,
                    total_deadline,
                    grpc,
                )
            finally:
                stream_mapped.close()
                stream_handle.close()
        result["get_screenshot"] = get_result
        result["stream_screenshot"] = stream_result
        result["supported"] = True
    finally:
        channel.close()
    return result


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--session", type=pathlib.Path, default=DEFAULT_SESSION)
    parser.add_argument("--output", type=pathlib.Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT)
    args = parser.parse_args()
    result: dict[str, Any]
    try:
        result = run_probe(args.session.expanduser().resolve(), args.output.expanduser().resolve(), max(2.0, args.timeout))
        exit_code = 0
    except BaseException as error:
        result = {
            "probe": "ImageTransport.MMAP",
            "started_at_utc": datetime.now(timezone.utc).isoformat(),
            "supported": False,
            "error": error_summary(error),
        }
        exit_code = 1
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2, sort_keys=True))
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
