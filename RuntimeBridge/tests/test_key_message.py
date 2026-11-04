import importlib.util
import pathlib
import types
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("runtime_bridge", ROOT / "runtime_bridge.py")
assert SPEC and SPEC.loader
runtime_bridge = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime_bridge)


class _KeyboardEvent:
    Usb = 0
    Evdev = 1
    XKB = 2
    Win = 3
    Mac = 4

    keydown = 0
    keyup = 1
    keypress = 2

    def __init__(self, **fields):
        self.__dict__.update(fields)


def _bridge():
    bridge = object.__new__(runtime_bridge.RuntimeBridge)
    bridge.pb2 = types.SimpleNamespace(KeyboardEvent=_KeyboardEvent)
    return bridge


class KeyMessageBoundaryTests(unittest.TestCase):
    def test_explicit_mac_zero_becomes_evdev_a_for_each_phase_and_alias(self):
        bridge = _bridge()
        phases = {
            "keydown": _KeyboardEvent.keydown,
            "keypress": _KeyboardEvent.keypress,
            "keyup": _KeyboardEvent.keyup,
        }

        for code_type in ("mac", "Mac"):
            for event_type, expected_phase in phases.items():
                with self.subTest(code_type=code_type, event_type=event_type):
                    message = bridge._key_message({
                        "code": 0,
                        "code_type": code_type,
                        "event_type": event_type,
                    })
                    self.assertEqual(message.codeType, _KeyboardEvent.Evdev)
                    self.assertEqual(message.keyCode, runtime_bridge.MAC_ZERO_EVDEV_KEYCODE)
                    self.assertEqual(message.eventType, expected_phase)

    def test_other_numeric_codes_and_code_type_aliases_are_unchanged(self):
        bridge = _bridge()
        cases = (
            ("Mac", 59, _KeyboardEvent.Mac, 59),
            ("mac", 59, _KeyboardEvent.Mac, 59),
            ("Evdev", 0, _KeyboardEvent.Evdev, 0),
            ("evdev", 0, _KeyboardEvent.Evdev, 0),
        )

        for code_type, code, expected_type, expected_code in cases:
            with self.subTest(code_type=code_type, code=code):
                message = bridge._key_message({
                    "code": code,
                    "code_type": code_type,
                    "event_type": "keypress",
                })
                self.assertEqual(message.codeType, expected_type)
                self.assertEqual(message.keyCode, expected_code)
                self.assertEqual(message.eventType, _KeyboardEvent.keypress)

        # The compatibility default remains bounded to the existing Mac route;
        # only an explicit Mac code_type opts into the wire workaround.
        default_message = bridge._key_message({"code": 0, "event_type": "keypress"})
        self.assertEqual(default_message.codeType, _KeyboardEvent.Mac)
        self.assertEqual(default_message.keyCode, 0)


if __name__ == "__main__":
    unittest.main()
