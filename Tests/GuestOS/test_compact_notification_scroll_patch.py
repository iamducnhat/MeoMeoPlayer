from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-compact-notification-scroll-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-scroll.patch"
ALGORITHM_FIXTURE = ROOT / "Tests/GuestOS/fixtures/StackScrollAlgorithm.android-16.0.0_r4.java"
CONFIG_FIXTURE = ROOT / "Tests/GuestOS/fixtures/SystemUI-config.android-16.0.0_r4.xml"


def load_helper():
    spec = importlib.util.spec_from_file_location(
        "systemui_compact_notification_scroll_patch", HELPER
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the compact notification-scroll patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def create_fixture(root: Path, *, modify_config: bool = False) -> tuple[Path, dict[Path, Path]]:
    project = root / "frameworks/base"
    sources = {
        Path(
            "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
            "StackScrollAlgorithm.java"
        ): ALGORITHM_FIXTURE,
        Path("packages/SystemUI/res/values/config.xml"): CONFIG_FIXTURE,
    }
    for relative, fixture in sources.items():
        destination = project / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(fixture, destination)
    subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
    subprocess.run(
        ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
        check=True,
    )
    subprocess.run(
        ["git", "-C", str(project), "config", "user.name", "Pinned AOSP fixture"],
        check=True,
    )
    subprocess.run(["git", "-C", str(project), "add", "."], check=True)
    subprocess.run(["git", "-C", str(project), "commit", "-q", "-m", "r4 fixture"], check=True)
    if modify_config:
        config = project / Path("packages/SystemUI/res/values/config.xml")
        config.write_text(
            config.read_text(encoding="utf-8").replace(
                'name="config_skinnyNotifsInLandscape">true',
                'name="config_skinnyNotifsInLandscape">false',
            ),
            encoding="utf-8",
        )
    return project, {relative: project / relative for relative in sources}


class CompactNotificationScrollPatchTests(unittest.TestCase):
    def test_patch_payload_pins_native_budget_policy(self) -> None:
        helper = load_helper()
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), helper.PATCH_SHA256)
        payload = PATCH.read_text(encoding="utf-8")
        self.assertIn("config_compact_notification_scroll", payload)
        self.assertIn("getMinHeight(true", payload)
        self.assertIn("compactNotificationScroll", payload)
        self.assertIn("hide the shelf", payload)
        self.assertIn("--fuzz=0", HELPER.read_text(encoding="utf-8"))
        self.assertEqual(
            hashlib.sha256(ALGORITHM_FIXTURE.read_bytes()).hexdigest(),
            helper.SOURCE_BEFORE_SHA256[
                Path(
                    "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
                    "StackScrollAlgorithm.java"
                )
            ],
        )
        self.assertEqual(
            hashlib.sha256(CONFIG_FIXTURE.read_bytes()).hexdigest(),
            helper.SOURCE_BEFORE_SHA256[Path("packages/SystemUI/res/values/config.xml")],
        )

    def test_policy_applies_only_to_steady_expanded_shade(self) -> None:
        helper_source = HELPER.read_text(encoding="utf-8")
        payload = PATCH.read_text(encoding="utf-8")
        guard_start = payload.index("+        if (!mCompactNotificationScroll")
        first_row = payload.index("+        ExpandableNotificationRow firstRow", guard_start)
        for guard in (
            "!ambientState.isShadeExpanded()",
            "ambientState.isOnKeyguard()",
            "ambientState.isDozing()",
            "ambientState.isExpansionChanging()",
        ):
            guard_position = payload.index(guard, guard_start)
            self.assertLess(guard_position, first_row, guard)
        self.assertIn('"activation_state": "expanded_shade_only"', helper_source)
        for state in ("collapsed_shade", "keyguard", "dozing", "expansion_changing"):
            self.assertIn(f'"{state}"', helper_source)

    def test_exact_fixture_applies_and_resumes(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-scroll-") as raw:
            root = Path(raw)
            project, sources = create_fixture(root)
            fixture_revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = fixture_revision
                receipt = root / "receipt.json"
                first = helper.apply_patch(root, receipt, PATCH)
                second = helper.apply_patch(root, receipt, PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertEqual(first["status"], "applied")
            self.assertEqual(second["status"], "already_applied")
            for relative, source in sources.items():
                self.assertEqual(
                    hashlib.sha256(source.read_bytes()).hexdigest(),
                    helper.SOURCE_AFTER_SHA256[relative],
                )
            self.assertEqual(receipt.stat().st_mode & 0o777, 0o600)

    def test_unknown_partial_state_is_rejected_before_mutation(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-compact-notification-scroll-reject-") as raw:
            root = Path(raw)
            project, sources = create_fixture(root, modify_config=True)
            fixture_revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = fixture_revision
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, root / "receipt.json", PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertNotEqual(
                hashlib.sha256(
                    sources[Path("packages/SystemUI/res/values/config.xml")].read_bytes()
                ).hexdigest(),
                helper.SOURCE_AFTER_SHA256[Path("packages/SystemUI/res/values/config.xml")],
            )
            self.assertFalse((root / "receipt.json").exists())


if __name__ == "__main__":
    unittest.main()
