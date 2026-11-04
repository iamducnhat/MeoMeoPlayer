#!/usr/bin/env python3
"""Measure software touch-command to captured feedback in PerformanceProbe.

This attaches an additional, explicitly counted screenshot consumer. It does
not measure physical input-to-photon latency or native window presentation.
Only the owned benchmark app may be in the foreground when input is sent.

The measured command boundary is ``command_to_captured_feedback_ms``: the
end of the flushed software touch down/up pair to the first copied RGBA frame
whose feedback marker has the expected state.  ``marker_observed_ns`` and
``gRPC_image_timestamp_us`` retain the host-observation and emulator-image
clocks separately.  ``header_copy_decode_to_ack_flush_ms`` ends at the flushed
MMAP ACK and includes the bounded copy/decode stage.  Legacy aliases remain in
the report for the existing analyzer.

``--capture-only`` runs the same owned MMAP observer without sending input.
Its timeout is a wall-clock capture window; ``--samples`` is ignored and the
report records zero requested input samples. It performs the full identity
fence at start and end, with only host process/epoch/discovery checks during
the window so ADB calls cannot distort capture throughput.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import textwrap
import time
import uuid
from urllib.parse import unquote, urlparse

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("meomeo_display_benchmark", ROOT / "Scripts/benchmark-display.py")
assert SPEC and SPEC.loader
DISPLAY = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = DISPLAY
SPEC.loader.exec_module(DISPLAY)
PACKAGE = "dev.meomeoplayer.performanceprobe"
RUN_ID_PATTERN = re.compile(r"^[A-Za-z0-9_.-]{1,96}$")


RELEASE_HELPER = textwrap.dedent(
    r'''
    """Release the owned benchmark touch after the display bridge is gone.

    This is deliberately a separate child process.  The screenshot bridge is
    stopped and waited for by the parent before this program is allowed to
    issue the unary release, so a queued bridge touch cannot arrive after the
    cleanup RPC.  The child repeats every ownership/foreground fence and
    reads the discovery credential only through RuntimeBridge's private
    metadata loader; it never prints the credential.
    """
    from __future__ import annotations

    import importlib.util
    import json
    import os
    from pathlib import Path
    import re
    import subprocess
    import sys
    from urllib.parse import unquote, urlparse


    def fail(message: str) -> "NoReturn":
        print("release-failed: " + message, file=sys.stderr)
        raise SystemExit(2)


    try:
        runtime_path = Path(sys.argv[1]).resolve()
        session_path = Path(sys.argv[2]).resolve()
        expected_pid = int(sys.argv[3])
        expected_epoch = sys.argv[4]
        expected_grpc_port = int(sys.argv[5])
        expected_adb_port = int(sys.argv[6])
        expected_serial = sys.argv[7]
        expected_boot_id = sys.argv[8]
        package = sys.argv[9]
    except (IndexError, OSError, ValueError) as error:
        fail("invalid release identity")

    try:
        root = json.loads(session_path.read_text(encoding="utf-8"))
        nested = root["session"]
        if int(root["adbServerPort"]) != expected_adb_port or int(nested["adbServerPort"]) != expected_adb_port:
            fail("private ADB server identity changed")
        if str(nested["adbSerial"]) != expected_serial:
            fail("private ADB serial changed")
        if int(nested["processID"]) != expected_pid or str(nested["epoch"]) != expected_epoch:
            fail("runtime session identity changed")
        if int(nested["grpcPort"]) != expected_grpc_port:
            fail("gRPC port changed")
        adb_path = Path(unquote(urlparse(str(root["adb_path"])).path)) if str(root["adb_path"]).startswith("file:") else Path(str(root["adb_path"]))
    except (KeyError, TypeError, ValueError, OSError, UnicodeError, json.JSONDecodeError) as error:
        fail("could not read the owned runtime session")

    try:
        os.kill(expected_pid, 0)
    except OSError:
        fail("owned emulator process is no longer alive")
    process_command = subprocess.run(
        ["ps", "-p", str(expected_pid), "-o", "command="],
        capture_output=True,
        text=True,
        timeout=3,
        check=False,
    ).stdout.strip()
    if not process_command or not re.search(
        rf"(?:^|\s)-grpc(?:=|\s+){re.escape(str(expected_grpc_port))}(?:\s|$)",
        process_command,
    ):
        fail("owned emulator process command changed")

    discovery = Path.home() / "Library/Caches/TemporaryItems/avd/running" / f"pid_{expected_pid}.ini"
    if discovery.name != f"pid_{expected_pid}.ini" or not discovery.is_file():
        fail("owned gRPC discovery file is missing")
    discovery_text = discovery.read_text(encoding="utf-8")
    discovery_port = None
    token_present = False
    for raw_line in discovery_text.splitlines():
        key, separator, value = raw_line.partition("=")
        if not separator:
            continue
        key = key.strip().lower()
        value = value.strip()
        if key == "grpc.port":
            discovery_port = value
        elif key == "grpc.token":
            token_present = bool(value)
    if discovery_port != str(expected_grpc_port) or not token_present:
        fail("owned gRPC discovery identity changed")

    def adb(*arguments: str) -> str:
        result = subprocess.run(
            [str(adb_path), "-H", "127.0.0.1", "-P", str(expected_adb_port), "-s", expected_serial, *arguments],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if result.returncode:
            fail("private ADB identity check failed")
        return result.stdout.strip()

    if adb("get-state") != "device":
        fail("private ADB device state changed")
    if adb("shell", "cat", "/proc/sys/kernel/random/boot_id") != expected_boot_id:
        fail("guest boot identity changed")
    if not any(
        line.startswith(expected_serial + "\tdevice")
        for line in adb("devices").splitlines()
    ):
        fail("private ADB serial is not attached")
    activity = adb("shell", "dumpsys", "activity", "activities")
    resumed = [line for line in activity.splitlines() if "ResumedActivity" in line or "topResumedActivity" in line]
    if not any(package + "/" in line for line in resumed):
        fail("benchmark app is no longer foreground")

    spec = importlib.util.spec_from_file_location("meomeo_runtime_bridge_release", runtime_path)
    if spec is None or spec.loader is None:
        fail("RuntimeBridge module could not be loaded")
    runtime_bridge = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runtime_bridge)
    try:
        grpc, pb2, pb2_grpc = runtime_bridge._load_grpc_modules()
        metadata = runtime_bridge._load_metadata_with_retry(
            str(discovery), grpc_port=expected_grpc_port, timeout=2.0
        )
        channel = grpc.insecure_channel(
            f"127.0.0.1:{expected_grpc_port}",
            options=[("grpc.max_receive_message_length", 1024 * 1024), ("grpc.max_send_message_length", 1024 * 1024)],
        )
        try:
            stub = pb2_grpc.EmulatorControllerStub(channel)
            stub.getStatus(pb2.google_dot_protobuf_dot_empty__pb2.Empty(), metadata=metadata, timeout=2.0)
            event = pb2.TouchEvent(display=0)
            touch = event.touches.add()
            touch.x = 800
            touch.y = 450
            touch.identifier = 0
            touch.pressure = 0
            touch.touch_major = 0
            touch.touch_minor = 0
            touch.orientation = 0
            touch.expiration = runtime_bridge._enum_value(pb2.Touch, "NEVER_EXPIRE")
            stub.sendTouch(event, metadata=metadata, timeout=2.0)
        finally:
            channel.close()
    except Exception as error:
        fail("unary touch release failed")
    print("released")
    ''')


def local_path(value: str) -> Path:
    return Path(unquote(urlparse(value).path)) if value.startswith("file:") else Path(value)


def decode_marker(raw: bytes, width: int, height: int) -> tuple[int, bool] | None:
    if (width, height) != (1600, 900) or len(raw) != width * height * 4:
        return None
    def rgb(x: int, y: int) -> tuple[int, int, int]:
        i = (y * width + x) * 4
        return tuple(raw[i:i + 3])
    r, g, b = rgb(8, 40)
    if not (r > 220 and g < 35 and b > 220):
        return None
    frame_id = 0
    for bit in range(24):
        values = rgb(bit * 16 + 8, 8)
        if not (all(v > 220 for v in values) or all(v < 35 for v in values)):
            return None
        frame_id = (frame_id << 1) | int(values[0] > 220)
    values = rgb(width - 32, 32)
    if not (all(v > 220 for v in values) or all(v < 35 for v in values)):
        return None
    return frame_id, values[0] > 220


def validate_run_id(value: str) -> str:
    """Validate the caller's benchmark run ID before putting it in an intent fence."""

    candidate = value.strip()
    if not RUN_ID_PATTERN.fullmatch(candidate):
        raise ValueError("run ID must contain only ASCII letters, digits, '.', '_' or '-' and be 1..96 characters")
    return candidate


def run_id_observation(activity_dump: str, expected: str | None) -> dict[str, object]:
    """Report what dumpsys exposed without treating absent extras as a match.

    Android's activity dump is allowed to omit Intent extras.  When that
    happens the caller-supplied run ID is retained as an input fact and the
    verification is explicitly marked ``unavailable``.  If the dump exposes a
    run_id value, a different value is a real identity failure.
    """

    observed = re.findall(r"\brun_id(?:=|:)\s*([A-Za-z0-9_.-]+)", activity_dump)
    if expected is None:
        return {"expected": None, "state": "not_requested", "observed_values": []}
    if expected in observed:
        return {"expected": expected, "state": "verified", "observed_values": sorted(set(observed))}
    if observed:
        return {"expected": expected, "state": "mismatch", "observed_values": sorted(set(observed))}
    return {"expected": expected, "state": "unavailable", "observed_values": []}


def release_command(
    *,
    session_path: Path,
    process_id: int,
    epoch: str,
    grpc_port: int,
    adb_server_port: int,
    serial: str,
    boot_id: str,
) -> list[str]:
    """Build the bounded, separate-child unary release command."""

    return [
        str(DISPLAY.choose_python()),
        "-c",
        RELEASE_HELPER,
        str(ROOT / "RuntimeBridge" / "runtime_bridge.py"),
        str(session_path),
        str(process_id),
        epoch,
        str(grpc_port),
        str(adb_server_port),
        serial,
        boot_id,
        PACKAGE,
    ]


def throughput_rates(
    raw_capture_times_ns: list[int], marker_times_ns: list[int], unique_marker_count: int,
) -> dict[str, float | int | None]:
    """Compute observer throughput from raw capture and valid marker clocks."""

    raw_elapsed_seconds = (
        (raw_capture_times_ns[-1] - raw_capture_times_ns[0]) / 1_000_000_000
        if len(raw_capture_times_ns) >= 2 and raw_capture_times_ns[-1] > raw_capture_times_ns[0] else None
    )
    marker_elapsed_seconds = (
        (marker_times_ns[-1] - marker_times_ns[0]) / 1_000_000_000
        if len(marker_times_ns) >= 2 and marker_times_ns[-1] > marker_times_ns[0] else None
    )
    return {
        "raw_capture_fps": ((len(raw_capture_times_ns) - 1) / raw_elapsed_seconds
                             if raw_elapsed_seconds is not None else None),
        "raw_capture_frame_count": len(raw_capture_times_ns),
        "raw_capture_elapsed_seconds": raw_elapsed_seconds,
        "unique_marker_observation_fps": ((unique_marker_count - 1) / marker_elapsed_seconds
                                            if marker_elapsed_seconds is not None and unique_marker_count >= 1 else None),
        "unique_marker_count": unique_marker_count,
        "marker_observation_count": len(marker_times_ns),
        "marker_elapsed_seconds": marker_elapsed_seconds,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--samples", type=int, default=30)
    parser.add_argument("--timeout-seconds", type=float, default=90)
    parser.add_argument("--run-id", type=validate_run_id, default=None,
                        help="expected PerformanceProbe run_id; dumpsys may report this as unavailable")
    parser.add_argument("--release-only", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--capture-only", action="store_true",
                        help="capture the owned MMAP stream for the timeout without sending touch input")
    args = parser.parse_args(argv)
    if args.release_only and args.capture_only:
        parser.error("--release-only and --capture-only are mutually exclusive")
    if args.capture_only:
        if not 0 <= args.samples <= 100:
            parser.error("--samples must be 0..100 in capture-only mode (it is ignored)")
    elif not 1 <= args.samples <= 100:
        parser.error("samples must be 1..100")
    if not 10 <= args.timeout_seconds <= 180:
        parser.error("timeout must be 10..180 seconds")

    owned = DISPLAY.load_owned_session(args.session.expanduser().resolve())
    DISPLAY.verify_owned_process(owned)
    DISPLAY.verify_discovery_file(owned)
    try:
        metadata = json.loads(args.session.read_text(encoding="utf-8"))
        nested = metadata["session"]
        adb = local_path(str(metadata["adb_path"]))
        server_port = int(metadata["adbServerPort"])
        nested_server_port = int(nested["adbServerPort"])
        serial = str(nested["adbSerial"])
        if server_port != nested_server_port or server_port <= 0 or not serial:
            raise ValueError("private ADB identity is inconsistent")
    except (KeyError, TypeError, ValueError, OSError, UnicodeError, json.JSONDecodeError) as error:
        raise SystemExit(f"invalid owned session metadata: {error}")

    prefix = [str(adb), "-H", "127.0.0.1", "-P", str(server_port), "-s", serial]

    def adb_text(*arguments: str) -> str:
        result = subprocess.run(prefix + list(arguments), capture_output=True, text=True, timeout=10, check=False)
        if result.returncode:
            raise RuntimeError("bounded private ADB verification failed")
        return result.stdout.strip()

    boot_id = adb_text("shell", "cat", "/proc/sys/kernel/random/boot_id")
    run_id_state: dict[str, object] = {"expected": args.run_id, "state": "not_checked", "observed_values": []}

    def fence() -> None:
        """Re-read every process, discovery, ADB, boot, and foreground fence."""

        nonlocal run_id_state
        current = DISPLAY.load_owned_session(args.session.expanduser().resolve())
        if (current.process_id, current.epoch, current.grpc_port, current.device_id) != (
            owned.process_id, owned.epoch, owned.grpc_port, owned.device_id
        ):
            raise RuntimeError("runtime session changed; refusing benchmark input")
        if current.discovery_file != owned.discovery_file:
            raise RuntimeError("gRPC discovery path changed; refusing benchmark input")
        try:
            current_metadata = json.loads(args.session.read_text(encoding="utf-8"))
            current_nested = current_metadata["session"]
            if int(current_metadata["adbServerPort"]) != server_port or int(current_nested["adbServerPort"]) != server_port:
                raise RuntimeError("private ADB server changed; refusing benchmark input")
            if str(current_nested["adbSerial"]) != serial or local_path(str(current_metadata["adb_path"])) != adb:
                raise RuntimeError("private ADB endpoint changed; refusing benchmark input")
        except (KeyError, TypeError, ValueError, OSError, UnicodeError, json.JSONDecodeError) as error:
            raise RuntimeError("private ADB session identity could not be re-read") from error
        DISPLAY.verify_owned_process(owned)
        DISPLAY.verify_discovery_file(owned)
        if adb_text("get-state") != "device":
            raise RuntimeError("private ADB device is not ready; refusing benchmark input")
        if adb_text("shell", "cat", "/proc/sys/kernel/random/boot_id") != boot_id:
            raise RuntimeError("guest rebooted; refusing benchmark input")
        if not any(line.startswith(serial + "\tdevice") for line in adb_text("devices").splitlines()):
            raise RuntimeError("private ADB serial changed; refusing benchmark input")
        activity = adb_text("shell", "dumpsys", "activity", "activities")
        resumed = [line for line in activity.splitlines() if "ResumedActivity" in line or "topResumedActivity" in line]
        if not any(PACKAGE + "/" in line for line in resumed):
            raise RuntimeError("PerformanceProbe is not the resumed app; refusing benchmark input")
        run_id_state = run_id_observation(activity, args.run_id)
        if run_id_state["state"] == "mismatch":
            raise RuntimeError("PerformanceProbe run_id does not match the requested workload")

    def host_fence() -> None:
        """Check host ownership during capture without issuing any ADB call."""

        current = DISPLAY.load_owned_session(args.session.expanduser().resolve())
        if (current.process_id, current.epoch, current.grpc_port, current.device_id) != (
            owned.process_id, owned.epoch, owned.grpc_port, owned.device_id
        ):
            raise RuntimeError("runtime session changed during capture; refusing benchmark")
        if current.discovery_file != owned.discovery_file:
            raise RuntimeError("gRPC discovery path changed during capture; refusing benchmark")
        DISPLAY.verify_owned_process(owned)
        DISPLAY.verify_discovery_file(owned)

    fence()
    if args.release_only:
        release_failure: str | None = None
        release_status = "not_attempted"
        release_stderr = ""
        try:
            command = release_command(
                session_path=args.session.expanduser().resolve(), process_id=owned.process_id,
                epoch=owned.epoch, grpc_port=owned.grpc_port, adb_server_port=server_port,
                serial=serial, boot_id=boot_id,
            )
            result = subprocess.run(command, capture_output=True, text=True, timeout=12, check=False)
            release_stderr = DISPLAY.redact(result.stderr)
            if result.returncode:
                raise RuntimeError("unary touch release child failed")
            release_status = "released"
        except (OSError, subprocess.SubprocessError, RuntimeError) as error:
            release_failure = DISPLAY.redact(str(error))
        report = {
            "schema": "meomeoplayer.software-input-capture-response.v1", "schema_version": 2,
            "status": "completed" if release_failure is None else "failed", "failure": release_failure,
            "cleanup": {"status": release_status, "stderr": release_stderr, "bridge_stopped_before_rpc": True},
            "session_epoch": owned.epoch, "process_id": owned.process_id, "boot_id": boot_id,
            "private_adb": {"server_port": server_port, "serial": serial}, "run_id_verification": run_id_state,
            "limitations": ["Release-only mode performs only ownership fences and one idempotent unary touch-up RPC."],
        }
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(json.dumps({"status": report["status"], "failure": release_failure}, indent=2))
        return int(release_failure is not None)

    shared = DISPLAY.TransientMMap()
    process: subprocess.Popen[bytes] | None = None
    try:
        command = [str(DISPLAY.choose_python()), str(DISPLAY.RUNTIME_BRIDGE),
                   "--grpc-port", str(owned.grpc_port), "--token-file", str(owned.discovery_file),
                   "--session", "input-response-" + uuid.uuid4().hex, "--transport", "mmap",
                   "--mmap-path", str(shared.path), "--mmap-fps", "60", "--mmap-ack-timeout", "2",
                   "--mmap-rpc-timeout", "3", "--connect-timeout", "10"]
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   env={**os.environ, "PYTHONUNBUFFERED": "1"}, close_fds=True)
    except (OSError, ValueError, DISPLAY.BenchmarkError) as error:
        shared.close()
        raise SystemExit(f"could not start measurement bridge: {error}")

    assert process.stdout and process.stderr
    for pipe in (process.stdout, process.stderr):
        os.set_blocking(pipe.fileno(), False)
    reader = DISPLAY.FramedReader()
    errors = bytearray()
    observations: list[dict[str, object]] = []
    raw_capture_frames: list[dict[str, object]] = []
    raw_capture_times_ns: list[int] = []
    replies: list[dict[str, object]] = []
    statuses: list[dict[str, object]] = []
    bridge_error_packets: list[str] = []
    pending: dict[str, object] | None = None
    next_input = time.monotonic() + 3
    started = time.monotonic()
    last_marker: tuple[int, bool] | None = None
    last_marker_observed_ns: int | None = None
    last_fence = started
    failure: str | None = None
    touch_sent = False
    bridge_forced_termination = False
    cleanup_failure: str | None = None
    cleanup_status = "not_attempted"
    release_stderr = ""
    try:
        while time.monotonic() - started < args.timeout_seconds and (
            args.capture_only or len(replies) < args.samples
        ):
            ready, _, _ = select.select([process.stdout.fileno(), process.stderr.fileno()], [], [], 0.1)
            for fd in ready:
                data = os.read(fd, 65536)
                if not data:
                    continue
                if fd == process.stderr.fileno():
                    if len(errors) < 32768:
                        errors.extend(data[:32768 - len(errors)])
                else:
                    reader.feed(data)
            while (packet := reader.pop()) is not None:
                header = packet.header
                packet_type = str(header.get("type", ""))
                if packet_type == "error" or str(header.get("status", "")).lower() in {"error", "failed"}:
                    message = DISPLAY.redact(str(header.get("message", "bridge reported an error")))
                    bridge_error_packets.append(message)
                    raise RuntimeError("measurement bridge emitted an error packet")
                if packet_type != "frame":
                    if packet_type == "status":
                        statuses.append({"status": header.get("status"), "message": DISPLAY.redact(header.get("message", ""))})
                    continue
                if header.get("transport") != "mmap":
                    raise RuntimeError("MMAP fell back; this run cannot be compared")
                width, height = DISPLAY.safe_dimensions(header)
                copy_started_ns = time.monotonic_ns()
                raw, copy_ms = shared.copy(width, height)
                decode_started_ns = time.monotonic_ns()
                marker = decode_marker(raw, width, height)
                decode_finished_ns = time.monotonic_ns()
                ack_start, ack_end = DISPLAY.send_line(process, {"type": "frame-consumed", "seq": header["seq"]})
                timestamp_us = header.get("timestamp_us")
                try:
                    timestamp_us = int(timestamp_us) if timestamp_us is not None else None
                except (TypeError, ValueError):
                    timestamp_us = None
                raw_capture_times_ns.append(decode_finished_ns)
                raw_capture_frames.append({
                    "captured_ns": decode_finished_ns,
                    "marker_valid": marker is not None,
                    "frame_id": marker[0] if marker is not None else None,
                    "feedback": marker[1] if marker is not None else None,
                    "bridge_sequence": header.get("seq"),
                    "source_sequence": header.get("source_seq"),
                    "gRPC_image_timestamp_us": timestamp_us,
                })
                if marker is None:
                    continue
                now_ns = decode_finished_ns
                interval_ms = ((now_ns - last_marker_observed_ns) / 1e6) if last_marker_observed_ns is not None else None
                last_marker_observed_ns = now_ns
                header_to_ack_ms = (ack_end - packet.header_at_ns) / 1e6
                observation = {
                    "marker_observed_ns": now_ns,
                    "marker_observation_interval_ms": interval_ms,
                    "frame_id": marker[0], "feedback": marker[1], "copy_ms": copy_ms,
                    "decode_ms": (decode_finished_ns - decode_started_ns) / 1e6,
                    "bridge_sequence": header.get("seq"), "source_sequence": header.get("source_seq"),
                    "gRPC_image_timestamp_us": timestamp_us,
                    "header_read_ns": packet.header_at_ns, "ack_write_start_ns": ack_start,
                    "ack_write_end_ns": ack_end,
                    "header_copy_decode_to_ack_flush_ms": header_to_ack_ms,
                    # Compatibility aliases retained for the existing analyzer.
                    "arrival_ns": now_ns, "source_timestamp_us": timestamp_us, "header_to_ack_ms": header_to_ack_ms,
                    "copy_started_ns": copy_started_ns,
                }
                observations.append(observation)
                last_marker = marker
                if pending and marker[1] == pending["expected_feedback"]:
                    command_sent_ns = int(pending["command_sent_ns"])
                    command_to_capture_ms = (now_ns - command_sent_ns) / 1e6
                    reply = {
                        **pending, "marker_observed_ns": now_ns, "received_ns": now_ns,
                        "frame_id": marker[0], "command_to_captured_feedback_ms": command_to_capture_ms,
                        # Explicit compatibility alias; same boundary and value.
                        "roundtrip_ms": command_to_capture_ms,
                    }
                    replies.append(reply)
                    pending = None
                    next_input = time.monotonic() + 0.5
            now = time.monotonic()
            if process.poll() is not None:
                raise RuntimeError("measurement bridge exited early")
            if not args.capture_only and pending and (time.monotonic_ns() - int(pending["command_sent_ns"])) / 1e9 > 3:
                raise RuntimeError("benchmark feedback did not arrive within three seconds")
            if not args.capture_only and last_marker is not None and pending is None and now >= next_input:
                fence()
                command_write_start_ns = time.monotonic_ns()
                point = {"x": 800, "y": 450, "identifier": 0, "pressure": 1}
                DISPLAY.send_line(process, {"type": "touch", "touches": [point]})
                touch_sent = True
                DISPLAY.send_line(process, {"type": "touch", "touches": [{**point, "pressure": 0}]})
                command_write_end_ns = time.monotonic_ns()
                pending = {
                    "sample": len(replies), "command_sent_ns": command_write_end_ns,
                    "command_write_start_ns": command_write_start_ns,
                    "command_write_end_ns": command_write_end_ns,
                    "expected_feedback": not last_marker[1],
                }
                last_fence = now
            elif now - last_fence > 10:
                host_fence() if args.capture_only else fence()
                last_fence = now
        if not args.capture_only and len(replies) != args.samples:
            raise RuntimeError("measurement deadline expired before all valid feedback samples")
        if args.capture_only and not observations:
            raise RuntimeError("capture window produced no valid feedback markers")
        fence()
    except Exception as error:
        failure = DISPLAY.redact(str(error))
    finally:
        # The bridge must be fully stopped before the release RPC.  Sending a
        # touch-up through its stdin here would race with queued bridge input.
        if process.poll() is None:
            try:
                DISPLAY.send_line(process, {"type": "stop"})
            except Exception:
                pass
        if process.stdin:
            try:
                process.stdin.close()
            except OSError:
                pass
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            bridge_forced_termination = True
            process.terminate()
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=2)
        # A bridge can flush an error packet immediately before it exits.  Read
        # the bounded tail after wait so a clean-looking return code cannot
        # hide a protocol failure.
        if process.stdout is not None:
            try:
                for _ in range(20):
                    ready, _, _ = select.select([process.stdout.fileno()], [], [], 0.05)
                    if not ready:
                        break
                    data = os.read(process.stdout.fileno(), 65536)
                    if not data:
                        break
                    reader.feed(data)
                    while (packet := reader.pop()) is not None:
                        if str(packet.header.get("type", "")) == "error" or str(packet.header.get("status", "")).lower() in {"error", "failed"}:
                            bridge_error_packets.append(DISPLAY.redact(str(packet.header.get("message", "bridge reported an error"))))
            except (OSError, ValueError, DISPLAY.BenchmarkError) as error:
                bridge_error_packets.append(DISPLAY.redact(f"bridge output drain failed: {error}"))
        DISPLAY.drain_stderr(process, errors)

        # Input mode sends an idempotent unary touch-up only after the bridge
        # has exited and the complete ownership/foreground fence succeeds.
        # Capture-only deliberately performs no touch-up RPC at all.
        if args.capture_only:
            cleanup_status = "not_required"
        else:
            try:
                fence()
                release = subprocess.run(
                    release_command(
                        session_path=args.session.expanduser().resolve(), process_id=owned.process_id,
                        epoch=owned.epoch, grpc_port=owned.grpc_port, adb_server_port=server_port,
                        serial=serial, boot_id=boot_id,
                    ),
                    capture_output=True, text=True, timeout=12, check=False,
                )
                release_stderr = DISPLAY.redact(release.stderr)
                if release.returncode:
                    raise RuntimeError("unary touch release child failed")
                cleanup_status = "released"
            except (OSError, subprocess.SubprocessError, RuntimeError) as error:
                cleanup_failure = DISPLAY.redact(str(error))
                cleanup_status = "failed"
        shared.close()

    bridge_exit_status = process.returncode
    bridge_clean_exit = (bridge_exit_status == 0 and not bridge_error_packets and not bridge_forced_termination)
    if failure is None and not bridge_clean_exit:
        failure = "measurement bridge did not exit cleanly"
    if failure is None and cleanup_failure is not None:
        failure = "touch cleanup did not complete safely"
    if failure is None and args.capture_only and not observations:
        failure = "capture-only run produced no valid feedback markers"

    intervals = [float(item["marker_observation_interval_ms"]) for item in observations
                 if item.get("marker_observation_interval_ms") is not None]
    unique = len({item["frame_id"] for item in observations})
    marker_times_ns = [int(item["marker_observed_ns"]) for item in observations]
    throughput = throughput_rates(raw_capture_times_ns, marker_times_ns, unique)
    raw_capture_fps = throughput["raw_capture_fps"]
    unique_marker_observation_fps = throughput["unique_marker_observation_fps"]
    latencies = [float(r["command_to_captured_feedback_ms"]) for r in replies]
    latency_stats = DISPLAY.stats(latencies)
    latency_stats["p99_ms"] = DISPLAY.percentile(latencies, 99)
    ack_values = [float(r["header_copy_decode_to_ack_flush_ms"]) for r in observations]
    timestamp_values = [int(r["gRPC_image_timestamp_us"]) for r in observations if r.get("gRPC_image_timestamp_us") is not None]
    report = {
        "schema": "meomeoplayer.software-input-capture-response.v1", "schema_version": 2,
        "status": "failed" if failure else "completed", "failure": failure,
        "session_epoch": owned.epoch, "process_id": owned.process_id, "boot_id": boot_id,
        "private_adb": {"server_port": server_port, "serial": serial},
        "run_id": args.run_id, "run_id_verification": run_id_state,
        "capture_only": args.capture_only,
        "requested_samples": 0 if args.capture_only else args.samples,
        "received_samples": len(replies),
        "samples_ignored_in_capture_only": bool(args.capture_only),
        "command_to_captured_feedback_ms": latency_stats,
        # Compatibility alias: this is exactly the same software boundary.
        "roundtrip_ms": latency_stats,
        "marker_observation_interval_ms": DISPLAY.stats(intervals),
        "marker_observed_ns": {
            "count": len(observations),
            "first_ns": observations[0]["marker_observed_ns"] if observations else None,
            "last_ns": observations[-1]["marker_observed_ns"] if observations else None,
        },
        "gRPC_image_timestamp_us": {
            "count": len(timestamp_values), "first_us": timestamp_values[0] if timestamp_values else None,
            "last_us": timestamp_values[-1] if timestamp_values else None,
        },
        "header_copy_decode_to_ack_flush_ms": DISPLAY.stats(ack_values),
        # Existing report consumers use these names; preserve them with an
        # explicit mapping in compatibility_aliases below.
        "frame_arrival_interval_ms": DISPLAY.stats(intervals),
        "observed_frames": len(observations), "unique_workload_frames": unique,
        "duplicate_captures": len(observations) - unique,
        "mmap_copy_ms": DISPLAY.stats([float(r["copy_ms"]) for r in observations]),
        "header_to_ack_ms": DISPLAY.stats(ack_values),
        "samples": replies, "frame_observations": observations,
        "marker_observations": observations,
        "raw_capture_frames": raw_capture_frames,
        "raw_capture_frame_count": len(raw_capture_frames),
        "raw_capture_fps": raw_capture_fps,
        "unique_marker_observation_fps": unique_marker_observation_fps,
        "capture_throughput": {
            **throughput,
            "formula": "(unique_marker_count - 1) / marker_elapsed_seconds; raw_capture_fps uses (raw_capture_frame_count - 1) / raw_capture_elapsed_seconds",
        },
        "bridge_statuses": statuses, "bridge_error_packets": bridge_error_packets,
        "bridge_stderr": DISPLAY.redact(errors.decode(errors="replace")),
        "bridge_exit_status": bridge_exit_status, "bridge_clean_exit": bridge_clean_exit,
        "bridge_forced_termination": bridge_forced_termination,
        "cleanup": {
            "status": cleanup_status, "failure": cleanup_failure, "stderr": release_stderr,
            "bridge_stopped_before_rpc": None if args.capture_only else True,
            "touch_release_performed": False if args.capture_only else cleanup_status == "released",
            "touch_command_sent": touch_sent,
        },
        "compatibility_aliases": {
            "roundtrip_ms": "command_to_captured_feedback_ms",
            "arrival_ns": "marker_observed_ns",
            "source_timestamp_us": "gRPC_image_timestamp_us",
            "header_to_ack_ms": "header_copy_decode_to_ack_flush_ms",
        },
        "limitations": ["Software RuntimeBridge stdin touch send to first copied feedback pixel; excludes physical input and Mac display scanout.",
                        "Additional screenshot consumer runs alongside the production player; its load is part of this measurement.",
                        "Capture-only throughput is the observer's copied MMAP stream and is not guest display refresh or game FPS.",
                        "No comparison to Apple Virtualization or native input-to-photon is implied."]}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps({k: report[k] for k in ["status", "failure", "capture_only", "requested_samples", "received_samples",
                                             "raw_capture_fps", "unique_marker_observation_fps", "observed_frames",
                                             "unique_workload_frames", "bridge_clean_exit", "cleanup"]}, indent=2))
    return int(failure is not None)


if __name__ == "__main__":
    raise SystemExit(main())
