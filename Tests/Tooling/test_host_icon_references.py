import importlib.util
import pathlib
import unittest


SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "Scripts/check-host-icon-references.py"
SPEC = importlib.util.spec_from_file_location("host_icon_references", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class HostIconReferenceTests(unittest.TestCase):
    def test_rejects_names_that_caused_runtime_view_assertions(self):
        source = 'MeoIcon("star-fill")\nMeoLabel("More", icon: "dots-three")'
        self.assertEqual(
            MODULE.unknown_references(source, {"dots-three-circle"}),
            [(1, "star-fill"), (2, "dots-three")],
        )

    def test_accepts_registered_names_and_normalized_spelling(self):
        source = 'MeoIcon("game-controller")\nMeoLabel("More", icon: "dots.three.circle")'
        self.assertEqual(MODULE.unknown_references(source, {"game-controller", "dots-three-circle"}), [])

    def test_dynamic_values_are_outside_the_literal_check(self):
        self.assertEqual(MODULE.unknown_references('MeoIcon(tool.icon)\nMeoLabel(title, icon: iconName)', set()), [])


if __name__ == "__main__":
    unittest.main()
