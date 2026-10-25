from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts/package-meomeo-system.py"


def load_packager():
    spec = importlib.util.spec_from_file_location("package_meomeo_system_hash_contract", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SystemUISourceContractHashTests(unittest.TestCase):
    def test_bound_systemui_helpers_and_patches_match_tracked_bytes(self) -> None:
        module = load_packager()
        bindings = (
            (
                "battery helper",
                REPO / module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256,
            ),
            (
                "battery patch",
                REPO / module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE,
                module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256,
            ),
            (
                "compact QS helper",
                REPO / module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
            ),
            (
                "compact QS patch",
                REPO / module.SYSTEMUI_COMPACT_QS_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_PATCH_SHA256,
            ),
            (
                "compact notification-width helper",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256,
            ),
            (
                "compact notification-width patch",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256,
            ),
        )
        for label, path, expected in bindings:
            self.assertTrue(path.is_file(), f"missing {label}: {path}")
            observed = hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertEqual(observed, expected, f"{label} hash is not bound to its source")


if __name__ == "__main__":
    unittest.main()
