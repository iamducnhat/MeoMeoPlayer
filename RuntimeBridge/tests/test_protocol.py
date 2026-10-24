import contextlib
import io
import importlib.util
import json
import math
import pathlib
import tempfile
import threading
import types
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("runtime_bridge", ROOT / "runtime_bridge.py")
assert SPEC and SPEC.loader
runtime_bridge = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime_bridge)


def _wait_until(predicate, *, timeout: float) -> bool:
    deadline = runtime_bridge.time.monotonic() + timeout
    while runtime_bridge.time.monotonic() < deadline:
        if predicate():
            return True
        threading.Event().wait(0.01)
    return bool(predicate())


class RuntimeBridgeProtocolTests(unittest.TestCase):
    def test_non_iosurface_input_eof_still_stops_bridge(self) -> None:
        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "pipe"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, None, None, None)
        bridge.connect = lambda: True
        bridge.display_loop = lambda: None
        bridge.input_worker = lambda: None
        bridge.status = lambda state, message="": None

        original_stdin = runtime_bridge.sys.stdin
        runtime_bridge.sys.stdin = io.StringIO("")
        try:
            self.assertEqual(bridge.run(), 0)
        finally:
            runtime_bridge.sys.stdin = original_stdin

    def test_iosurface_idle_does_not_call_screenshot_or_stream(self) -> None:
        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "iosurface"])
        args.metadata = []
        bridge = runtime_bridge.RuntimeBridge(args, None, types.SimpleNamespace(
            ImageFormat=lambda **kwargs: types.SimpleNamespace(**kwargs),
        ), None)
        bridge.pb2.ImageFormat.RGBA8888 = 1
        calls = []
        class Stub:
            def getScreenshot(self, *args, **kwargs):
                calls.append("capture")
                bridge.stop_event.set()
                return None
            def streamScreenshot(self, *args, **kwargs):
                calls.append("stream")
                raise AssertionError("IOSurface must not start screenshot streaming")
        bridge.stub = Stub()
        worker = threading.Thread(target=bridge.display_loop)
        worker.start()
        try:
            self.assertFalse(bridge.stop_event.wait(0.1))
            self.assertEqual(calls, [])
            bridge.configure_surface_compatibility({"enabled": True, "fps": 4})
            worker.join(timeout=1.0)
            self.assertFalse(worker.is_alive())
            self.assertEqual(calls, ["capture"])
        finally:
            bridge.stop_event.set()
            with bridge.surface_compatibility_condition:
                bridge.surface_compatibility_condition.notify_all()
            worker.join(timeout=1.0)

    def test_iosurface_idle_keepalive_calls_status_without_screenshot_or_stream(self) -> None:
        class FakeClock:
            def __init__(self) -> None:
                self.value = 0.0

            def monotonic(self) -> float:
                return self.value

            def advance(self, seconds: float) -> None:
                self.value += max(0.0, seconds)

        class Empty:
            pass

        class ImageFormat:
            RGBA8888 = 1

            def __init__(self, **kwargs):
                self.__dict__.update(kwargs)

        class FakeStub:
            def __init__(self, stop_event: threading.Event) -> None:
                self.stop_event = stop_event
                self.status_calls = []
                self.capture_calls = []
                self.stream_calls = []

            def getStatus(self, *args, **kwargs):
                self.status_calls.append((args, kwargs))
                self.stop_event.set()
                return types.SimpleNamespace()

            def getScreenshot(self, *args, **kwargs):
                self.capture_calls.append((args, kwargs))
                raise AssertionError("idle IOSurface keepalive must not capture a screenshot")

            def streamScreenshot(self, *args, **kwargs):
                self.stream_calls.append((args, kwargs))
                raise AssertionError("IOSurface keepalive must not start screenshot streaming")

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "iosurface"])
        args.metadata = ()
        pb2 = types.SimpleNamespace(
            ImageFormat=ImageFormat,
            google_dot_protobuf_dot_empty__pb2=types.SimpleNamespace(Empty=Empty),
        )
        bridge = runtime_bridge.RuntimeBridge(args, None, pb2, None)
        clock = FakeClock()
        bridge._clock = clock.monotonic
        stub = FakeStub(bridge.stop_event)
        bridge.stub = stub

        def fake_wait_for(predicate, timeout):
            clock.advance(timeout)
            return predicate()

        bridge._wait_for_surface_change = fake_wait_for
        bridge.surface_compatibility_loop()

        self.assertGreaterEqual(clock.value, runtime_bridge.IOSURFACE_STATUS_KEEPALIVE_INTERVAL)
        self.assertEqual(len(stub.status_calls), 1)
        self.assertEqual(stub.capture_calls, [])
        self.assertEqual(stub.stream_calls, [])

    def test_iosurface_notification_stream_is_cancelled_on_eof_without_screenshots(self) -> None:
        class Empty:
            pass

        class ImageFormat:
            RGBA8888 = 1

            def __init__(self, **kwargs):
                self.__dict__.update(kwargs)

        class BlockingCall:
            def __init__(self) -> None:
                self.cancelled = threading.Event()
                self.message_seen = threading.Event()
                self.cancel_count = 0

            def __iter__(self):
                # The real service emits an initial state-only notification and
                # then remains pending. No image payload is consumed here.
                self.message_seen.set()
                yield types.SimpleNamespace()
                self.cancelled.wait(timeout=5.0)

            def cancel(self) -> None:
                self.cancel_count += 1
                self.cancelled.set()

        class Stub:
            def __init__(self) -> None:
                self.call = BlockingCall()
                self.started = threading.Event()
                self.screenshot_calls = 0

            def streamNotification(self, *args, **kwargs):
                self.started.set()
                return self.call

            def getScreenshot(self, *args, **kwargs):
                self.screenshot_calls += 1
                raise AssertionError("notification keepalive must not request screenshots")

        class EOFStdin:
            def __init__(self, started: threading.Event) -> None:
                self.started = started

            def __iter__(self):
                self.started.wait(timeout=1.0)
                return iter(())

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "iosurface"])
        args.metadata = ()
        pb2 = types.SimpleNamespace(
            ImageFormat=ImageFormat,
            google_dot_protobuf_dot_empty__pb2=types.SimpleNamespace(Empty=Empty),
        )
        bridge = runtime_bridge.RuntimeBridge(args, None, pb2, None)
        stub = Stub()
        bridge.stub = stub
        bridge.connect = lambda: True
        bridge.display_loop = lambda: None
        bridge.input_worker = lambda: None
        bridge.status = lambda state, message="": None

        original_stdin = runtime_bridge.sys.stdin
        runtime_bridge.sys.stdin = EOFStdin(stub.started)
        try:
            self.assertEqual(bridge.run(), 0)
        finally:
            runtime_bridge.sys.stdin = original_stdin

        self.assertTrue(stub.call.message_seen.is_set())
        self.assertGreaterEqual(stub.call.cancel_count, 1)
        self.assertTrue(stub.call.cancelled.is_set())
        self.assertIsNone(bridge.notification_call)
        self.assertIsNotNone(bridge.notification_thread)
        assert bridge.notification_thread is not None
        self.assertFalse(bridge.notification_thread.is_alive())
        self.assertEqual(stub.screenshot_calls, 0)

    def test_iosurface_notification_transient_retries_use_bounded_backoff(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"
                UNAUTHENTICATED = "UNAUTHENTICATED"
                PERMISSION_DENIED = "PERMISSION_DENIED"
                INVALID_ARGUMENT = "INVALID_ARGUMENT"

            class RpcError(Exception):
                def __init__(self, code):
                    super().__init__(code)
                    self._code = code

                def code(self):
                    return self._code

                def details(self):
                    return "transient"

        class Empty:
            pass

        class StopGate:
            def __init__(self) -> None:
                self.stopped = False
                self.waits = []

            def is_set(self) -> bool:
                return self.stopped

            def set(self) -> None:
                self.stopped = True

            def wait(self, timeout: float) -> bool:
                self.waits.append(timeout)
                if len(self.waits) >= 3:
                    self.stopped = True
                    return True
                return False

        class Stub:
            def __init__(self, code) -> None:
                self.calls = 0
                self.code = code

            def streamNotification(self, *args, **kwargs):
                self.calls += 1
                raise FakeGrpc.RpcError(self.code)

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "iosurface"])
        args.metadata = ()
        pb2 = types.SimpleNamespace(
            google_dot_protobuf_dot_empty__pb2=types.SimpleNamespace(Empty=Empty),
        )
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, pb2, None)
        gate = StopGate()
        bridge.stop_event = gate
        bridge.stub = Stub(FakeGrpc.StatusCode.UNAVAILABLE)
        bridge.status = lambda state, message="": None
        bridge.notification_stream_loop()

        self.assertEqual(bridge.stub.calls, 3)
        self.assertEqual(len(gate.waits), 3)
        self.assertGreater(gate.waits[0], 0.0)
        self.assertLessEqual(max(gate.waits), runtime_bridge.IOSURFACE_NOTIFICATION_MAX_RETRY_DELAY)

        unsupported = runtime_bridge.RuntimeBridge(args, FakeGrpc, pb2, None)
        unsupported.stub = Stub(FakeGrpc.StatusCode.UNIMPLEMENTED)
        unsupported_statuses = []
        unsupported.status = lambda state, message="": unsupported_statuses.append(message)
        unsupported.notification_stream_loop()
        self.assertFalse(unsupported.stop_event.is_set())
        self.assertIn("status keepalive", unsupported_statuses[0])

    def test_iosurface_notification_fatal_auth_stops_bridge(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"
                UNAUTHENTICATED = "UNAUTHENTICATED"
                PERMISSION_DENIED = "PERMISSION_DENIED"
                INVALID_ARGUMENT = "INVALID_ARGUMENT"

            class RpcError(Exception):
                def code(self):
                    return FakeGrpc.StatusCode.UNAUTHENTICATED

                def details(self):
                    return "credentials rejected"

        class Empty:
            pass

        class Stub:
            def streamNotification(self, *args, **kwargs):
                raise FakeGrpc.RpcError()

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "iosurface"])
        args.metadata = ()
        pb2 = types.SimpleNamespace(
            google_dot_protobuf_dot_empty__pb2=types.SimpleNamespace(Empty=Empty),
        )
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, pb2, None)
        bridge.stub = Stub()
        errors = []
        bridge.error = lambda message: errors.append(message)
        bridge.status = lambda state, message="": None
        bridge.notification_stream_loop()

        self.assertTrue(bridge.stop_event.is_set())
        self.assertEqual(bridge._exit_reason, "fatal_rpc")
        self.assertEqual(len(errors), 1)

    def test_surface_compatibility_command_is_bounded_and_explicit(self) -> None:
        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "iosurface"])
        bridge = runtime_bridge.RuntimeBridge(args, None, None, None)
        for command in ({"enabled": "true"}, {"enabled": True, "fps": 0},
                        {"enabled": True, "fps": 121}, {"enabled": True, "fps": True}):
            with self.assertRaises(runtime_bridge.BridgeProtocolError):
                bridge.configure_surface_compatibility(command)
        bridge.configure_surface_compatibility({"enabled": True, "fps": 120})
        self.assertTrue(bridge.surface_compatibility_enabled)
        bridge.configure_surface_compatibility({"enabled": False, "fps": 4})
        self.assertFalse(bridge.surface_compatibility_enabled)

    def test_metrics_are_opt_in_and_require_an_absolute_path(self) -> None:
        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        self.assertIsNone(args.metrics_path)
        bridge = runtime_bridge.RuntimeBridge(args, None, None, None)
        self.assertIsNone(bridge.metrics)
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                runtime_bridge.parse_args(
                    ["--grpc-port", "8555", "--session", "test-session", "--metrics-path", "metrics.json"]
                )

    def test_metrics_ring_is_bounded_atomic_and_credential_free(self) -> None:
        class SecretRpcError(Exception):
            def code(self):
                return "UNAVAILABLE"

            def details(self):
                return "authorization=super-secret-token"

        with tempfile.TemporaryDirectory() as directory:
            metrics_path = pathlib.Path(directory) / "capture-metrics.json"
            metrics = runtime_bridge.CaptureMetrics(
                str(metrics_path), requested_transport="mmap", requested_fps=240
            )
            for index in range(runtime_bridge.MAX_CAPTURE_METRIC_SAMPLES + 50):
                metrics.record_sample(
                    transport="mmap",
                    capture_rpc_ms=index / 10,
                    metadata_flush_ms=0.02,
                    total_cycle_ms=0.03,
                    frame_emitted=True,
                )
            metrics.record_rpc_failure(SecretRpcError())
            metrics.record_transport_fallback("capture_rpc_error")
            metrics.record_iosurface_keepalive("attempt")
            metrics.record_iosurface_keepalive("success")
            metrics.record_iosurface_keepalive("failure")
            metrics.record_iosurface_notification("start")
            metrics.record_iosurface_notification("message")
            metrics.record_iosurface_notification("failure")
            metrics.record_iosurface_notification("unsupported")
            metrics.record_exit_reason("eof")
            metrics.stop()

            payload = json.loads(metrics_path.read_text(encoding="utf-8"))
            self.assertLessEqual(len(payload["samples"]), runtime_bridge.MAX_CAPTURE_METRIC_SAMPLES)
            self.assertEqual(payload["counters"]["sample_capacity"], runtime_bridge.MAX_CAPTURE_METRIC_SAMPLES)
            self.assertEqual(payload["requested_fps"], 240.0)
            self.assertTrue(payload["transport_fallback"])
            self.assertEqual(payload["counters"]["capture_rpc_failures"], 1)
            self.assertEqual(payload["diagnostics"]["rpc_failure_codes"], {"UNAVAILABLE": 1})
            self.assertEqual(payload["counters"]["iosurface_keepalive_attempts"], 1)
            self.assertEqual(payload["counters"]["iosurface_keepalive_successes"], 1)
            self.assertEqual(payload["counters"]["iosurface_keepalive_failures"], 1)
            self.assertGreater(payload["iosurface_keepalive"]["last_attempt_monotonic_ms"], 0.0)
            self.assertGreater(payload["iosurface_keepalive"]["last_success_monotonic_ms"], 0.0)
            self.assertGreater(payload["iosurface_keepalive"]["last_failure_monotonic_ms"], 0.0)
            self.assertEqual(payload["counters"]["iosurface_notification_starts"], 1)
            self.assertEqual(payload["counters"]["iosurface_notification_messages"], 1)
            self.assertEqual(payload["counters"]["iosurface_notification_failures"], 1)
            self.assertEqual(
                payload["iosurface_notification"],
                {"active": False, "status": "unsupported"},
            )
            self.assertEqual(payload["exit_reason"], "eof")
            serialized = metrics_path.read_text(encoding="utf-8")
            self.assertNotIn("super-secret-token", serialized)
            for sample in payload["samples"]:
                for field in (
                    "time_ms",
                    "capture_rpc_ms",
                    "file_stat_ms",
                    "metadata_flush_ms",
                    "ack_wait_ms",
                    "total_cycle_ms",
                    "idle_wait_ms",
                ):
                    self.assertTrue(math.isfinite(sample[field]))
                    self.assertGreaterEqual(sample[field], 0.0)

    def test_mmap_metrics_capture_stages_and_ack_fallback(self) -> None:
        class FakeGrpc:
            class StatusCode:
                FAILED_PRECONDITION = "FAILED_PRECONDITION"

            class RpcError(Exception):
                pass

        class Format:
            width = 2
            height = 1

        class Image:
            format = Format()
            width = 0
            height = 0
            image = b""
            seq = 9
            timestampUs = 10

        class Stub:
            def getScreenshot(self, request, metadata, timeout):
                return Image()

        with tempfile.TemporaryDirectory() as directory:
            mmap_path = pathlib.Path(directory) / "frame.rgba"
            mmap_path.write_bytes(b"\x00" * 8)
            metrics_path = pathlib.Path(directory) / "capture-metrics.json"
            args = runtime_bridge.parse_args(
                [
                    "--grpc-port",
                    "8555",
                    "--session",
                    "test-session",
                    "--transport",
                    "mmap",
                    "--mmap-path",
                    str(mmap_path),
                    "--mmap-fps",
                    "240",
                    "--metrics-path",
                    str(metrics_path),
                ]
            )
            args.metadata = ()
            bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
            bridge.stub = Stub()
            bridge._mmap_request = lambda: object()
            bridge.status = lambda state, message="": None
            bridge.mmap_frame = lambda image, sequence: None
            bridge.wait_for_frame_ack = lambda sequence: False

            self.assertFalse(bridge.mmap_screenshots())
            self.assertIsNotNone(bridge.metrics)
            assert bridge.metrics is not None
            bridge.metrics.stop()
            payload = json.loads(metrics_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["requested_fps"], 240.0)
            self.assertEqual(payload["observed_transports"], ["mmap"])
            self.assertTrue(payload["transport_fallback"])
            self.assertEqual(payload["counters"]["ack_wait_timeouts"], 1)
            self.assertEqual(payload["counters"]["frame_count"], 1)
            self.assertEqual(len(payload["samples"]), 1)
            sample = payload["samples"][0]
            self.assertEqual(sample["transport"], "mmap")
            self.assertTrue(sample["transport_fallback"])
            self.assertGreaterEqual(sample["capture_rpc_ms"], 0.0)
            self.assertGreaterEqual(sample["file_stat_ms"], 0.0)
            self.assertGreaterEqual(sample["metadata_flush_ms"], 0.0)
            self.assertGreaterEqual(sample["ack_wait_ms"], 0.0)
            self.assertGreaterEqual(sample["total_cycle_ms"], 0.0)
            self.assertGreaterEqual(sample["idle_wait_ms"], 0.0)

    def test_pipe_metrics_are_observed_after_a_transport_fallback(self) -> None:
        class Format:
            width = 1
            height = 1

        class Image:
            format = Format()
            width = 0
            height = 0
            image = b"\x01\x02\x03\xff"
            seq = 1
            timestampUs = 2

        with tempfile.TemporaryDirectory() as directory:
            metrics_path = pathlib.Path(directory) / "capture-metrics.json"
            args = runtime_bridge.parse_args(
                [
                    "--grpc-port",
                    "8555",
                    "--session",
                    "test-session",
                    "--transport",
                    "mmap",
                    "--metrics-path",
                    str(metrics_path),
                ]
            )
            bridge = runtime_bridge.RuntimeBridge(args, None, None, None)
            bridge.write_message = lambda header, payload=b"": None
            assert bridge.metrics is not None
            bridge.metrics.record_transport_fallback("ack_timeout")
            bridge.frame(Image())
            bridge.metrics.stop()
            payload = json.loads(metrics_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["observed_transport"], "pipe")
            self.assertEqual(payload["observed_transports"], ["pipe"])
            self.assertTrue(payload["transport_fallback"])
            self.assertEqual(payload["samples"][0]["transport"], "pipe")

    def test_mmap_rpc_fallback_metrics_redact_error_detail(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"

            class RpcError(Exception):
                def __init__(self):
                    super().__init__("Bearer super-secret-token")

                def code(self):
                    return FakeGrpc.StatusCode.UNAVAILABLE

                def details(self):
                    return "authorization=Bearer super-secret-token"

        class Stub:
            def getScreenshot(self, request, metadata, timeout):
                raise FakeGrpc.RpcError()

        with tempfile.TemporaryDirectory() as directory:
            mmap_path = pathlib.Path(directory) / "frame.rgba"
            mmap_path.write_bytes(b"\x00" * 8)
            metrics_path = pathlib.Path(directory) / "capture-metrics.json"
            args = runtime_bridge.parse_args(
                [
                    "--grpc-port",
                    "8555",
                    "--session",
                    "test-session",
                    "--transport",
                    "mmap",
                    "--mmap-path",
                    str(mmap_path),
                    "--mmap-startup-grace",
                    "0",
                    "--metrics-path",
                    str(metrics_path),
                ]
            )
            args.metadata = ()
            bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
            bridge.stub = Stub()
            bridge._mmap_request = lambda: object()
            bridge.status = lambda state, message="": None
            self.assertFalse(bridge.mmap_screenshots())
            assert bridge.metrics is not None
            bridge.metrics.stop()
            serialized = metrics_path.read_text(encoding="utf-8")
            payload = json.loads(serialized)
            self.assertEqual(payload["counters"]["capture_rpc_failures"], 1)
            self.assertEqual(payload["diagnostics"]["rpc_failure_codes"], {"UNAVAILABLE": 1})
            self.assertNotIn("super-secret-token", serialized)

    def test_bounded_input_queue_coalesces_moves_but_keeps_release(self) -> None:
        commands = runtime_bridge.BoundedInputQueue(capacity=8)
        commands.put({"type": "touch", "touches": [{"identifier": 4, "x": 1, "y": 2, "pressure": 1}]})
        for coordinate in range(20):
            commands.put({"type": "touch", "touches": [{"identifier": 4, "x": coordinate, "y": 2, "pressure": 1}]})
        commands.put({"type": "touch", "touches": [{"identifier": 4, "x": 20, "y": 2, "pressure": 0}]})
        received = [commands.get() for _ in range(3)]
        self.assertEqual(received[0]["touches"][0]["pressure"], 1)
        self.assertEqual(received[1]["touches"][0]["x"], 19)
        self.assertEqual(received[2]["touches"][0]["pressure"], 0)
        self.assertGreater(commands.coalesced_count, 0)

    def test_bounded_input_queue_evicts_motion_before_terminal_records(self) -> None:
        commands = runtime_bridge.BoundedInputQueue(capacity=4)
        commands.put({"type": "touch", "touches": [{"identifier": 1, "x": 1, "y": 1, "pressure": 1}]})
        commands.put({"type": "touch", "touches": [{"identifier": 1, "x": 2, "y": 2, "pressure": 1}]})
        commands.put({"type": "key", "code": 30, "event_type": "keydown"})
        commands.put({"type": "key", "code": 30, "event_type": "keyup"})
        self.assertTrue(commands.put({"type": "wheel", "x": 4, "y": 4, "dx": 1, "dy": 1}))
        received = [commands.get() for _ in range(4)]
        self.assertEqual([item["type"] for item in received], ["touch", "key", "key", "wheel"])
        self.assertEqual([item["event_type"] for item in received[1:3]], ["keydown", "keyup"])
        self.assertGreaterEqual(commands.dropped_motion_count, 1)

    def test_bounded_input_queue_combines_adjacent_wheels_with_a_bound(self) -> None:
        commands = runtime_bridge.BoundedInputQueue(capacity=8)
        commands.put({"type": "wheel", "x": 1, "y": 1, "dx": 2000, "dy": -2000})
        commands.put({"type": "wheel", "x": 2, "y": 2, "dx": 2000, "dy": -2000})
        combined = commands.get()
        self.assertEqual(combined["dx"], 2048)
        self.assertEqual(combined["dy"], -2048)

    def test_front_batch_never_waits_when_terminal_queue_is_full(self) -> None:
        commands = runtime_bridge.BoundedInputQueue(capacity=4)
        for code in range(4):
            self.assertTrue(commands.put({"type": "key", "code": code, "event_type": "keyup"}))
        # Stream fallback runs on the input worker itself. A blocking prepend
        # here would deadlock because this same worker is the only consumer.
        self.assertFalse(
            commands.put_front_batch([{"type": "key", "code": 99, "event_type": "keyup"}])
        )
        self.assertEqual([commands.get()["code"] for _ in range(4)], [0, 1, 2, 3])

    def test_stream_failure_after_prefix_drops_uncertain_keydown_and_releases_once(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def streamInputEvent(self, iterator, metadata):
                next(iterator)  # The server may have executed this prefix.
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNAVAILABLE, "connection reset")

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = Stub()
        bridge._stream_input_messages = lambda command: [object()]
        bridge.status = lambda state, message="": None
        unary = []
        bridge.send_input = lambda command: unary.append(dict(command))

        bridge._send_input_with_transport(
            {"type": "key", "code": 30, "event_type": "keydown", "code_type": "evdev"}
        )

        self.assertEqual(
            unary,
            [{"type": "key", "code": 30, "event_type": "keyup", "code_type": "evdev"}],
        )
        self.assertFalse(any(command.get("event_type") == "keydown" for command in unary))
        self.assertIsNone(bridge.input_queue.get(timeout=0.01))
        self.assertFalse(bridge.stream_input_enabled)

    def test_stream_failure_after_touch_prefix_sends_release_without_replaying_down(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def streamInputEvent(self, iterator, metadata):
                next(iterator)
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNAVAILABLE, "connection reset")

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = Stub()
        bridge._stream_input_messages = lambda command: [object()]
        bridge.status = lambda state, message="": None
        unary = []
        bridge.send_input = lambda command: unary.append(dict(command))
        touch_down = {
            "type": "touch",
            "touches": [{"identifier": 7, "x": 100, "y": 200, "pressure": 1}],
        }

        bridge._send_input_with_transport(touch_down)

        self.assertEqual(len(unary), 1)
        self.assertEqual(unary[0]["type"], "touch")
        self.assertEqual(unary[0]["touches"][0]["identifier"], 7)
        self.assertEqual(unary[0]["touches"][0]["pressure"], 0)
        self.assertIsNone(bridge.input_queue.get(timeout=0.01))

    def test_malformed_stream_touch_disables_stream_and_allows_next_unary_command(self) -> None:
        """A generator conversion error must not reopen the same stream forever."""

        class FakeGrpc:
            class RpcError(Exception):
                pass

        stream_calls = []

        class Stub:
            def streamInputEvent(self, iterator, metadata):
                stream_calls.append(metadata)
                try:
                    next(iterator)
                except StopIteration:
                    # The real stream-unary stub returns normally after the
                    # generator records a unary barrier/protocol error.
                    pass

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = Stub()
        bridge.status = lambda state, message="": None
        errors = []
        bridge.error = lambda message: errors.append(message)
        sent = []

        malformed = {
            "type": "touch",
            "marker": "malformed",
            "touches": [{"identifier": 4, "x": "invalid", "y": 120, "pressure": 1}],
        }
        valid = {"type": "key", "code": 30, "event_type": "keyup", "code_type": "evdev"}

        def stream_messages(command):
            if command.get("marker") == "malformed":
                raise runtime_bridge.BridgeProtocolError("malformed stream touch")
            return [object()]

        def send_unary(command):
            if command.get("marker") == "malformed":
                raise runtime_bridge.BridgeProtocolError("unary malformed touch")
            sent.append(dict(command))

        bridge._stream_input_messages = stream_messages
        bridge.send_input = send_unary
        worker = threading.Thread(target=bridge.input_worker)
        worker.start()
        try:
            self.assertTrue(bridge.input_queue.put(malformed))
            self.assertTrue(bridge.input_queue.put(valid))
            self.assertTrue(_wait_until(lambda: len(sent) == 1, timeout=1.0))
        finally:
            bridge.stop_event.set()
            bridge.input_queue.close()
            worker.join(timeout=1.0)

        self.assertEqual(len(stream_calls), 1)
        self.assertEqual(
            {key: sent[0][key] for key in valid},
            valid,
        )
        self.assertFalse(bridge.stream_input_enabled)
        self.assertTrue(any("unary malformed touch" in message for message in errors))

    def test_stream_failure_filters_dependent_queued_input_but_preserves_unrelated_order(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def streamInputEvent(self, iterator, metadata):
                next(iterator)  # The contact may have reached the guest.
                try:
                    next(iterator)  # Reads the unary text barrier into pending state.
                except StopIteration:
                    pass
                else:
                    raise AssertionError("the unary text barrier should end the stream iterator")
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNAVAILABLE, "connection reset")

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = Stub()
        bridge._stream_input_messages = lambda command: [object()]
        bridge.status = lambda state, message="": None
        unary = []
        bridge.send_input = lambda command: unary.append(dict(command))

        # A non-ASCII text barrier and an unrelated contact must keep their
        # order. The move for ID 7 depends on the uncertain prefix and must
        # be discarded, otherwise it can reassert the contact after recovery.
        self.assertTrue(bridge.input_queue.put({"type": "text", "text": "xin chào"}))
        self.assertTrue(bridge.input_queue.put({
            "type": "touch",
            "touches": [{"identifier": 7, "x": 110, "y": 210, "pressure": 1}],
        }))
        self.assertTrue(bridge.input_queue.put({
            "type": "touch",
            "touches": [{"identifier": 8, "x": 310, "y": 410, "pressure": 1}],
        }))
        self.assertTrue(bridge.input_queue.put({
            "type": "touch",
            "touches": [{"identifier": 9, "x": 0, "y": 0, "pressure": 0}],
        }))

        bridge._send_input_with_transport({
            "type": "touch",
            "touches": [{"identifier": 7, "x": 100, "y": 200, "pressure": 1}],
        })

        self.assertEqual(len(unary), 1)
        self.assertEqual(unary[0]["touches"][0]["identifier"], 7)
        self.assertEqual(unary[0]["touches"][0]["pressure"], 0)
        queued = [bridge.input_queue.get(timeout=0.01) for _ in range(3)]
        self.assertEqual([command["type"] for command in queued], ["text", "touch", "touch"])
        self.assertEqual(queued[1]["touches"][0]["identifier"], 8)
        self.assertEqual(queued[2]["touches"][0]["identifier"], 9)
        self.assertEqual(queued[2]["touches"][0]["pressure"], 0)
        self.assertIsNone(bridge.input_queue.get(timeout=0.01))

    def test_unary_touch_failure_after_prefix_releases_every_affected_id(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stream_input_enabled = False
        bridge.status = lambda state, message="": None
        errors = []
        bridge.error = lambda message: errors.append(message)
        sent = []
        failed_move = False

        def send_input(command):
            nonlocal failed_move
            copied = dict(command)
            copied["touches"] = [dict(point) for point in command.get("touches", [])]
            sent.append(copied)
            positive_ids = {
                int(point["identifier"])
                for point in command.get("touches", [])
                if int(point.get("pressure", 1)) > 0
            }
            if positive_ids == {1, 2} and not failed_move:
                failed_move = True
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNAVAILABLE, "unary reset")

        bridge.send_input = send_input
        worker = threading.Thread(target=bridge.input_worker)
        worker.start()
        try:
            # ID 1 was accepted by the preceding frame. The next full active
            # frame adds ID 2 but fails after the unary request was issued;
            # recovery must release both IDs and must never replay the move.
            self.assertTrue(bridge.input_queue.put({
                "type": "touch",
                "touches": [{"identifier": 1, "x": 10, "y": 20, "pressure": 1}],
            }))
            self.assertTrue(bridge.input_queue.put({
                "type": "touch",
                "touches": [
                    {"identifier": 1, "x": 12, "y": 22, "pressure": 1},
                    {"identifier": 2, "x": 30, "y": 40, "pressure": 1},
                ],
            }))
            self.assertTrue(_wait_until(lambda: len(sent) >= 3, timeout=1.0))
        finally:
            bridge.stop_event.set()
            bridge.input_queue.close()
            worker.join(timeout=1.0)

        self.assertEqual(len(sent), 3)
        self.assertEqual(
            [point["identifier"] for point in sent[0]["touches"]],
            [1],
        )
        self.assertEqual(
            {point["identifier"] for point in sent[1]["touches"]},
            {1, 2},
        )
        self.assertTrue(all(point["pressure"] == 0 for point in sent[2]["touches"]))
        self.assertEqual(
            {point["identifier"] for point in sent[2]["touches"]},
            {1, 2},
        )
        self.assertTrue(any("input RPC failed" in message for message in errors))

    def test_touch_release_recovery_has_a_bounded_retry_budget(self) -> None:
        class FakeGrpc:
            class RpcError(Exception):
                pass

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        attempts = []
        errors = []
        bridge.error = lambda message: errors.append(message)

        def send_input(command):
            attempts.append(dict(command))
            raise FakeGrpc.RpcError("still unavailable")

        bridge.send_input = send_input
        bridge._recover_touch_after_rpc_failure({
            "type": "touch",
            "touches": [{"identifier": 8, "x": 100, "y": 200, "pressure": 1}],
        })

        self.assertEqual(len(attempts), runtime_bridge.MAX_TOUCH_RECOVERY_ATTEMPTS)
        self.assertTrue(all(point["pressure"] == 0 for point in attempts[-1]["touches"]))
        self.assertTrue(any("recovery exhausted" in message for message in errors))

    def test_unimplemented_before_iterator_requeues_once_for_unary_fallback(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def streamInputEvent(self, iterator, metadata):
                # UNIMPLEMENTED can be returned before gRPC asks for a message.
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNIMPLEMENTED, "method missing")

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = Stub()
        bridge._stream_input_messages = lambda command: [object()]
        bridge.status = lambda state, message="": None
        unary = []
        bridge.send_input = lambda command: unary.append(dict(command))
        command = {"type": "key", "code": 30, "event_type": "keyup", "code_type": "evdev"}

        bridge._send_input_with_transport(command)

        requeued = bridge.input_queue.get(timeout=0.01)
        self.assertIsNotNone(requeued)
        self.assertEqual(requeued["code"], 30)
        self.assertEqual(unary, [])
        self.assertFalse(bridge.stream_input_enabled)

    def test_unimplemented_before_touch_iterator_replays_positive_frame(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def streamInputEvent(self, iterator, metadata):
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNIMPLEMENTED, "method missing")

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = Stub()
        bridge._stream_input_messages = lambda command: [object()]
        bridge.status = lambda state, message="": None
        unary = []
        bridge.send_input = lambda command: unary.append(dict(command))
        command = {
            "type": "touch",
            "touches": [{"identifier": 4, "x": 90, "y": 120, "pressure": 1}],
        }

        bridge._send_input_with_transport(command)

        self.assertEqual(unary, [])
        requeued = bridge.input_queue.get(timeout=0.01)
        self.assertIsNotNone(requeued)
        self.assertTrue(requeued["touches"][0]["pressure"] > 0)
        self.assertFalse(bridge.stream_input_enabled)

    def test_transient_before_iterator_drops_positive_frame_without_replay(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNAVAILABLE = "UNAVAILABLE"
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def streamInputEvent(self, iterator, metadata):
                # The transport fails before gRPC requests an iterator item.
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNAVAILABLE, "connection reset")

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = Stub()
        bridge._stream_input_messages = lambda command: [object()]
        statuses = []
        bridge.status = lambda state, message="": statuses.append(message)
        unary = []
        bridge.send_input = lambda command: unary.append(dict(command))

        bridge._send_input_with_transport({
            "type": "touch",
            "touches": [{"identifier": 4, "x": 90, "y": 120, "pressure": 1}],
        })

        self.assertEqual(unary, [])
        self.assertIsNone(bridge.input_queue.get(timeout=0.01))
        self.assertFalse(bridge.stream_input_enabled)
        self.assertIn("no positive input was replayed", statuses[-1])

    def test_missing_stream_binding_keeps_lossless_unary_fallback(self) -> None:
        class FakeGrpc:
            class StatusCode:
                UNIMPLEMENTED = "UNIMPLEMENTED"

            class RpcError(Exception):
                pass

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session"])
        args.metadata = ()
        bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
        bridge.stub = object()  # no streamInputEvent attribute in this binding
        bridge.status = lambda state, message="": None
        command = {
            "type": "touch",
            "touches": [{"identifier": 5, "x": 90, "y": 120, "pressure": 1}],
        }

        bridge._send_input_with_transport(command)

        requeued = bridge.input_queue.get(timeout=0.01)
        self.assertIsNotNone(requeued)
        assert requeued is not None
        self.assertEqual(requeued["touches"][0]["identifier"], 5)
        self.assertGreater(requeued["touches"][0]["pressure"], 0)
        self.assertFalse(bridge.stream_input_enabled)

    def test_bottom_up_rgba_is_flipped(self) -> None:
        # Two rows: emulator order is bottom row first; wire order is top row.
        bottom = bytes([3, 3, 3, 255, 4, 4, 4, 255])
        top = bytes([1, 1, 1, 255, 2, 2, 2, 255])
        self.assertEqual(
            runtime_bridge.bottom_up_to_top_down(bottom + top, 2, 2),
            top + bottom,
        )

    def test_bad_rgba_size_is_rejected(self) -> None:
        with self.assertRaises(runtime_bridge.BridgeProtocolError):
            runtime_bridge.bottom_up_to_top_down(b"\x00", 1, 1)

    def test_mmap_rate_keeps_a_requested_120_hz(self) -> None:
        self.assertEqual(runtime_bridge._bounded_mmap_fps(120), 120.0)
        self.assertEqual(runtime_bridge._bounded_mmap_fps(300), 240.0)

    def test_mmap_deadline_skips_missed_periods_without_a_catch_up_burst(self) -> None:
        interval = 1.0 / 240.0
        first_deadline = runtime_bridge._advance_mmap_deadline(0.0, 0.0, interval)
        self.assertAlmostEqual(first_deadline, interval)

        # The scheduler wakes 2.25 periods late. The next request belongs to
        # the first future slot, rather than to the current wake-up plus one
        # interval and rather than replaying the two missed slots.
        late_now = first_deadline + 2.25 * interval
        next_deadline = runtime_bridge._advance_mmap_deadline(
            first_deadline,
            late_now,
            interval,
        )
        self.assertAlmostEqual(next_deadline, first_deadline + 3.0 * interval)
        self.assertGreater(next_deadline, late_now)

        # A second late wake-up remains phase-anchored to the original
        # timeline; late scheduler returns do not accumulate drift.
        second_late_now = next_deadline + 1.2 * interval
        phase_anchored = runtime_bridge._advance_mmap_deadline(
            next_deadline,
            second_late_now,
            interval,
        )
        self.assertAlmostEqual(phase_anchored, next_deadline + 2.0 * interval)
        self.assertGreater(phase_anchored, second_late_now)

    def test_mmap_deadline_rejects_invalid_clock_values(self) -> None:
        with self.assertRaises(ValueError):
            runtime_bridge._advance_mmap_deadline(float("nan"), 0.0, 0.01)
        with self.assertRaises(ValueError):
            runtime_bridge._advance_mmap_deadline(0.0, float("inf"), 0.01)
        with self.assertRaises(ValueError):
            runtime_bridge._advance_mmap_deadline(0.0, 0.0, 0.0)

    def test_mmap_startup_grace_is_finite(self) -> None:
        self.assertEqual(runtime_bridge.DEFAULT_MMAP_STARTUP_GRACE, 60.0)
        self.assertEqual(runtime_bridge._bounded_mmap_startup_grace(float("inf")), runtime_bridge.DEFAULT_MMAP_STARTUP_GRACE)
        self.assertEqual(runtime_bridge._bounded_mmap_startup_grace(240), runtime_bridge.MAX_MMAP_STARTUP_GRACE)
        self.assertEqual(runtime_bridge._bounded_mmap_startup_retry_delay(float("nan")), runtime_bridge.DEFAULT_MMAP_STARTUP_RETRY_DELAY)

    def test_token_discovery_file_and_directory(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory)
            (path / "pid_111.ini").write_text(
                "grpc.port=8555\ngrpc.token=stale-value\n", encoding="utf-8"
            )
            (path / "emulator-grpc-8554.ini").write_text(
                "grpc.port=8554\ngrpc.token=secret-value\n", encoding="utf-8"
            )
            self.assertEqual(runtime_bridge._read_token(str(path), grpc_port=8554), ("Bearer", "secret-value"))

    def test_explicit_auth_scheme_is_preserved(self) -> None:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8") as token:
            token.write("Bearer bearer-value\n")
            token.flush()
            self.assertEqual(runtime_bridge._read_token(token.name), ("Bearer", "bearer-value"))

    def test_raw_base64_token_padding_is_preserved(self) -> None:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8") as token:
            token.write("dG9rZW4=\n")
            token.flush()
            self.assertEqual(runtime_bridge._read_token(token.name, grpc_port=8554), ("Bearer", "dG9rZW4="))

    def test_mmap_frame_is_metadata_only_and_carries_sequence(self) -> None:
        class Format:
            width = 2
            height = 1

        class Image:
            format = Format()
            width = 0
            height = 0
            seq = 7
            timestampUs = 11

        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session", "--transport", "mmap", "--mmap-path", "/tmp/frame.rgba"])
        bridge = runtime_bridge.RuntimeBridge(args, None, None, None)
        packets = []
        bridge.write_message = lambda header, payload=b"": packets.append((header, payload))
        bridge.mmap_frame(Image(), 3)
        self.assertEqual(len(packets), 1)
        header, payload = packets[0]
        self.assertEqual(payload, b"")
        self.assertEqual(header["transport"], "mmap")
        self.assertEqual(header["seq"], 3)
        self.assertEqual(header["source_seq"], 7)

    def test_frame_ack_wakes_waiter_for_matching_sequence(self) -> None:
        args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "test-session", "--mmap-ack-timeout", "0.5"])
        bridge = runtime_bridge.RuntimeBridge(args, None, None, None)
        result = []

        def wait_for_ack() -> None:
            with bridge.mmap_ack_condition:
                bridge.mmap_pending_sequence = 12
            result.append(bridge.wait_for_frame_ack(12))

        waiter = threading.Thread(target=wait_for_ack)
        waiter.start()
        for _ in range(100):
            with bridge.mmap_ack_condition:
                if bridge.mmap_pending_sequence == 12:
                    break
            threading.Event().wait(0.005)
        bridge.acknowledge_frame({"seq": 12})
        waiter.join(timeout=2)
        self.assertEqual(result, [True])

    def test_mmap_retries_guest_first_frame_precondition_then_acknowledges_frame(self) -> None:
        class FakeGrpc:
            class StatusCode:
                FAILED_PRECONDITION = "FAILED_PRECONDITION"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Format:
            width = 2
            height = 1

        class Image:
            format = Format()
            width = 0
            height = 0
            image = b""
            seq = 9
            timestampUs = 10

        class Stub:
            def __init__(self):
                self.calls = 0

            def getScreenshot(self, request, metadata, timeout):
                self.calls += 1
                if self.calls == 1:
                    raise FakeGrpc.RpcError(
                        FakeGrpc.StatusCode.FAILED_PRECONDITION,
                        "The guest has not posted new frame yet.",
                    )
                return Image()

        with tempfile.TemporaryDirectory() as directory:
            mmap_path = pathlib.Path(directory) / "frame.rgba"
            mmap_path.write_bytes(b"\x00" * 8)
            args = runtime_bridge.parse_args([
                "--grpc-port", "8555", "--session", "test-session",
                "--transport", "mmap", "--mmap-path", str(mmap_path),
                "--mmap-startup-grace", "0.2", "--mmap-startup-retry-delay", "0.01",
            ])
            args.metadata = ()
            bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
            bridge.stub = Stub()
            bridge._mmap_request = lambda: object()
            statuses = []
            bridge.status = lambda state, message="": statuses.append((state, message))
            sequences = []
            bridge.mmap_frame = lambda image, sequence: sequences.append(sequence)

            def acknowledge_and_stop(sequence):
                bridge.stop_event.set()
                return True

            bridge.wait_for_frame_ack = acknowledge_and_stop
            self.assertTrue(bridge.mmap_screenshots())
            self.assertEqual(bridge.stub.calls, 2)
            self.assertEqual(sequences, [1])
            self.assertTrue(any("first display frame" in message for _, message in statuses))
            self.assertFalse(any("using pipe" in message for _, message in statuses))

    def test_mmap_first_frame_precondition_falls_back_at_bounded_deadline(self) -> None:
        class FakeGrpc:
            class StatusCode:
                FAILED_PRECONDITION = "FAILED_PRECONDITION"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def __init__(self):
                self.calls = 0

            def getScreenshot(self, request, metadata, timeout):
                self.calls += 1
                raise FakeGrpc.RpcError(
                    FakeGrpc.StatusCode.FAILED_PRECONDITION,
                    "The guest has not posted new frame yet.",
                )

        with tempfile.TemporaryDirectory() as directory:
            mmap_path = pathlib.Path(directory) / "frame.rgba"
            mmap_path.write_bytes(b"\x00" * 8)
            args = runtime_bridge.parse_args([
                "--grpc-port", "8555", "--session", "test-session",
                "--transport", "mmap", "--mmap-path", str(mmap_path),
                "--mmap-startup-grace", "0.03", "--mmap-startup-retry-delay", "0.005",
            ])
            args.metadata = ()
            bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
            bridge.stub = Stub()
            bridge._mmap_request = lambda: object()
            statuses = []
            bridge.status = lambda state, message="": statuses.append((state, message))
            self.assertFalse(bridge.mmap_screenshots())
            self.assertGreater(bridge.stub.calls, 1)
            self.assertTrue(
                any(
                    "MMAP unavailable; using pipe:" in message
                    and "FAILED_PRECONDITION" in message
                    and "guest has not posted new frame yet" in message
                    for _, message in statuses
                )
            )

    def test_mmap_auth_failure_is_not_retried_during_startup_grace(self) -> None:
        class FakeGrpc:
            class StatusCode:
                FAILED_PRECONDITION = "FAILED_PRECONDITION"
                UNAUTHENTICATED = "UNAUTHENTICATED"

            class RpcError(Exception):
                def __init__(self, code, detail):
                    super().__init__(detail)
                    self._code = code
                    self._detail = detail

                def code(self):
                    return self._code

                def details(self):
                    return self._detail

        class Stub:
            def __init__(self):
                self.calls = 0

            def getScreenshot(self, request, metadata, timeout):
                self.calls += 1
                raise FakeGrpc.RpcError(FakeGrpc.StatusCode.UNAUTHENTICATED, "bad token")

        with tempfile.TemporaryDirectory() as directory:
            mmap_path = pathlib.Path(directory) / "frame.rgba"
            mmap_path.write_bytes(b"\x00" * 8)
            args = runtime_bridge.parse_args([
                "--grpc-port", "8555", "--session", "test-session",
                "--transport", "mmap", "--mmap-path", str(mmap_path),
                "--mmap-startup-grace", "0.2", "--mmap-startup-retry-delay", "0.01",
            ])
            args.metadata = ()
            bridge = runtime_bridge.RuntimeBridge(args, FakeGrpc, None, None)
            bridge.stub = Stub()
            bridge._mmap_request = lambda: object()
            statuses = []
            bridge.status = lambda state, message="": statuses.append((state, message))
            self.assertFalse(bridge.mmap_screenshots())
            self.assertEqual(bridge.stub.calls, 1)
            self.assertIn("UNAUTHENTICATED: bad token", statuses[-1][1])


if __name__ == "__main__":
    unittest.main()
