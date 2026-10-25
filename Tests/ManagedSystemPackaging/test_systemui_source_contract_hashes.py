from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import re
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts/package-meomeo-system.py"
BUILD_SCRIPT = REPO / "Scripts/build-android-guest.sh"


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
            (
                "compact notification-scroll helper",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256,
            ),
            (
                "compact notification-scroll patch",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256,
            ),
        )
        for label, path, expected in bindings:
            self.assertTrue(path.is_file(), f"missing {label}: {path}")
            observed = hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertEqual(observed, expected, f"{label} hash is not bound to its source")

    def test_build_shell_binds_current_and_legacy_battery_contracts(self) -> None:
        text = BUILD_SCRIPT.read_text(encoding="utf-8")

        def assignment(name: str) -> str:
            match = re.search(rf'^%s="([^"]+)"$' % re.escape(name), text, re.MULTILINE)
            self.assertIsNotNone(match, f"missing build-shell assignment: {name}")
            return match.group(1)  # type: ignore[union-attr]

        current_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp.patch"
        current_helper = REPO / "GuestOS/systemui/apply-statusbar-battery-patch.py"
        legacy_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp-legacy.patch"
        self.assertEqual(
            hashlib.sha256(current_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(current_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(legacy_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_EXPECTED_SHA256"),
        )
        width_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-width.patch"
        width_helper = REPO / "GuestOS/systemui/apply-compact-notification-width-patch.py"
        self.assertEqual(
            hashlib.sha256(width_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(width_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        scroll_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-scroll.patch"
        scroll_helper = REPO / "GuestOS/systemui/apply-compact-notification-scroll-patch.py"
        self.assertEqual(
            hashlib.sha256(scroll_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(scroll_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        self.assertIn("--legacy-patch \"$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH\"", text)
        self.assertIn('== "migrated_from_legacy"', text)

    def test_scroll_patch_precedes_overlay_resource_validation(self) -> None:
        """The scroll patch declares the resource consumed by the overlay."""
        text = BUILD_SCRIPT.read_text(encoding="utf-8")
        patch_apply = text.index("SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_INFO=")
        overlay_validation = text.index(
            'python3 "${REPO_ROOT}/GuestOS/systemui/validate-overlay.py"'
        )
        self.assertLess(
            patch_apply,
            overlay_validation,
            "the source resource must exist before overlay resource validation",
        )


if __name__ == "__main__":
    unittest.main()
