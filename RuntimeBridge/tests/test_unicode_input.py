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
    Evdev = 1
    keydown = 2
    keypress = 3
    keyup = 4

    def __init__(self, **fields):
        self.__dict__.update(fields)


class _ClipData:
    def __init__(self, *, text: str):
        self.text = text


class _FakeStub:
    def __init__(self):
        self.calls = []

    def setClipboard(self, message, **kwargs):
        self.calls.append(("setClipboard", message, kwargs))

    def sendKey(self, message, **kwargs):
        self.calls.append(("sendKey", message, kwargs))


def _bridge():
    args = runtime_bridge.parse_args(["--grpc-port", "8555", "--transport", "pipe"])
    args.metadata = ()
    pb2 = types.SimpleNamespace(KeyboardEvent=_KeyboardEvent, ClipData=_ClipData)
    bridge = runtime_bridge.RuntimeBridge(args, None, pb2, None)
    stub = _FakeStub()
    bridge.stub = stub
    return bridge, stub


class UnicodeInputContractTests(unittest.TestCase):
    def test_unicode_uses_utf8_clipboard_then_ordered_ctrl_v(self):
        bridge, stub = _bridge()
        value = "NFC: Chào | NFD: Cha\u0300o | CJK: 你好"

        bridge.send_input({"type": "text", "text": value})

        self.assertEqual([call[0] for call in stub.calls], [
            "setClipboard",
            "sendKey",
            "sendKey",
            "sendKey",
        ])
        clipboard = stub.calls[0][1]
        self.assertEqual(clipboard.text, value)
        self.assertEqual(clipboard.text.encode("utf-8"), value.encode("utf-8"))
        self.assertIn("\u0300", value)
        self.assertIn("你好", value)

        key_events = [call[1] for call in stub.calls[1:]]
        self.assertEqual([event.keyCode for event in key_events], [29, 47, 29])
        self.assertEqual([event.eventType for event in key_events], [
            _KeyboardEvent.keydown,
            _KeyboardEvent.keypress,
            _KeyboardEvent.keyup,
        ])
        self.assertTrue(all(not hasattr(event, "text") for event in key_events))
        self.assertFalse(bridge._streamable({"type": "text", "text": value}))
        with self.assertRaises(runtime_bridge.BridgeProtocolError):
            bridge._stream_input_messages({"type": "text", "text": value})

    def test_ascii_remains_keyboard_text_control_route(self):
        bridge, stub = _bridge()

        bridge.send_input({"type": "text", "text": "hello"})

        self.assertEqual([call[0] for call in stub.calls], ["sendKey"])
        self.assertEqual(stub.calls[0][1].text, "hello")
        self.assertFalse(hasattr(stub.calls[0][1], "keyCode"))
        self.assertTrue(bridge._streamable({"type": "text", "text": "hello"}))


if __name__ == "__main__":
    unittest.main()
