import importlib.util
import pathlib
import threading
import types
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("runtime_bridge_sensor", ROOT / "runtime_bridge.py")
assert SPEC and SPEC.loader
runtime_bridge = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime_bridge)


class _State:
    @staticmethod
    def Name(value):
        return {0: "OK", -1: "UNKNOWN", -2: "DISABLED", -3: "NO_SERVICE"}[value]


class _ParameterValue:
    def __init__(self, data=None):
        self.data = list(data or [])


class _SensorValue:
    ACCELERATION = 0
    GYROSCOPE = 1
    State = _State

    def __init__(self, target=0, status=0, value=None):
        self.target = target
        self.status = status
        self.value = value if value is not None else _ParameterValue()


class _PB2:
    SensorValue = _SensorValue
    ParameterValue = _ParameterValue


class _Grpc:
    class RpcError(Exception):
        pass


class _Stub:
    def __init__(self, response=None, stop_on_first=False, fail_set_at=None):
        self.response = response or _SensorValue(
            target=_SensorValue.ACCELERATION,
            status=0,
            value=_ParameterValue([0.0, 9.81, 0.0]),
        )
        self.stop_on_first = stop_on_first
        self.fail_set_at = fail_set_at
        self.set_calls = []
        self.get_calls = []
        self.bridge = None

    def setSensor(self, message, **kwargs):
        self.set_calls.append((message, kwargs))
        if self.fail_set_at == len(self.set_calls):
            raise _Grpc.RpcError("setSensor restore failed")
        if self.stop_on_first and len(self.set_calls) == 1:
            self.bridge.stop_event.set()
        return types.SimpleNamespace()

    def getSensor(self, message, **kwargs):
        self.get_calls.append((message, kwargs))
        return self.response


def _bridge(stub):
    args = runtime_bridge.parse_args(["--grpc-port", "8555", "--session", "sensor-test"])
    args.metadata = ()
    bridge = runtime_bridge.RuntimeBridge(args, _Grpc, _PB2, None)
    bridge.stub = stub
    messages = []
    bridge.write_message = lambda header, payload=b"": messages.append(dict(header))
    return bridge, messages


class RuntimeBridgeSensorTests(unittest.TestCase):
    def test_set_sensor_encodes_target_float_vector_and_unit(self):
        bridge, messages = _bridge(_Stub())
        bridge._send_sensor(
            {
                "type": "sensor",
                "operation": "set",
                "request_id": "set-1",
                "sensor": "acceleration",
                "unit": "m/s²",
                "values": [1.5, -2.0, 9.81],
            }
        )

        self.assertEqual(len(bridge.stub.get_calls), 1)
        self.assertEqual(len(bridge.stub.set_calls), 1)
        baseline = bridge.stub.get_calls[0][0]
        self.assertEqual(baseline.target, _SensorValue.ACCELERATION)
        call = bridge.stub.set_calls[0][0]
        self.assertEqual(call.target, _SensorValue.ACCELERATION)
        self.assertEqual(call.value.data, [1.5, -2.0, 9.81])
        self.assertEqual(messages[0]["status"], "ok")
        self.assertEqual(messages[0]["unit"], "m/s²")
        self.assertEqual(messages[0]["values"], [1.5, -2.0, 9.81])

    def test_get_sensor_returns_actual_service_vector(self):
        bridge, messages = _bridge(
            _Stub(_SensorValue(
                target=_SensorValue.GYROSCOPE,
                status=0,
                value=_ParameterValue([0.1, -0.2, 0.3]),
            ))
        )
        bridge._send_sensor(
            {
                "type": "sensor",
                "operation": "get",
                "request_id": "get-1",
                "sensor": "gyroscope",
                "unit": "rad/s",
            }
        )

        call = bridge.stub.get_calls[0][0]
        self.assertEqual(call.target, _SensorValue.GYROSCOPE)
        self.assertEqual(call.value.data, [])
        self.assertEqual(messages[0]["status"], "ok")
        self.assertEqual(messages[0]["values"], [0.1, -0.2, 0.3])
        self.assertEqual(messages[0]["unit"], "rad/s")

    def test_get_sensor_rejects_a_different_service_target(self):
        bridge, _ = _bridge(
            _Stub(_SensorValue(
                target=_SensorValue.ACCELERATION,
                status=0,
                value=_ParameterValue([0.1, -0.2, 0.3]),
            ))
        )
        with self.assertRaises(runtime_bridge.SensorServiceError) as raised:
            bridge._send_sensor(
                {
                    "type": "sensor",
                    "operation": "get",
                    "request_id": "get-target-mismatch",
                    "sensor": "gyroscope",
                    "unit": "rad/s",
                }
            )
        self.assertEqual(raised.exception.code, "MALFORMED_RESPONSE")

    def test_get_sensor_status_is_explicitly_reported(self):
        bridge, messages = _bridge(
            _Stub(_SensorValue(
                target=_SensorValue.ACCELERATION,
                status=-2,
            ))
        )
        command = {
            "type": "sensor",
            "operation": "get",
            "request_id": "get-disabled",
            "sensor": "acceleration",
            "unit": "m/s²",
        }
        with self.assertRaises(runtime_bridge.SensorServiceError) as raised:
            bridge._send_sensor(command)
        self.assertEqual(raised.exception.code, "DISABLED")
        bridge._write_sensor_error(command, raised.exception)
        self.assertEqual(messages[0]["status"], "error")
        self.assertEqual(messages[0]["rpc_code"], "DISABLED")
        self.assertIn("getSensor returned DISABLED", messages[0]["message"])

    def test_no_service_preflight_emits_no_set_sensor(self):
        stub = _Stub(_SensorValue(
            target=_SensorValue.ACCELERATION,
            status=-3,
        ))
        bridge, messages = _bridge(stub)
        command = {
            "type": "sensor",
            "operation": "shake",
            "request_id": "shake-no-service",
            "sensor": "acceleration",
            "unit": "m/s²",
            "values": [2.0, 0.0, 0.0],
            "duration_ms": 20,
            "rate_hz": 60.0,
        }
        with self.assertRaises(runtime_bridge.SensorServiceError) as raised:
            bridge._send_sensor(command)
        self.assertEqual(raised.exception.code, "NO_SERVICE")
        self.assertEqual(stub.set_calls, [])
        bridge._write_sensor_error(command, raised.exception)
        self.assertEqual(messages[0]["status"], "error")
        self.assertEqual(messages[0]["rpc_code"], "NO_SERVICE")

    def test_restore_failure_is_reported_without_success_response(self):
        stub = _Stub(fail_set_at=2)
        bridge, messages = _bridge(stub)
        command = {
            "type": "sensor",
            "operation": "shake",
            "request_id": "shake-restore-failed",
            "sensor": "acceleration",
            "unit": "m/s²",
            "values": [2.0, 0.0, 0.0],
            "duration_ms": 1,
            "rate_hz": 1.0,
        }
        with self.assertRaises(runtime_bridge.SensorRestoreError) as raised:
            bridge._send_sensor(command)
        self.assertEqual(raised.exception.code, "RESTORE_FAILED")
        self.assertIn("could not be restored", raised.exception.message)
        bridge._write_sensor_error(command, raised.exception)
        self.assertEqual(messages[0]["status"], "error")
        self.assertEqual(messages[0]["rpc_code"], "RESTORE_FAILED")
        self.assertNotIn("values", messages[0])

    def test_manual_set_captures_and_restores_session_baseline(self):
        stub = _Stub()
        bridge, messages = _bridge(stub)
        command = {
            "type": "sensor",
            "operation": "set",
            "request_id": "set-persistent",
            "sensor": "acceleration",
            "unit": "m/s²",
            "values": [4.0, 0.0, 0.0],
        }
        bridge._send_sensor(command)
        self.assertEqual(stub.set_calls[0][0].value.data, [4.0, 0.0, 0.0])
        self.assertEqual(bridge.sensor_baselines["acceleration"], [0.0, 9.81, 0.0])
        bridge._restore_sensor_baselines()
        self.assertEqual(stub.set_calls[-1][0].value.data, [0.0, 9.81, 0.0])
        self.assertEqual(bridge.sensor_baselines, {})
        self.assertEqual(messages[0]["status"], "ok")

    def test_sensor_vector_rejects_nonfinite_and_out_of_bound_values(self):
        bridge, _ = _bridge(_Stub())
        for values in ([float("nan"), 0.0, 0.0], [float("inf"), 0.0, 0.0]):
            with self.assertRaises(runtime_bridge.BridgeProtocolError):
                bridge._send_sensor(
                    {
                        "type": "sensor",
                        "operation": "set",
                        "request_id": "bad",
                        "sensor": "acceleration",
                        "values": values,
                    }
                )
        with self.assertRaises(runtime_bridge.BridgeProtocolError):
            bridge._send_sensor(
                {
                    "type": "sensor",
                    "operation": "set",
                    "request_id": "too-large",
                    "sensor": "gyroscope",
                    "values": [runtime_bridge.MAX_GYROSCOPE_COMPONENT + 0.01, 0.0, 0.0],
                }
            )
        self.assertEqual(bridge.stub.set_calls, [])

    def test_bounded_shake_restores_preexisting_gravity_vector(self):
        stub = _Stub()
        bridge, messages = _bridge(stub)
        bridge._send_sensor(
            {
                "type": "sensor",
                "operation": "shake",
                "request_id": "shake-1",
                "sensor": "acceleration",
                "unit": "m/s²",
                "values": [12.0, 0.0, -4.0],
                "duration_ms": 20,
                "rate_hz": 100.0,
            }
        )

        self.assertEqual(len(stub.set_calls), 3)
        self.assertEqual(stub.set_calls[0][0].value.data, [12.0, 0.0, -4.0])
        self.assertEqual(stub.set_calls[1][0].value.data, [12.0, 0.0, -4.0])
        self.assertEqual(stub.set_calls[-1][0].value.data, [0.0, 9.81, 0.0])
        self.assertEqual(messages[0]["status"], "ok")
        self.assertEqual(messages[0]["values"], [0.0, 9.81, 0.0])
        self.assertIn("restored its pre-pulse value", messages[0]["message"])

    def test_stop_event_interrupts_shake_and_restores_preexisting_gravity_vector(self):
        stub = _Stub(stop_on_first=True)
        bridge, messages = _bridge(stub)
        stub.bridge = bridge
        bridge._send_sensor(
            {
                "type": "sensor",
                "operation": "shake",
                "request_id": "shake-stop",
                "sensor": "acceleration",
                "values": [3.0, 0.0, 0.0],
                "duration_ms": 500,
                "rate_hz": 120.0,
            }
        )

        self.assertEqual(len(stub.set_calls), 2)
        self.assertEqual(stub.set_calls[-1][0].value.data, [0.0, 9.81, 0.0])
        self.assertEqual(messages, [])

    def test_sensor_commands_remain_ordered_in_bounded_queue(self):
        queue = runtime_bridge.BoundedInputQueue(capacity=4)
        first = {
            "type": "sensor",
            "operation": "set",
            "request_id": "first",
            "sensor": "acceleration",
            "values": [1.0, 0.0, 0.0],
        }
        second = dict(first, request_id="second", values=[2.0, 0.0, 0.0])
        self.assertTrue(queue.put(first))
        self.assertTrue(queue.put(second))
        self.assertEqual(queue.get()["request_id"], "first")
        self.assertEqual(queue.get()["request_id"], "second")

    def test_sensor_pulse_worker_does_not_block_ordered_touch_writer(self):
        bridge, _ = _bridge(_Stub())
        sensor_started = threading.Event()
        release_sensor = threading.Event()
        touch_sent = threading.Event()

        def slow_sensor(command):
            sensor_started.set()
            release_sensor.wait(timeout=1.0)

        def ordered_input(command):
            if command.get("type") == "touch":
                touch_sent.set()

        bridge._send_sensor = slow_sensor
        bridge._send_input_with_transport = ordered_input
        sensor_thread = threading.Thread(target=bridge.sensor_worker)
        sensor_thread.start()
        bridge.send_input(
            {
                "type": "sensor",
                "operation": "shake",
                "request_id": "shake-latency",
                "sensor": "acceleration",
                "values": [2.0, 0.0, 0.0],
                "duration_ms": 500,
                "rate_hz": 120.0,
            }
        )
        self.assertTrue(sensor_started.wait(timeout=1.0))

        input_thread = threading.Thread(target=bridge.input_worker)
        input_thread.start()
        bridge.input_queue.put(
            {
                "type": "touch",
                "display": 0,
                "touches": [{"identifier": 1, "x": 10, "y": 20, "pressure": 0}],
            }
        )
        self.assertTrue(
            touch_sent.wait(timeout=0.5),
            "touch delivery waited for the bounded sensor operation",
        )

        bridge.stop_event.set()
        bridge.input_queue.close()
        release_sensor.set()
        bridge.sensor_queue.put_nowait(None)
        input_thread.join(timeout=1.0)
        sensor_thread.join(timeout=1.0)
        self.assertFalse(input_thread.is_alive())
        self.assertFalse(sensor_thread.is_alive())

    def test_sensor_enqueue_after_stop_reports_cancellation_without_rpc(self):
        bridge, messages = _bridge(_Stub())
        bridge.stop_event.set()
        accepted = bridge._queue_sensor_command(
            {
                "type": "sensor",
                "operation": "set",
                "request_id": "set-after-stop",
                "sensor": "acceleration",
                "unit": "m/s²",
                "values": [1.0, 0.0, 0.0],
            }
        )

        self.assertFalse(accepted)
        self.assertEqual(bridge.sensor_queue.qsize(), 0)
        self.assertEqual(messages[0]["status"], "error")
        self.assertEqual(messages[0]["rpc_code"], "CANCELLED")
        self.assertEqual(bridge.stub.set_calls, [])

    def test_sensor_worker_preserves_sensor_fifo_order(self):
        bridge, _ = _bridge(_Stub())
        processed = []
        processed_all = threading.Event()

        def record_sensor(command):
            processed.append(command["request_id"])
            if len(processed) == 2:
                processed_all.set()

        bridge._send_sensor = record_sensor
        sensor_thread = threading.Thread(target=bridge.sensor_worker)
        sensor_thread.start()
        for request_id, values in (("sensor-first", [1.0, 0.0, 0.0]), ("sensor-second", [2.0, 0.0, 0.0])):
            bridge.send_input(
                {
                    "type": "sensor",
                    "operation": "set",
                    "request_id": request_id,
                    "sensor": "acceleration",
                    "unit": "m/s²",
                    "values": values,
                }
            )

        self.assertTrue(processed_all.wait(timeout=1.0))
        bridge.stop_event.set()
        bridge.sensor_queue.put_nowait(None)
        sensor_thread.join(timeout=1.0)
        self.assertEqual(processed, ["sensor-first", "sensor-second"])
        self.assertFalse(sensor_thread.is_alive())


if __name__ == "__main__":
    unittest.main()
