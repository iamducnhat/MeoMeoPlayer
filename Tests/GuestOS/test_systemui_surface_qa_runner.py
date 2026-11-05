#!/usr/bin/env python3
"""Offline contract tests for the native SystemUI surface QA harness."""

from __future__ import annotations

import importlib.util
import contextlib
import io
import json
import pathlib
import sys
import tempfile
import unittest
from unittest import mock
import zlib


ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts/run-guest-systemui-surface-qa.py"
SPEC = importlib.util.spec_from_file_location("systemui_surface_qa", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


def xml(*nodes: str) -> bytes:
    return (
        '<hierarchy rotation="0">'
        + "".join(nodes)
        + "</hierarchy>"
    ).encode()


def valid_png(width: int = 2, height: int = 2) -> bytes:
    """Return a complete tiny PNG for failure-evidence tests."""
    signature = b"\x89PNG\r\n\x1a\n"

    def chunk(kind: bytes, payload: bytes) -> bytes:
        return (
            len(payload).to_bytes(4, "big") + kind + payload
            + (zlib.crc32(kind + payload) & 0xFFFFFFFF).to_bytes(4, "big")
        )

    ihdr = width.to_bytes(4, "big") + height.to_bytes(4, "big") + b"\x08\x06\x00\x00\x00"
    idat = zlib.compress(b"\x00\x00\x00\x00")
    return signature + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def node(package: str, *, text: str = "", content_desc: str = "",
         bounds: str = "[10,10][110,80]", visible: str = "true",
         enabled: str = "true", clickable: str = "false",
         include_visibility: bool = True, resource_id: str = "",
         class_name: str = "", scrollable: str = "false") -> str:
    visibility = f' visible-to-user="{visible}"' if include_visibility else ""
    resource = f' resource-id="{resource_id}"' if resource_id else ""
    class_attribute = f' class="{class_name}"' if class_name else ""
    return (
        f'<node package="{package}" text="{text}" content-desc="{content_desc}" '
        f'bounds="{bounds}"{visibility}{resource}{class_attribute} '
        f'scrollable="{scrollable}" enabled="{enabled}" '
        f'clickable="{clickable}" />'
    )


def component_window(component: str) -> str:
    return f"mCurrentFocus=Window{{aa u0 {component}}}\n"


def activity_dump(component: str, uid: int) -> str:
    app_id = uid - 10000 if uid >= 10000 else uid
    return (
        f"topResumedActivity=ActivityRecord{{aa u0 {component} t1}}\n"
        f"  app=ProcessRecord{{bb 1234:owned/u0a{app_id}}}\n"
    )


def volume_window_dump(*, focus: str = "dev.meomeoplayer.home/.MainActivity",
                       identity: str = "Window{def u0 VolumeDialog}",
                       has_surface: str = "true", ready: str = "true",
                       visible: str = "true", type_value: str = "2020",
                       owner_uid: str | None = "10121",
                       owner_package: str | None = "com.android.systemui",
                       owner_session: str = "Session{vol 967:u0a10121}",
                       session_package: str = "com.android.systemui") -> str:
    owner = ""
    if owner_uid is not None:
        owner += f"\n  mOwnerUid={owner_uid}"
    package = "" if owner_package is None else f"\n  package={owner_package}"
    return (
        f"mCurrentFocus=Window{{aa u0 {focus}}}\n"
        "WINDOW MANAGER SESSIONS\n"
        f"  Session {owner_session}:\n"
        f"    mPackageName={session_package}\n"
        "WINDOW MANAGER WINDOWS\n"
        f"Window #3 {identity}:\n"
        f"  mSession={owner_session}\n"
        f"  mAttrs={{(0,0)(fillxfill) sim={{adjust=pan}} ty={type_value} fl=0x0}}"
        f"{owner}{package}\n"
        f"  mHasSurface={has_surface} isReadyForDisplay()={ready}\n"
        f"  isVisible={visible}\n"
    )


def power_window_dump(*, focus: str = "GlobalActionsDialogLite",
                      identity: str = "Window{ga u0 GlobalActionsDialogLite}",
                      has_surface: str = "true", ready: str = "true",
                      visible: str = "true", owner_uid: str | None = "10121",
                      owner_package: str | None = "com.android.systemui",
                      owner_session: str = "Session{ga 967:u0a10121}",
                      session_package: str = "com.android.systemui") -> str:
    owner = "" if owner_uid is None else f"\n  mOwnerUid={owner_uid}"
    package = "" if owner_package is None else f" package={owner_package}"
    return (
        f"mCurrentFocus=Window{{ga u0 {focus}}}\n"
        "WINDOW MANAGER SESSIONS\n"
        f"  Session {owner_session}:\n"
        f"    mPackageName={session_package}\n"
        "WINDOW MANAGER WINDOWS\n"
        f"Window #2 {identity}:\n"
        f"  mSession={owner_session}\n"
        f"  mAttrs={{(0,0)(fillxfill) sim={{adjust=pan}} ty=2022 fl=0x0}}"
        f"{owner}{package}\n"
        f"  mHasSurface={has_surface} isReadyForDisplay()={ready}\n"
        f"  isVisible={visible}\n"
    )


def power_hierarchy(*, root_package: str = "com.android.systemui",
                    action_package: str = "com.android.systemui",
                    action_bounds: str = "[704,327][896,573]",
                    action_enabled: str = "true",
                    label_enabled: str = "true",
                    direct_label: bool = False) -> bytes:
    label = (
        f'<node package="{action_package}" text="Power off" '
        'resource-id="android:id/message" bounds="[704,535][896,573]" '
        'visible-to-user="true" scrollable="false" '
        f'enabled="{label_enabled}" clickable="false" />'
    )
    action = label if direct_label else (
        f'<node package="{action_package}" class="android.widget.LinearLayout" '
        f'bounds="{action_bounds}" visible-to-user="true" '
        f'enabled="{action_enabled}" clickable="true" scrollable="false">'
        f"{label}</node>"
    )
    return xml(
        f'<node package="{root_package}" class="android.widget.FrameLayout" '
        'bounds="[0,0][1600,900]" visible-to-user="true" '
        'enabled="true" clickable="false" scrollable="false">'
        f'<node package="{root_package}" class="android.widget.LinearLayout" '
        'resource-id="com.android.systemui:id/global_actions_view" '
        'bounds="[416,279][1184,621]" visible-to-user="true" '
        'enabled="true" clickable="true" scrollable="false">'
        f"{action}</node></node>"
    )


def title_only_focus_dump(*, visible: str = "true", ready: str = "true",
                          has_surface: str = "true",
                          session_package: str = "com.android.systemui",
                          window_package: str = "com.android.systemui",
                          owner_uid: str = "10121",
                          duplicate: bool = False) -> str:
    session = "Session{shade 967:u0a10121}"
    window = (
        "Window #2 Window{shade u0 NotificationShade}:\n"
        f"  mSession={session}\n"
        f"  mOwnerUid={owner_uid} package={window_package}\n"
        f"  mHasSurface={has_surface} isReadyForDisplay()={ready}\n"
        f"  isVisible={visible}\n"
    )
    return (
        "mCurrentFocus=Window{shade u0 NotificationShade}\n"
        "WINDOW MANAGER SESSIONS\n"
        f"  Session {session}:\n"
        f"    numWindow=1 mCanAddInternalSystemWindow=true mPackageName={session_package}\n"
        "WINDOW MANAGER WINDOWS\n"
        + window
        + (window if duplicate else "")
    )


def permission_scroll_hierarchy(action_bounds: str) -> bytes:
    """Minimal native GrantPermissionsActivity hierarchy for scroll tests."""
    return xml(
        '<node package="com.android.permissioncontroller" bounds="[0,0][1600,900]">'
        '<node package="com.android.permissioncontroller" bounds="[160,96][1440,900]" '
        'class="android.widget.ScrollView" scrollable="true">'
        '<node package="com.android.permissioncontroller" bounds="[160,96][1440,900]" '
        'resource-id="com.android.permissioncontroller:id/grant_dialog" '
        'class="android.widget.LinearLayout">'
        f'<node package="com.android.permissioncontroller" '
        'text="Allow MeoMeo SystemUI Probe" clickable="true" '
        f'bounds="{action_bounds}" />'
        '</node></node></node>'
    )


class SystemUISurfaceQARunnerTests(unittest.TestCase):
    def test_ui_dump_retries_one_transient_non_xml_hierarchy(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.remote_prefix = "/data/local/tmp/meomeo-systemui-surface-qa/test"
        with tempfile.TemporaryDirectory() as temporary_output:
            runner.output = pathlib.Path(temporary_output)
            runner.report = {}
            shell_calls: list[tuple[tuple[str, ...], str]] = []
            bytes_values = iter((b"", b'<hierarchy rotation="0" />'))

            def shell(*args: str, **kwargs: object) -> str:
                shell_calls.append((args, str(kwargs.get("label", ""))))
                return ""

            runner.shell = shell
            runner.shell_bytes = lambda *_args, **_kwargs: next(bytes_values)
            with mock.patch.object(MODULE.time, "sleep", lambda _seconds: None):
                observed = runner.ui_dump("poll-home-transient")

            self.assertEqual(observed, b'<hierarchy rotation="0" />')
            dump_labels = [label for _args, label in shell_calls if label.startswith("ui-dump:")]
            self.assertEqual(dump_labels, ["ui-dump:poll-home-transient"] * 2)
            rejections = runner.report["ui_dump_rejections"]
            self.assertEqual(len(rejections), 1)
            rejection = rejections[0]
            self.assertEqual(rejection["attempt"], 1)
            self.assertEqual(rejection["full_bytes"], 0)
            self.assertEqual(rejection["retained_bytes"], 0)
            self.assertFalse(rejection["truncated"])
            self.assertEqual(rejection["sha256"], MODULE.hashlib.sha256(b"").hexdigest())
            self.assertEqual(pathlib.Path(rejection["path"]).read_bytes(), b"")

    def test_ui_dump_keeps_persistent_non_xml_failure_bounded(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.remote_prefix = "/data/local/tmp/meomeo-systemui-surface-qa/test"
        dump_count = 0
        payload = b"ERROR: hierarchy not ready\n" + b"x" * (
            MODULE.MAX_UI_DUMP_DIAGNOSTIC_BYTES + 137
        )

        def shell(*args: str, **_kwargs: object) -> str:
            nonlocal dump_count
            if args[:2] == ("uiautomator", "dump"):
                dump_count += 1
            return ""

        with tempfile.TemporaryDirectory() as temporary_output:
            runner.output = pathlib.Path(temporary_output)
            runner.report = {}
            runner.shell = shell
            runner.shell_bytes = lambda *_args, **_kwargs: payload
            with mock.patch.object(MODULE.time, "sleep", lambda _seconds: None):
                with self.assertRaisesRegex(
                    MODULE.SurfaceError,
                    r"UiAutomator dump is not XML for poll-home-persistent after 2 attempts",
                ):
                    runner.ui_dump("poll-home-persistent")
            self.assertEqual(dump_count, MODULE.UI_DUMP_ATTEMPTS)
            rejections = runner.report["ui_dump_rejections"]
            self.assertEqual(len(rejections), MODULE.UI_DUMP_ATTEMPTS)
            expected_hash = MODULE.hashlib.sha256(payload).hexdigest()
            for index, rejection in enumerate(rejections, start=1):
                self.assertEqual(rejection["attempt"], index)
                self.assertEqual(rejection["full_bytes"], len(payload))
                self.assertEqual(
                    rejection["retained_bytes"], MODULE.MAX_UI_DUMP_DIAGNOSTIC_BYTES,
                )
                self.assertEqual(rejection["sha256"], expected_hash)
                self.assertTrue(rejection["truncated"])
                retained_path = pathlib.Path(rejection["path"])
                self.assertEqual(retained_path.read_bytes(), payload[:MODULE.MAX_UI_DUMP_DIAGNOSTIC_BYTES])
                self.assertEqual(retained_path.stat().st_size, MODULE.MAX_UI_DUMP_DIAGNOSTIC_BYTES)
            self.assertNotEqual(rejections[0]["path"], rejections[1]["path"])

    def test_run_profile_records_initial_home_semantic_failure_before_rethrow(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        profile = MODULE.Profile("baseline-320-font1", 320, "1.0")
        calls: list[tuple[str, object]] = []

        runner.set_profile = lambda selected: calls.append(("set-profile", selected))

        def fail_home() -> None:
            raise MODULE.SurfaceError("surface home did not reach semantic readiness")

        runner.home = fail_home
        runner.record_failure = lambda selected, surface, error: calls.append(
            ("record-failure", (selected, surface, error)),
        )

        with self.assertRaisesRegex(
            MODULE.SurfaceError, "surface home did not reach semantic readiness",
        ):
            runner.run_profile(profile)

        self.assertEqual(calls[0], ("set-profile", profile))
        self.assertEqual(calls[1][0], "record-failure")
        selected, surface, error = calls[1][1]
        self.assertEqual(selected, profile)
        self.assertEqual(surface, "home")
        self.assertIsInstance(error, MODULE.SurfaceError)

    def test_probe_install_allowlist_binds_exact_artifact_without_replacement(self) -> None:
        path = "/private/qa/MeoMeoSystemUIProbe-source-recovery.apk"
        allowed = MODULE.GuestQA._mutation_is_allowlisted
        self.assertTrue(allowed(["install", "--no-streaming", path],
                                "install-probe", "/owned", install_path=path))
        self.assertFalse(allowed(["install", "--no-streaming", path],
                                 "install-probe", "/owned"))
        self.assertFalse(allowed(["install", "-r", path],
                                 "install-probe", "/owned", install_path=path))
        self.assertFalse(allowed(["install", "--no-streaming", "/other.apk"],
                                 "install-probe", "/owned", install_path=path))

    def test_probe_start_allowlist_accepts_only_exact_owned_component(self) -> None:
        allowed = MODULE.GuestQA._mutation_is_allowlisted
        exact = ["shell", "am", "start", "-W", "-n", MODULE.ACTIVITY]
        self.assertTrue(allowed(exact, "start-probe", "/owned"))
        edge_exact = exact + [
            "--es", MODULE.EDGE_NAVIGATION_MODE_EXTRA, MODULE.EDGE_NAVIGATION_MODE_VALUE,
        ]
        self.assertTrue(allowed(edge_exact, "start-probe-edge", "/owned"))
        self.assertFalse(allowed(edge_exact, "start-probe", "/owned"))
        self.assertFalse(allowed(
            exact + ["--es", MODULE.EDGE_NAVIGATION_MODE_EXTRA, "other"],
            "start-probe-edge", "/owned",
        ))
        self.assertFalse(allowed(exact + ["--es", "extra", "value"], "start-probe", "/owned"))
        self.assertFalse(allowed(exact[:-1] + ["another.package/.MainActivity"], "start-probe", "/owned"))
        self.assertTrue(allowed(
            ["shell", "am", "force-stop", MODULE.PACKAGE], "force-stop-probe", "/owned",
        ))
        self.assertFalse(allowed(
            ["shell", "am", "force-stop", "com.example.other"],
            "force-stop-probe", "/owned",
        ))

    def test_probe_launch_resets_owned_scroll_state_before_start(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        calls = []

        def fake_adb(args, **kwargs):
            calls.append((list(args), dict(kwargs)))
            return None

        runner.adb = fake_adb
        runner.wait_for_probe_surface = lambda name: (
            b"<hierarchy />", "window", "activity", object()
        )

        result = runner.launch_probe()

        self.assertEqual(result[:2], (b"<hierarchy />", "window"))
        self.assertEqual(
            [call[0] for call in calls],
            [
                ["shell", "am", "force-stop", MODULE.PACKAGE],
                ["shell", "am", "start", "-W", "-n", MODULE.ACTIVITY],
            ],
        )
        self.assertEqual(calls[0][1]["label"], "force-stop-probe")
        self.assertTrue(calls[0][1]["mutate"])
        self.assertEqual(calls[1][1]["label"], "start-probe")
        self.assertEqual(calls[1][1]["timeout"], 20)

    def test_edge_probe_launch_selects_explicit_non_scrollable_mode(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        calls = []

        def fake_adb(args, **kwargs):
            calls.append((list(args), dict(kwargs)))
            return None

        runner.adb = fake_adb
        runner.wait_for_edge_navigation_surface = lambda name: (
            b"<hierarchy />", "window", "activity"
        )
        result = runner.launch_probe(edge_navigation=True)

        self.assertEqual(result, (b"<hierarchy />", "window", "activity"))
        self.assertEqual(
            [call[0] for call in calls],
            [
                ["shell", "am", "force-stop", MODULE.PACKAGE],
                [
                    "shell", "am", "start", "-W", "-n", MODULE.ACTIVITY,
                    "--es", MODULE.EDGE_NAVIGATION_MODE_EXTRA,
                    MODULE.EDGE_NAVIGATION_MODE_VALUE,
                ],
            ],
        )
        self.assertEqual(calls[1][1]["label"], "start-probe-edge")

    def test_permission_parser_uses_only_selected_user_explicit_grants(self) -> None:
        dump = (
            f"Package [{MODULE.PACKAGE}] (ab):\n"
            "  requested permissions:\n    android.permission.CAMERA\n"
            "  User 0: installed=true\n    runtime permissions:\n"
            "      android.permission.CAMERA: granted=false, flags=[]\n"
            "  User 10: installed=true\n    runtime permissions:\n"
            "      android.permission.CAMERA: granted=true, flags=[]\n"
        )
        self.assertEqual(MODULE.parse_probe_permission(dump, "android.permission.CAMERA", 0), "denied")
        self.assertEqual(MODULE.parse_probe_permission(dump, "android.permission.CAMERA", 10), "granted")
        self.assertEqual(MODULE.parse_probe_permission(dump, "android.permission.POST_NOTIFICATIONS", 0), "unknown")
        self.assertEqual(MODULE.parse_probe_permission(dump, "android.permission.CAMERA", 11), "unknown")
        self.assertEqual(MODULE.parse_probe_permission("Unable to find package: probe", "android.permission.CAMERA", 0), "not_installed")
        self.assertEqual(MODULE.parse_probe_permission("Unknown command: check-permission", "android.permission.CAMERA", 0), "unknown")

    def test_runtime_grants_ignore_android16_queries_user_records(self) -> None:
        dump = (
            f"  Package [{MODULE.PACKAGE}] (143ed67):\n"
            "    User 0: installed=true\n      runtime permissions:\n"
            "        android.permission.POST_NOTIFICATIONS: granted=true, flags=[]\n"
            "Queries:\n  queryable via interaction:\n    User 0:\n"
            "      android.permission.POST_NOTIFICATIONS: granted=false, flags=[]\n"
        )
        self.assertEqual(MODULE.parse_probe_permission(dump, "android.permission.POST_NOTIFICATIONS", 0), "granted")
        self.assertEqual(MODULE.parse_probe_permission(dump.replace("granted=true", "granted=false"), "android.permission.POST_NOTIFICATIONS", 0), "denied")
        no_grant = dump.replace("        android.permission.POST_NOTIFICATIONS: granted=true, flags=[]\n", "")
        self.assertEqual(MODULE.parse_probe_permission(no_grant, "android.permission.POST_NOTIFICATIONS", 0), "unknown")

    def test_density_parser_distinguishes_override_and_physical_values(self) -> None:
        self.assertEqual(
            MODULE.parse_density("Physical density: 420\nOverride density: 640\n"),
            (640, 420),
        )
        self.assertEqual(MODULE.parse_density("Physical density: 420\n"), (None, 420))

    def test_density_parser_refuses_incomplete_physical_value(self) -> None:
        override, physical = MODULE.parse_density("Override density: 640\n")
        self.assertEqual(override, 640)
        self.assertIsNone(physical)

    def test_default_density_profile_settles_without_redundant_override(self) -> None:
        class FakeQA:
            def __init__(self):
                self.mutations = []
            def adb(self, args, **kwargs):
                self.mutations.append(args)
            def shell(self, *args, **kwargs):
                return "Physical density: 320\n" if args == ("wm", "density") else "1.00\n"
        qa = FakeQA()
        MODULE.GuestQA.set_profile(qa, MODULE.Profile("baseline", 320, "1.0"))
        self.assertEqual(len(qa.mutations), 2)

    def test_android16_full_window_dump_exposes_home_focus(self) -> None:
        full = "  mCurrentFocus=Window{3875610 u0 dev.meomeoplayer.home/dev.meomeoplayer.home.MainActivity}\n"
        self.assertEqual(MODULE.focused_package(full), "dev.meomeoplayer.home")
        self.assertIsNone(MODULE.focused_package("  mTopFocusedDisplayId=0\n"))

    def test_title_only_focus_requires_exact_ready_window_and_session_owner(self) -> None:
        self.assertEqual(
            MODULE.focused_package(title_only_focus_dump()),
            "com.android.systemui",
        )
        for field in ("visible", "ready", "has_surface"):
            with self.subTest(field=field):
                self.assertIsNone(
                    MODULE.focused_package(title_only_focus_dump(**{field: "false"}))
                )
        self.assertIsNone(
            MODULE.focused_package(title_only_focus_dump(session_package="com.example.other"))
        )
        self.assertIsNone(
            MODULE.focused_package(title_only_focus_dump(window_package="com.example.other"))
        )
        self.assertIsNone(
            MODULE.focused_package(title_only_focus_dump(duplicate=True))
        )

    def test_power_state_parser_is_fail_closed(self) -> None:
        self.assertTrue(MODULE.parse_interactive("mInteractive=true"))
        self.assertFalse(MODULE.parse_interactive("mInteractive=false"))
        self.assertIsNone(MODULE.parse_interactive("PowerManager state unavailable"))

    def test_android16_global_wakefulness_ignores_nested_session_history(self) -> None:
        dump = (
            "POWER MANAGER (dumpsys power)\n\nPower Manager State:\n"
            "  mWakefulness=Awake\n  mHalInteractiveModeEnabled=true\n\n"
            "Display Power: controller\nmWakefulness=1\n"
            "Wakefulness Session Observer:\n  Power Group 0:\n"
            "    mIsInteractive: false\n"
        )
        self.assertTrue(MODULE.parse_interactive(dump))
        self.assertFalse(MODULE.parse_interactive(dump.replace("=Awake", "=Asleep")))
        self.assertTrue(MODULE.parse_interactive(dump.replace("=Awake", "=Dreaming")))
        self.assertFalse(MODULE.parse_interactive(dump.replace("=Awake", "=Dozing")))

    def test_global_power_parser_rejects_ambiguous_or_unknown_state(self) -> None:
        for value in ["Unknown", "1", ""]:
            self.assertIsNone(MODULE.parse_interactive(
                "Power Manager State:\n  mWakefulness=" + value + "\n"))
        self.assertIsNone(MODULE.parse_interactive(
            "Power Manager State:\n  mWakefulness=Awake\n  mInteractive=false\n"))
        self.assertIsNone(MODULE.parse_interactive(
            "Power Manager State:\n  mWakefulness=Awake\n  mWakefulness=Asleep\n"))
        self.assertIsNone(MODULE.parse_interactive(
            "Wakefulness Session Observer:\n    mIsInteractive: false\n"))

    def test_keyguard_parser_requires_an_unambiguous_authoritative_state(self) -> None:
        self.assertTrue(MODULE.parse_keyguard_showing(
            "mKeyguardShowing=true\n", "KeyguardShowing=true\n"
        ))
        self.assertFalse(MODULE.parse_keyguard_showing(
            "isKeyguardShowing=false\n"
        ))
        self.assertIsNone(MODULE.parse_keyguard_showing("KeyguardShowing=true\n", "mKeyguardShowing=false\n"))
        self.assertIsNone(MODULE.parse_keyguard_showing("Power Manager State:\n"))

    def test_long_press_power_policy_parser_is_fail_closed(self) -> None:
        self.assertEqual(
            MODULE.parse_long_press_power_behavior(
                "mLongPressOnPowerBehavior=LONG_PRESS_POWER_ASSISTANT\n"
            ),
            "LONG_PRESS_POWER_ASSISTANT",
        )
        self.assertEqual(
            MODULE.parse_long_press_power_behavior(
                "mLongPressOnPowerBehavior=LONG_PRESS_POWER_GLOBAL_ACTIONS\n"
            ),
            "LONG_PRESS_POWER_GLOBAL_ACTIONS",
        )
        self.assertIsNone(MODULE.parse_long_press_power_behavior("mLongPressOnPowerBehavior=\n"))
        self.assertIsNone(MODULE.parse_long_press_power_behavior(
            "mLongPressOnPowerBehavior=LONG_PRESS_POWER_ASSISTANT\n"
            "mLongPressOnPowerBehavior=LONG_PRESS_POWER_GLOBAL_ACTIONS\n"
        ))

    def test_bounds_parser_requires_positive_rectangular_bounds(self) -> None:
        self.assertEqual(MODULE.parse_bounds("[10,20][110,80]"), (10, 20, 110, 80))
        self.assertIsNone(MODULE.parse_bounds("[10,20][10,80]"))
        self.assertIsNone(MODULE.parse_bounds("not-bounds"))

    def test_volume_overlay_accepts_non_focusable_native_window(self) -> None:
        match = MODULE.volume_overlay_acceptance(volume_window_dump())
        self.assertEqual(match.identity, "Window{def u0 VolumeDialog}")
        self.assertEqual(match.focused_package, "dev.meomeoplayer.home")
        self.assertEqual(match.type_value, MODULE.VOLUME_OVERLAY_TYPE)
        self.assertEqual(match.owner_uid, 10121)
        self.assertEqual(match.owner_package, "com.android.systemui")
        self.assertEqual(match.owner_session_package, "com.android.systemui")

    def test_volume_overlay_accepts_symbolic_aosp_window_type(self) -> None:
        match = MODULE.volume_overlay_acceptance(
            volume_window_dump(type_value="VOLUME_OVERLAY")
        )
        self.assertIsNone(match.type_value)
        self.assertEqual(match.type_name, "VOLUME_OVERLAY")

    def test_volume_overlay_rejects_systemui_focus_instead_of_faking_focus(self) -> None:
        with self.assertRaisesRegex(MODULE.SurfaceError, "underlying focus"):
            MODULE.volume_overlay_acceptance(
                volume_window_dump(focus="com.android.systemui/.SystemUI")
            )

    def test_volume_overlay_requires_exact_visible_ready_surface_window(self) -> None:
        for field, value in (("has_surface", "false"), ("ready", "false"), ("visible", "false")):
            with self.subTest(field=field):
                with self.assertRaises(MODULE.SurfaceError):
                    MODULE.volume_overlay_acceptance(volume_window_dump(**{field: value}))

        with self.assertRaisesRegex(MODULE.SurfaceError, "exact VolumeDialog"):
            MODULE.volume_overlay_acceptance(
                volume_window_dump(identity="Window{def u0 OtherDialog}")
            )

    def test_volume_overlay_validates_optional_type_and_system_owner_fields(self) -> None:
        with self.assertRaisesRegex(MODULE.SurfaceError, "window type"):
            MODULE.volume_overlay_acceptance(volume_window_dump(type_value="2000"))
        with self.assertRaisesRegex(MODULE.SurfaceError, "owner UID"):
            MODULE.volume_overlay_acceptance(volume_window_dump(owner_uid="10234"))
        with self.assertRaisesRegex(MODULE.SurfaceError, "owner package"):
            MODULE.volume_overlay_acceptance(
                volume_window_dump(owner_package="com.example.other")
            )

        # A visible title is not ownership evidence when the exact type,
        # owner UID, or session package is absent.  Failing closed prevents a
        # stale/foreign VolumeDialog from being accepted.
        with self.assertRaisesRegex(MODULE.SurfaceError, "window type"):
            MODULE.volume_overlay_acceptance(volume_window_dump(type_value=""))
        with self.assertRaisesRegex(MODULE.SurfaceError, "owner UID"):
            MODULE.volume_overlay_acceptance(volume_window_dump(owner_uid=None))
        with self.assertRaisesRegex(MODULE.SurfaceError, "session"):
            MODULE.volume_overlay_acceptance(volume_window_dump(session_package="com.example.other"))

    def test_volume_overlay_identity_must_survive_png_bracket(self) -> None:
        before = MODULE.volume_overlay_acceptance(volume_window_dump())
        after = MODULE.volume_overlay_acceptance(
            volume_window_dump(identity="Window{ghi u0 VolumeDialog}")
        )
        self.assertNotEqual(before.identity, after.identity)

    def test_power_global_actions_resolves_label_through_native_action_ancestor(self) -> None:
        match = MODULE.power_global_actions_acceptance(
            power_window_dump(), power_hierarchy(), density=320,
        )
        self.assertEqual(match.package, "com.android.systemui")
        self.assertEqual(match.label, "Power off")
        self.assertEqual(match.bounds, (704, 327, 896, 573))
        self.assertEqual(match.label_bounds, (704, 535, 896, 573))
        self.assertEqual(match.root_resource_id, "com.android.systemui:id/global_actions_view")
        self.assertEqual(match.root_bounds, (416, 279, 1184, 621))
        self.assertEqual(match.minimum_target_px, 96)
        self.assertEqual(match.focused_window, "Window{ga u0 GlobalActionsDialogLite}")

    def test_power_global_actions_rejects_foreign_action_owner(self) -> None:
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.power_global_actions_acceptance(
                power_window_dump(),
                power_hierarchy(action_package="com.example.foreign"),
                density=320,
            )

    def test_power_global_actions_rejects_clipped_action_ancestor(self) -> None:
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.power_global_actions_acceptance(
                power_window_dump(),
                power_hierarchy(action_bounds="[704,327][896,700]"),
                density=320,
            )

    def test_power_global_actions_rejects_disabled_action_ancestor(self) -> None:
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.power_global_actions_acceptance(
                power_window_dump(),
                power_hierarchy(action_enabled="false"),
                density=320,
            )

    def test_power_global_actions_rejects_oversized_root_as_button(self) -> None:
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.power_global_actions_acceptance(
                power_window_dump(), power_hierarchy(direct_label=True), density=320,
            )

    def test_background_probe_text_does_not_pass_systemui_acceptance(self) -> None:
        window = "mCurrentFocus=Window{aa u0 com.android.systemui/.SystemUI}"
        hierarchy = xml(node(
            MODULE.PACKAGE, text="MeoMeo SystemUI Probe",
            bounds="[0,0][500,200]",
        ))
        spec = MODULE.SurfaceSpec(
            frozenset(MODULE.SYSTEM_UI_PACKAGES),
            frozenset(MODULE.SYSTEM_UI_PACKAGES),
            ("MeoMeo SystemUI Probe",),
        )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(window, hierarchy, spec)

    def test_stale_permission_node_is_rejected_when_focus_is_probe(self) -> None:
        window = f"mCurrentFocus=Window{{aa u0 {MODULE.PACKAGE}/.MainActivity}}"
        hierarchy = xml(node(
            "com.android.permissioncontroller", text="Allow", clickable="true",
        ))
        spec = MODULE.SurfaceSpec(
            frozenset(MODULE.PERMISSION_PACKAGES),
            frozenset(MODULE.PERMISSION_PACKAGES),
            ("Allow",),
            clickable=True,
        )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(window, hierarchy, spec)

    def test_permission_acceptance_requires_visible_enabled_clickable_node(self) -> None:
        window = "mCurrentFocus=Window{aa u0 com.android.permissioncontroller/.PermissionActivity}"
        hidden = xml(node(
            "com.android.permissioncontroller", text="Allow",
            visible="false", clickable="true",
        ))
        spec = MODULE.SurfaceSpec(
            frozenset(MODULE.PERMISSION_PACKAGES),
            frozenset(MODULE.PERMISSION_PACKAGES),
            ("Allow",),
            clickable=True,
        )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(window, hidden, spec)

        valid = xml(node(
            "com.android.permissioncontroller", text="Allow", clickable="true",
        ))
        match = MODULE.semantic_acceptance(window, valid, spec)
        self.assertEqual(match.label, "Allow")
        self.assertTrue(match.clickable)
        self.assertTrue(match.enabled)

    def test_real_uiautomator_fixture_accepts_absent_visible_to_user(self) -> None:
        fixture = ROOT / "Tests/GuestOS/fixtures/systemui-home-640-font2.xml"
        hierarchy = fixture.read_bytes()
        self.assertNotIn(b"visible-to-user", hierarchy)
        window = "mCurrentFocus=Window{aa u0 dev.meomeoplayer.home/.MainActivity}"
        match = MODULE.semantic_acceptance(window, hierarchy, MODULE.HOME_SURFACE_SPEC)
        self.assertEqual(match.package, "dev.meomeoplayer.home")
        self.assertIn("Files", match.label)

    def test_absent_visibility_uses_bounds_and_explicit_false_is_rejected(self) -> None:
        window = "mCurrentFocus=Window{aa u0 dev.meomeoplayer.home/.MainActivity}"
        absent = xml(node(
            "dev.meomeoplayer.home", text="Files", include_visibility=False,
        ))
        spec = MODULE.SurfaceSpec(
            frozenset({"dev.meomeoplayer.home"}),
            frozenset({"dev.meomeoplayer.home"}), ("Files",),
        )
        self.assertEqual(MODULE.semantic_acceptance(window, absent, spec).label, "Files")
        explicit_false = xml(node(
            "dev.meomeoplayer.home", text="Files", visible="false",
        ))
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(window, explicit_false, spec)

    def test_semantic_node_outside_producer_viewport_is_rejected(self) -> None:
        window = "mCurrentFocus=Window{aa u0 dev.meomeoplayer.home/.MainActivity}"
        hierarchy = xml(
            node("dev.meomeoplayer.home", bounds="[0,0][100,100]"),
            node("dev.meomeoplayer.home", text="Files", bounds="[200,200][300,300]",
                 include_visibility=False),
        )
        spec = MODULE.SurfaceSpec(
            frozenset({"dev.meomeoplayer.home"}),
            frozenset({"dev.meomeoplayer.home"}), ("Files",),
        )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(window, hierarchy, spec)

    def test_semantic_node_must_be_fully_contained_and_match_focused_package(self) -> None:
        spec = MODULE.SurfaceSpec(
            frozenset({"dev.meomeoplayer.home"}),
            frozenset({"dev.meomeoplayer.home"}), ("Files",),
        )
        partial = xml(
            node("dev.meomeoplayer.home", bounds="[0,0][100,100]"),
            node("dev.meomeoplayer.home", text="Files", bounds="[99,99][200,200]",
                 include_visibility=False),
        )
        window = "mCurrentFocus=Window{aa u0 dev.meomeoplayer.home/.MainActivity}"
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(window, partial, spec)

        wrong_focus = "mCurrentFocus=Window{aa u0 com.android.systemui/.StatusBar}"
        valid_bounds = xml(node("dev.meomeoplayer.home", text="Files"))
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(wrong_focus, valid_bounds, spec)

    def test_home_never_accepts_systemui_as_the_focused_package(self) -> None:
        hierarchy = xml(node("dev.meomeoplayer.home", text="Files"))
        window = "mCurrentFocus=Window{aa u0 com.android.systemui/.SystemUI}"
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.semantic_acceptance(window, hierarchy, MODULE.HOME_SURFACE_SPEC)

    def test_permission_surface_requires_owned_caller_context(self) -> None:
        valid = (
            "mResumedActivity: ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t12}\n"
            "  packageName=com.android.permissioncontroller\n"
            "  launchedFromUid=10234\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
            "  intent={act=android.content.pm.action.REQUEST_PERMISSIONS "
            "pkg=com.android.permissioncontroller}\n"
        )
        stale = (
            "mResumedActivity: ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t12}\n"
            "  launchedFromUid=10234\n"
            "  launchedFromPackage=com.example.other\n"
        )
        historical_only = (
            "mResumedActivity: ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t12}\n"
            "  launchedFromUid=10234\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
            "Task history:\n"
            "  ActivityRecord{bb u0 com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity}\n"
            "    launchedFromUid=10234\n"
            "    launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
        )
        self.assertTrue(MODULE.permission_dialog_attributed_to_probe(valid, 10234))
        self.assertFalse(MODULE.permission_dialog_attributed_to_probe(valid, 10235))
        self.assertFalse(MODULE.permission_dialog_attributed_to_probe(stale, 10234))
        self.assertFalse(MODULE.permission_dialog_attributed_to_probe(historical_only, 10235))

    def test_permission_dialog_requires_native_probe_label(self) -> None:
        absent = xml(node(
            "com.android.permissioncontroller", text="Allow", clickable="true",
        ))
        present = xml(
            node("com.android.permissioncontroller", text=MODULE.PROBE_LABEL),
            node("com.android.permissioncontroller", text="Allow", clickable="true"),
        )
        self.assertFalse(MODULE.permission_dialog_has_probe_label(absent))
        self.assertTrue(MODULE.permission_dialog_has_probe_label(present))

    def test_notification_empty_evidence_requires_real_empty_stack(self) -> None:
        hierarchy = xml(
            node("com.android.systemui", bounds="[0,0][100,100]"),
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/notification_stack_scroller" '
            'text="" content-desc="" bounds="[0,0][100,100]" enabled="true" />',
        )
        self.assertTrue(MODULE.notification_empty_evidence(hierarchy))
        with_row = xml(
            node("com.android.systemui", bounds="[0,0][100,100]"),
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/notification_stack_scroller" '
            'text="" content-desc="" bounds="[0,0][100,100]" enabled="true">'
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/expandableNotificationRow" '
            'text="" content-desc="" bounds="[1,1][50,50]" enabled="true" />'
            '</node>',
        )
        self.assertFalse(MODULE.notification_empty_evidence(with_row))

    def test_notification_stack_accepts_existing_root_and_serial_rows(self) -> None:
        hierarchy = xml(
            '<node package="com.android.systemui" bounds="[0,0][1600,900]">'
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/notification_stack_scroller" '
            'bounds="[0,64][1600,836]" enabled="true">'
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/expandableNotificationRow" '
            'text="MeoMeo Root is active" bounds="[0,80][1600,300]" enabled="true" />'
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/expandableNotificationRow" '
            'text="Performance is impacted" bounds="[0,300][1600,520]" enabled="true" />'
            '</node></node>'
        )
        match = MODULE.notification_stack_acceptance(
            title_only_focus_dump(), hierarchy,
        )
        self.assertEqual(match.focused_package, "com.android.systemui")
        self.assertEqual(len(match.visible_row_bounds), 2)
        self.assertFalse(MODULE.notification_empty_evidence(hierarchy))

    def test_notification_stack_rejects_foreign_or_escaped_rows(self) -> None:
        hierarchy = xml(
            '<node package="com.android.systemui" bounds="[0,0][1600,900]">'
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/notification_stack_scroller" '
            'bounds="[0,64][1600,400]" enabled="true" />'
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/expandableNotificationRow" '
            'bounds="[0,500][1600,700]" enabled="true" />'
            '</node>'
        )
        with self.assertRaisesRegex(MODULE.SurfaceError, "escaped"):
            MODULE.notification_stack_acceptance(title_only_focus_dump(), hierarchy)
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.notification_stack_acceptance(
                component_window("dev.meomeoplayer.home/.MainActivity"), hierarchy,
            )

    def test_notification_inventory_is_conditional_and_fail_closed(self) -> None:
        self.assertEqual(
            MODULE.notification_inventory("NotificationManager: no active records")['status'],
            "empty",
        )
        inventory = MODULE.notification_inventory(
            "NotificationRecord(0x01: pkg=dev.meomeoplayer.root user=UserHandle{0})\n"
            "  channelId=root_watcher\n  id=4101\n"
            "StatusBarNotification(pkg=dev.meomeoplayer.serial id=12)\n"
        )
        self.assertEqual(inventory["status"], "nonempty")
        self.assertEqual(inventory["record_count"], 2)
        self.assertEqual(
            MODULE.notification_inventory("framework output without a record marker")["status"],
            "unknown",
        )

    def test_notification_surface_evidence_requires_stack_row_and_probe_label(self) -> None:
        hierarchy = xml(
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/notification_stack_scroller" '
            'bounds="[0,0][320,400]" enabled="true">'
            '<node package="com.android.systemui" resource-id="com.android.systemui:id/expandableNotificationRow" '
            'bounds="[8,40][312,180]" enabled="true">'
            '<node package="com.android.systemui" text="MeoMeo SystemUI Probe" '
            'bounds="[24,64][280,112]" enabled="true" />'
            '</node>'
            '</node>'
        )
        self.assertTrue(MODULE.notification_surface_evidence(
            hierarchy, (MODULE.PROBE_LABEL,)
        ))
        self.assertFalse(MODULE.notification_surface_evidence(
            hierarchy.replace(b"MeoMeo SystemUI Probe", b"Other app"),
            (MODULE.PROBE_LABEL,),
        ))
        self.assertFalse(MODULE.notification_surface_evidence(
            hierarchy.replace(b"expandableNotificationRow", b"otherRow"),
            (MODULE.PROBE_LABEL,),
        ))

    def test_media_carousel_acceptance_uses_native_qs_carousel_without_row(self) -> None:
        hierarchy = xml(
            '<node package="com.android.systemui" bounds="[0,0][1600,900]">'
            + node(
                "com.android.systemui", bounds="[808,81][1568,351]",
                resource_id="com.android.systemui:id/media_carousel_scroller",
                class_name="android.widget.HorizontalScrollView",
            ).replace(" />", ">"
            )
            + node(
                "com.android.systemui", bounds="[808,81][1568,351]",
                resource_id="com.android.systemui:id/media_carousel",
                class_name="android.widget.LinearLayout",
            ).replace(" />", ">"
            )
            + node(
                "com.android.systemui",
                content_desc=MODULE.MEDIA_CONTENT_DESCRIPTION,
                bounds="[808,81][1568,351]",
                resource_id="com.android.systemui:id/qs_media_controls",
                class_name="android.view.ViewGroup", clickable="true",
            )
            + node(
                "com.android.systemui", text=MODULE.MEDIA_TITLE,
                bounds="[840,238][1200,281]",
                resource_id="com.android.systemui:id/header_title",
                class_name="android.widget.TextView",
            )
            + "</node></node></node>"
        )
        match = MODULE.media_carousel_acceptance(
            component_window("com.android.systemui/.SystemUI"), hierarchy,
        )
        self.assertEqual(match.title, MODULE.MEDIA_TITLE)
        self.assertEqual(match.semantic_match.bounds, (808, 81, 1568, 351))

    def test_media_carousel_rejects_wrong_owner_or_title_even_when_visible(self) -> None:
        hierarchy = xml(
            '<node package="com.android.systemui" bounds="[0,0][1600,900]">'
            + node(
                "com.android.systemui", bounds="[808,81][1568,351]",
                resource_id="com.android.systemui:id/media_carousel_scroller",
                class_name="android.widget.HorizontalScrollView",
            ).replace(" />", ">")
            + node(
                "com.android.systemui", bounds="[808,81][1568,351]",
                resource_id="com.android.systemui:id/media_carousel",
                class_name="android.widget.LinearLayout",
            ).replace(" />", ">")
            + node(
                "com.android.systemui", content_desc="Other app media",
                bounds="[808,81][1568,351]",
                resource_id="com.android.systemui:id/qs_media_controls",
                class_name="android.view.ViewGroup", clickable="true",
            )
            + node(
                "com.android.systemui", text="Other title",
                bounds="[840,238][1200,281]",
                resource_id="com.android.systemui:id/header_title",
            )
            + "</node></node></node>"
        )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.media_carousel_acceptance(
                component_window("com.android.systemui/.SystemUI"), hierarchy,
            )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.media_carousel_acceptance(
                component_window("com.example.other/.SystemUI"), hierarchy,
            )

    def test_permission_scroll_is_native_and_geometry_bounded(self) -> None:
        hierarchy = xml(
            '<node package="com.android.permissioncontroller" bounds="[0,0][1600,900]">'
            + node(
                "com.android.permissioncontroller", bounds="[160,96][1440,900]",
                class_name="android.widget.ScrollView", scrollable="true",
            ).replace(" />", ">")
            + node(
                "com.android.permissioncontroller", bounds="[160,96][1440,900]",
                resource_id="com.android.permissioncontroller:id/grant_dialog",
                class_name="android.widget.LinearLayout",
            )
            + node(
                "com.android.permissioncontroller", text="Allow", clickable="true",
                bounds="[600,940][1000,1000]",
            )
            + "</node></node>"
        )
        self.assertEqual(MODULE.find_permission_scroll_container(hierarchy), (160, 96, 1440, 900))
        self.assertEqual(MODULE.permission_scroll_swipe(hierarchy), (800, 836, 800, 160, 250))
        self.assertTrue(MODULE.permission_scroll_signature(hierarchy))
        foreign = hierarchy.replace(b"com.android.permissioncontroller", b"com.example.other")
        self.assertIsNone(MODULE.find_permission_scroll_container(foreign))
        outside = hierarchy.replace(b'[160,96][1440,900]', b'[0,96][1600,960]', 1)
        self.assertIsNone(MODULE.find_permission_scroll_container(outside))

    def test_permission_action_uses_fenced_density_and_rejects_clipped_target(self) -> None:
        clipped = permission_scroll_hierarchy("[440,874][1160,900]")
        self.assertEqual(MODULE.permission_action_min_px(640), 192)
        self.assertIsNone(MODULE.find_visible_permission_action(
            clipped, labels=("Allow",), density=640,
        ))

        usable = permission_scroll_hierarchy("[440,707][1160,900]")
        match = MODULE.find_visible_permission_action(
            usable, labels=("Allow",), density=640,
        )
        self.assertIsNotNone(match)
        assert match is not None
        self.assertEqual(match.bounds, (440, 707, 1160, 900))
        with self.assertRaises(ValueError):
            MODULE.permission_action_min_px(0)

    def test_permission_action_accepts_fit_dialog_with_non_scrollable_container(self) -> None:
        hierarchy = permission_scroll_hierarchy("[360,688][1240,784]").replace(
            b'scrollable="true"', b'scrollable="false"',
        )
        match = MODULE.find_visible_permission_action(
            hierarchy, labels=("Allow",), density=320,
        )
        self.assertIsNotNone(match)
        assert match is not None
        self.assertEqual(match.bounds, (360, 688, 1240, 784))
        self.assertIsNone(MODULE.find_permission_scroll_container(hierarchy))
        self.assertIsNone(MODULE.permission_scroll_swipe(hierarchy))

    def test_permission_surface_can_start_with_buttons_below_high_density_viewport(self) -> None:
        hierarchy = xml(
            '<node package="com.android.permissioncontroller" bounds="[0,0][1600,900]">'
            + node(
                "com.android.permissioncontroller", bounds="[160,96][1440,900]",
                class_name="android.widget.ScrollView", scrollable="true",
            ).replace(" />", ">")
            + node(
                "com.android.permissioncontroller", text="Allow MeoMeo SystemUI Probe to take pictures?",
                bounds="[320,432][1280,900]",
                resource_id="com.android.permissioncontroller:id/permission_message",
                class_name="android.widget.TextView",
            )
            + node(
                "com.android.permissioncontroller", bounds="[160,96][1440,900]",
                resource_id="com.android.permissioncontroller:id/grant_dialog",
                class_name="android.widget.LinearLayout",
            )
            + "</node></node>"
        )
        match = MODULE.permission_dialog_surface_match(hierarchy)
        self.assertFalse(match.clickable)
        self.assertIn(MODULE.PROBE_LABEL, match.label)
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.permission_dialog_surface_match(
                hierarchy.replace(MODULE.PROBE_LABEL.encode(), b"Other app")
            )

    def test_permission_control_scroll_reacquires_owner_and_stops_at_first_visible_button(self) -> None:
        before = xml(
            '<node package="com.android.permissioncontroller" bounds="[0,0][1600,900]">'
            + node(
                "com.android.permissioncontroller", bounds="[160,96][1440,900]",
                class_name="android.widget.ScrollView", scrollable="true",
            ).replace(" />", ">")
            + node(
                "com.android.permissioncontroller", bounds="[160,96][1440,900]",
                resource_id="com.android.permissioncontroller:id/grant_dialog",
                class_name="android.widget.LinearLayout",
            ).replace(" />", ">")
            + node(
                "com.android.permissioncontroller", text="Allow MeoMeo SystemUI Probe",
                bounds="[600,940][1000,1000]", clickable="true",
            )
            + "</node></node></node>"
        )
        after = before.replace(b'[600,940][1000,1000]', b'[600,700][1000,900]')
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner._active_display_density = 640
        runner.fence = lambda: None
        runner._ui_dumps = iter([before, after, after])
        runner.swipes = []
        permission_window = component_window(
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
        )
        permission_activity = (
            "topResumedActivity=ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t1}\n"
            "  launchedFromUid=10152\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
        )

        def ui_dump(_name: str) -> bytes:
            return next(runner._ui_dumps)

        def shell(*args: str, **_kwargs: object) -> str:
            if args[:2] == ("dumpsys", "window"):
                return permission_window
            if args[:3] == ("dumpsys", "activity", "activities"):
                return permission_activity
            raise AssertionError(args)

        def adb(args, **_kwargs):
            if args[:3] == ["shell", "input", "swipe"]:
                runner.swipes.append(args)
            return MODULE.ADBResult(tuple(args), 0, "", "")

        runner.ui_dump = ui_dump
        runner.shell = shell
        runner.adb = adb
        match = runner.find_permission_control_after_scroll(before, ("Allow",))
        self.assertEqual(match.label, "Allow MeoMeo SystemUI Probe")
        self.assertEqual(len(runner.swipes), 1)

    def test_permission_control_scrolls_past_clipped_action_before_tapping(self) -> None:
        before = permission_scroll_hierarchy("[600,940][1000,1000]")
        clipped = permission_scroll_hierarchy("[440,874][1160,900]")
        usable = permission_scroll_hierarchy("[440,707][1160,900]")
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner._active_display_density = 640
        runner.fence = lambda: None
        runner._ui_dumps = iter([before, clipped, clipped, usable])
        runner.swipes = []
        permission_window = component_window(
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
        )
        permission_activity = (
            "topResumedActivity=ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t1}\n"
            "  launchedFromUid=10152\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
        )

        def ui_dump(_name: str) -> bytes:
            return next(runner._ui_dumps)

        def shell(*args: str, **_kwargs: object) -> str:
            if args[:2] == ("dumpsys", "window"):
                return permission_window
            if args[:3] == ("dumpsys", "activity", "activities"):
                return permission_activity
            raise AssertionError(args)

        def adb(args, **_kwargs):
            if args[:3] == ["shell", "input", "swipe"]:
                runner.swipes.append(args)
            return MODULE.ADBResult(tuple(args), 0, "", "")

        runner.ui_dump = ui_dump
        runner.shell = shell
        runner.adb = adb
        match = runner.find_permission_control_after_scroll(before, ("Allow",))
        self.assertEqual(match.bounds, (440, 707, 1160, 900))
        self.assertEqual(len(runner.swipes), 2)

    def test_permission_control_ignores_stale_request_xml_and_records_full_action_bounds(self) -> None:
        stale_request = permission_scroll_hierarchy("[600,700][1000,900]")
        fresh_before = permission_scroll_hierarchy("[600,940][1000,1000]")
        fresh_after = permission_scroll_hierarchy("[600,700][1000,900]")
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner._active_display_density = 640
        runner.boot_id = "11111111-1111-4111-8111-111111111111"
        runner.fence = lambda: None
        runner._ui_dumps = iter([fresh_before, fresh_after])
        runner.swipes = []
        permission_window = component_window(
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
        )
        permission_activity = (
            "topResumedActivity=ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t1}\n"
            "  launchedFromUid=10152\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
        )

        def ui_dump(_name: str) -> bytes:
            return next(runner._ui_dumps)

        def shell(*args: str, **_kwargs: object) -> str:
            if args[:2] == ("dumpsys", "window"):
                return permission_window
            if args[:3] == ("dumpsys", "activity", "activities"):
                return permission_activity
            raise AssertionError(args)

        def adb(args, **_kwargs):
            if args[:3] == ["shell", "input", "swipe"]:
                runner.swipes.append(args)
            return MODULE.ADBResult(tuple(args), 0, "", "")

        runner.ui_dump = ui_dump
        runner.shell = shell
        runner.adb = adb
        with tempfile.TemporaryDirectory() as directory:
            runner.output = pathlib.Path(directory)
            runner.screenshot = lambda: valid_png()
            runner.report = {}
            runner._write_report = lambda: None
            match = runner.find_permission_control_after_scroll(stale_request, ("Allow",))
            self.assertEqual(match.bounds, (600, 700, 1000, 900))
            self.assertEqual(len(runner.swipes), 1)
            summary = runner._last_permission_reachability
            self.assertIsNotNone(summary)
            assert summary is not None
            self.assertEqual(summary["status"], "found")
            self.assertEqual(summary["action_full_bounds"], [600, 700, 1000, 900])
            self.assertEqual(summary["display_density"], 640)
            self.assertEqual(summary["minimum_action_px"], 192)
            self.assertEqual(summary["swipe_count"], 1)
            self.assertEqual(len(summary["snapshots"]), 2)
            for snapshot in summary["snapshots"]:
                self.assertIn("screenshot", snapshot["files"])
                self.assertTrue(pathlib.Path(snapshot["files"]["screenshot"]).is_file())

    def test_permission_control_rejects_misattributed_owner_before_input(self) -> None:
        hierarchy = permission_scroll_hierarchy("[600,940][1000,1000]")
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner._active_display_density = 640
        runner.fence = lambda: None
        runner.ui_dump = lambda _name: hierarchy
        runner.shell = lambda *args, **_kwargs: (
            component_window(
                "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
            ) if args[:2] == ("dumpsys", "window") else
            "topResumedActivity=ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t1}\n"
            "  launchedFromUid=10153\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
        )
        runner.adb = lambda *args, **kwargs: self.fail("foreign permission owner was allowed to swipe")
        with self.assertRaisesRegex(MODULE.SurfaceError, "attribution"):
            runner.find_permission_control_after_scroll(hierarchy, ("Allow",))

    def test_permission_control_rejects_no_geometry_progress(self) -> None:
        hierarchy = permission_scroll_hierarchy("[600,940][1000,1000]")
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner._active_display_density = 640
        runner.fence = lambda: None
        runner._ui_dumps = iter([hierarchy, hierarchy])
        runner.swipes = []
        permission_window = component_window(
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity"
        )
        permission_activity = (
            "topResumedActivity=ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t1}\n"
            "  launchedFromUid=10152\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
        )
        runner.ui_dump = lambda _name: next(runner._ui_dumps)
        runner.shell = lambda *args, **_kwargs: (
            permission_window if args[:2] == ("dumpsys", "window") else permission_activity
        )

        def adb(args, **_kwargs):
            if args[:3] == ["shell", "input", "swipe"]:
                runner.swipes.append(args)
            return MODULE.ADBResult(tuple(args), 0, "", "")

        runner.adb = adb
        with self.assertRaisesRegex(MODULE.SurfaceError, "geometry progress"):
            runner.find_permission_control_after_scroll(hierarchy, ("Allow",))
        self.assertEqual(len(runner.swipes), 1)

    def test_permission_action_result_requires_expected_state_and_probe_resume(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner.permission_state = lambda _permission: "denied"
        runner.shell = lambda *args, **_kwargs: (
            component_window(MODULE.ACTIVITY)
            if args[:2] == ("dumpsys", "window") else
            activity_dump(MODULE.ACTIVITY, 10152)
        )
        result = runner._wait_for_permission_action_result(
            "camera-deny-result", "android.permission.CAMERA", "denied", seconds=0.1,
        )
        self.assertTrue(result["verified"])
        self.assertEqual(result["observed_state"], "denied")

        runner.permission_state = lambda _permission: "granted"
        with self.assertRaisesRegex(MODULE.SurfaceError, "expected 'denied'"):
            runner._wait_for_permission_action_result(
                "camera-deny-result", "android.permission.CAMERA", "denied", seconds=0.01,
            )

    def test_probe_readiness_accepts_visible_action_when_headline_is_offscreen(self) -> None:
        hierarchy = xml(
            node(
                MODULE.PACKAGE, text="Post a notification",
                content_desc="Post a real Android notification",
                bounds="[20,100][300,170]", clickable="true",
            )
        )
        match = MODULE.probe_main_activity_acceptance(
            component_window(MODULE.ACTIVITY),
            activity_dump(MODULE.ACTIVITY, 10152), hierarchy, 10152,
        )
        self.assertIn("Post a real Android notification", match.label)
        headline_only = xml(node(MODULE.PACKAGE, text=MODULE.PROBE_LABEL))
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.probe_main_activity_acceptance(
                component_window(MODULE.ACTIVITY),
                activity_dump(MODULE.ACTIVITY, 10152), headline_only, 10152,
            )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.probe_main_activity_acceptance(
                component_window(MODULE.ACTIVITY),
                activity_dump(MODULE.ACTIVITY, 10153), hierarchy, 10152,
            )

    def test_probe_scroll_geometry_uses_r11_safe_inset_and_empty_lane(self) -> None:
        hierarchy = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.ScrollView" scrollable="true" '
            'bounds="[0,0][1600,900]">'
            + node(
                MODULE.PACKAGE, text="Apply external-files wallpaper",
                content_desc="Apply the provided image as the system wallpaper",
                bounds="[80,3][1520,195]", clickable="true",
            )
            + '</node>'
        )
        window = (
            f"mCurrentFocus=Window{{aa u0 {MODULE.ACTIVITY}}}\n"
            "mDecorInsetsInfo:\n"
            "  ROTATION_0={nonDecorInsets=[0,0][0,0], "
            "overrideConfigInsets=[0,96][0,0], "
            "overrideConfigFrame=[0,96][1600,900]}\n"
        )
        self.assertEqual(MODULE.probe_content_viewport(hierarchy, window), (0, 96, 1600, 900))
        self.assertEqual(
            MODULE.probe_scroll_swipe(hierarchy, window),
            (24, 836, 24, 434, 250),
        )
        # The layout bounds overlap the status-bar inset even though the
        # producer hierarchy reports them inside the full display viewport.
        self.assertIsNone(MODULE.find_visible_semantic_node(
            hierarchy,
            packages={MODULE.PACKAGE},
            labels=("Apply external-files wallpaper",),
            require_clickable=True,
            viewport=MODULE.probe_content_viewport(hierarchy, window),
        ))

    def test_actual_r11_high_font2_hierarchy_uses_safe_frame(self) -> None:
        """Keep the R11 no-progress capture bound to its real WMS safe frame."""
        fixture = ROOT / "Tests/GuestOS/fixtures/systemui-probe-r11-high-font2.xml"
        window_fixture = ROOT / "Tests/GuestOS/fixtures/systemui-probe-r11-high-window.txt"
        hierarchy = fixture.read_bytes()
        window = window_fixture.read_text(encoding="utf-8")
        self.assertEqual(MODULE.probe_content_viewport(hierarchy, window), (0, 96, 1600, 900))
        self.assertEqual(MODULE.probe_scroll_swipe(hierarchy, window), (24, 836, 24, 434, 250))
        self.assertIsNone(MODULE.probe_content_viewport(
            hierarchy, window.replace(
                "dev.meomeoplayer.systemuiprobe/dev.meomeoplayer.systemuiprobe.MainActivity",
                "dev.meomeoplayer.home/.MainActivity",
            ),
        ))
        self.assertIsNone(MODULE.probe_content_viewport(
            hierarchy, window.replace("ROTATION_0", "ROTATION_90"),
        ))
        wallpaper = MODULE.find_visible_semantic_node(
            hierarchy,
            packages={MODULE.PACKAGE},
            labels=("Apply external-files wallpaper",),
            require_clickable=True,
            viewport=MODULE.probe_content_viewport(hierarchy, window),
        )
        self.assertIsNone(wallpaper)
        self.assertTrue(MODULE.probe_scroll_signature(hierarchy))

    def test_probe_readiness_scrolls_native_container_when_actions_start_below_fold(self) -> None:
        initial = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.ScrollView" scrollable="true" '
            'bounds="[0,0][320,400]">'
            + node(
                MODULE.PACKAGE, text=MODULE.PROBE_LABEL,
                bounds="[20,32][300,80]", clickable="false",
            )
            + node(
                MODULE.PACKAGE, content_desc="Request camera permission",
                text="Request camera access", bounds="[20,420][300,492]",
                clickable="true",
            )
            + '</node>'
        )
        after = initial.replace(
            b'bounds="[20,420][300,492]"', b'bounds="[20,200][300,272]"'
        )
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner.fence = lambda: None
        runner._ui_dumps = iter([initial, after])
        runner.swipes = []

        def ui_dump(_name: str) -> bytes:
            return next(runner._ui_dumps)

        def shell(*args: str, **_kwargs: object) -> str:
            if args[:2] == ("dumpsys", "window"):
                return component_window(MODULE.ACTIVITY)
            if args[:3] == ("dumpsys", "activity", "activities"):
                return activity_dump(MODULE.ACTIVITY, 10152)
            raise AssertionError(args)

        def adb(args, **_kwargs):
            if args[:3] == ["shell", "input", "swipe"]:
                runner.swipes.append(args)
            return MODULE.ADBResult(tuple(args), 0, "", "")

        runner.ui_dump = ui_dump
        runner.shell = shell
        runner.adb = adb
        _xml, _window, _activity, match = runner.wait_for_probe_surface(seconds=1)

        self.assertEqual(match.label, "Request camera access Request camera permission")
        self.assertEqual(runner.swipes, [[
            "shell", "input", "swipe", "10", "350", "10", "150", "250",
        ]])

    def test_probe_readiness_scroll_fallback_rejects_context_change_after_gesture(self) -> None:
        initial = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.ScrollView" scrollable="true" '
            'bounds="[0,0][320,400]">'
            + node(MODULE.PACKAGE, text=MODULE.PROBE_LABEL, bounds="[20,32][300,80]")
            + node(
                MODULE.PACKAGE, content_desc="Request camera permission",
                text="Request camera access", bounds="[20,420][300,492]",
                clickable="true",
            )
            + '</node>'
        )
        after = initial.replace(
            b'bounds="[20,420][300,492]"', b'bounds="[20,200][300,272]"'
        )
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10152
        runner.fence = lambda: None
        runner._ui_dumps = iter([initial, after])
        runner.swipes = []
        window_calls = 0

        def ui_dump(_name: str) -> bytes:
            try:
                return next(runner._ui_dumps)
            except StopIteration:
                return after

        def shell(*args: str, **_kwargs: object) -> str:
            nonlocal window_calls
            if args[:2] == ("dumpsys", "window"):
                window_calls += 1
                return component_window(
                    MODULE.ACTIVITY if window_calls == 1 else "dev.meomeoplayer.home/.MainActivity"
                )
            if args[:3] == ("dumpsys", "activity", "activities"):
                return activity_dump(MODULE.ACTIVITY, 10152)
            raise AssertionError(args)

        def adb(args, **_kwargs):
            if args[:3] == ["shell", "input", "swipe"]:
                runner.swipes.append(args)
            return MODULE.ADBResult(tuple(args), 0, "", "")

        runner.ui_dump = ui_dump
        runner.shell = shell
        runner.adb = adb
        with self.assertRaises(MODULE.SurfaceError):
            runner.wait_for_probe_surface(seconds=1)
        self.assertEqual(runner.swipes, [[
            "shell", "input", "swipe", "10", "350", "10", "150", "250",
        ]])

    def test_recents_acceptance_requires_quickstep_activity_and_native_anchors(self) -> None:
        hierarchy = xml(
            '<node package="com.android.launcher3" bounds="[0,0][1600,900]">'
            + node(
                "com.android.launcher3", bounds="[0,0][1600,900]",
                resource_id="com.android.launcher3:id/overview_panel",
                class_name="android.widget.ListView", scrollable="true",
            ).replace(" />", ">")
            + node(
                "com.android.launcher3", bounds="[20,100][500,700]",
                resource_id="com.android.launcher3:id/task_view_single",
                class_name="android.view.ViewGroup",
            )
            + node(
                "com.android.launcher3", text="Screenshot", bounds="[668,753][931,849]",
                resource_id="com.android.launcher3:id/action_screenshot",
                class_name="android.widget.Button", clickable="true",
            )
            + "</node></node>"
        )
        component = f"{MODULE.RECENTS_PACKAGE}/{MODULE.RECENTS_ACTIVITY}"
        match = MODULE.recents_surface_acceptance(
            component_window(component), activity_dump(component, 10120), hierarchy,
        )
        self.assertEqual(match.focused_component, component)
        self.assertEqual(match.screenshot.label, "Screenshot")
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.recents_surface_acceptance(
                component_window("com.android.launcher3/.Launcher"),
                activity_dump(component, 10120), hierarchy,
            )
        with self.assertRaises(MODULE.SurfaceError):
            MODULE.recents_surface_acceptance(
                component_window(component),
                activity_dump(component, 10120),
                hierarchy.replace(b"action_screenshot", b"foreign_action"),
            )

    def test_recents_poll_retries_malformed_xml_then_accepts_post_xml_bracket(self) -> None:
        hierarchy = xml(
            '<node package="com.android.launcher3" bounds="[0,0][1600,900]">'
            + node(
                "com.android.launcher3", bounds="[0,0][1600,900]",
                resource_id="com.android.launcher3:id/overview_panel",
                class_name="android.widget.ListView", scrollable="true",
            ).replace(" />", ">")
            + node(
                "com.android.launcher3", bounds="[20,100][500,700]",
                resource_id="com.android.launcher3:id/task_view_single",
            )
            + node(
                "com.android.launcher3", text="Screenshot",
                bounds="[668,753][931,849]",
                resource_id="com.android.launcher3:id/action_screenshot",
                class_name="android.widget.Button", clickable="true",
            )
            + "</node></node>"
        )
        component = f"{MODULE.RECENTS_PACKAGE}/{MODULE.RECENTS_ACTIVITY}"
        runner = object.__new__(MODULE.GuestQA)
        ui_calls = 0
        state_index = 0
        window_states = [
            component_window("dev.meomeoplayer.home/.MainActivity"),
            component_window(component),
        ]
        activity_states = [
            activity_dump("dev.meomeoplayer.home/.MainActivity", 10109),
            activity_dump(component, 10120),
        ]

        def ui_dump(_name: str) -> bytes:
            nonlocal ui_calls
            ui_calls += 1
            if ui_calls == 1:
                raise MODULE.SurfaceError("UiAutomator dump is not XML for transient poll")
            return hierarchy

        def shell(*args: str, **_kwargs: object) -> str:
            nonlocal state_index
            if args[:2] == ("dumpsys", "window"):
                return window_states[state_index]
            if args[:3] == ("dumpsys", "activity", "activities"):
                result = activity_states[state_index]
                state_index += 1
                return result
            raise AssertionError(args)

        runner.ui_dump = ui_dump
        runner.shell = shell
        with mock.patch.object(MODULE.time, "sleep", lambda _seconds: None):
            _xml, observed_window, observed_activity, match = runner.wait_for_recents_surface(
                seconds=1,
            )

        self.assertEqual(match.focused_component, component)
        self.assertEqual(observed_window, window_states[1])
        self.assertEqual(observed_activity, activity_states[1])
        self.assertEqual(ui_calls, 2)
        observations = runner._last_recents_poll_observations
        self.assertEqual(len(observations), 2)
        self.assertFalse(observations[0]["xml_valid"])
        self.assertTrue(observations[1]["xml_valid"])
        self.assertEqual(observations[1]["xml_package"], MODULE.RECENTS_PACKAGE)
        self.assertEqual(
            observations[1]["recents_anchor_counts"],
            {
                MODULE.RECENTS_OVERVIEW_RESOURCE_ID: 1,
                MODULE.RECENTS_TASK_RESOURCE_ID: 1,
                MODULE.RECENTS_SCREENSHOT_RESOURCE_ID: 1,
            },
        )
        self.assertTrue(observations[1]["owner_state"]["window_recents_owner"])
        self.assertTrue(observations[1]["owner_state"]["activity_recents_owner"])
        self.assertTrue(all(item["observed_at_utc"] for item in observations))

    def test_recents_poll_records_brief_hierarchy_then_home_as_incomplete(self) -> None:
        recents_hierarchy = xml(
            '<node package="com.android.launcher3" bounds="[0,0][1600,900]">'
            + node(
                "com.android.launcher3", bounds="[0,0][1600,900]",
                resource_id="com.android.launcher3:id/overview_panel",
            )
            + node(
                "com.android.launcher3", bounds="[20,100][500,700]",
                resource_id="com.android.launcher3:id/task_view_single",
            )
            + node(
                "com.android.launcher3", text="Screenshot",
                resource_id="com.android.launcher3:id/action_screenshot",
                bounds="[668,753][931,849]", clickable="true",
            )
            + "</node>"
        )
        home_hierarchy = xml(
            '<node package="dev.meomeoplayer.home" bounds="[0,0][1600,900]">'
            + node(
                "dev.meomeoplayer.home", content_desc="Open Files",
                text="Files", bounds="[96,328][544,617]",
            )
            + "</node>"
        )
        home_component = "dev.meomeoplayer.home/.MainActivity"
        runner = object.__new__(MODULE.GuestQA)
        ui_values = iter([recents_hierarchy, home_hierarchy])
        state_index = 0
        window_states = [component_window(home_component), component_window(home_component)]
        activity_states = [
            activity_dump(home_component, 10109),
            activity_dump(home_component, 10109),
        ]

        def ui_dump(_name: str) -> bytes:
            return next(ui_values)

        def shell(*args: str, **_kwargs: object) -> str:
            nonlocal state_index
            if args[:2] == ("dumpsys", "window"):
                return window_states[min(state_index, len(window_states) - 1)]
            if args[:3] == ("dumpsys", "activity", "activities"):
                result = activity_states[min(state_index, len(activity_states) - 1)]
                state_index += 1
                return result
            raise AssertionError(args)

        runner.ui_dump = ui_dump
        runner.shell = shell
        clock = iter([0.0, 0.01, 0.02, 0.2])
        with mock.patch.object(MODULE.time, "monotonic", lambda: next(clock)):
            with mock.patch.object(MODULE.time, "sleep", lambda _seconds: None):
                with self.assertRaises(MODULE.RecentsSurfaceError) as raised:
                    runner.wait_for_recents_surface(seconds=0.1)

        observations = raised.exception.poll_observations
        self.assertEqual(len(observations), 2)
        self.assertEqual(observations[0]["xml_package"], MODULE.RECENTS_PACKAGE)
        self.assertEqual(observations[0]["recents_anchor_counts"][MODULE.RECENTS_OVERVIEW_RESOURCE_ID], 1)
        self.assertEqual(
            observations[0]["owner_state"]["focused_component"], home_component,
        )
        self.assertEqual(observations[1]["xml_package"], "dev.meomeoplayer.home")
        self.assertEqual(
            observations[1]["owner_state"]["focused_component"], home_component,
        )
        self.assertFalse(any(item["accepted"] for item in observations))
        self.assertIn("dev.meomeoplayer.home/.MainActivity", str(raised.exception))

    def test_recents_poll_does_not_retry_fence_error(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        ui_calls = 0

        def ui_dump(_name: str) -> bytes:
            nonlocal ui_calls
            ui_calls += 1
            raise MODULE.FenceError("runtime session identity changed")

        runner.ui_dump = ui_dump
        runner.shell = lambda *_args, **_kwargs: (_ for _ in ()).throw(
            AssertionError("post-XML bracket must not run after a fence error")
        )
        with self.assertRaises(MODULE.FenceError):
            runner.wait_for_recents_surface(seconds=1)
        self.assertEqual(ui_calls, 1)

    def test_owned_notification_and_media_cleanup_are_fail_closed(self) -> None:
        self.assertTrue(MODULE.owned_notification_state_clean("NotificationManager: no active records"))
        self.assertFalse(MODULE.owned_notification_state_clean(
            "pkg=dev.meomeoplayer.systemuiprobe channel=systemui_probe id=4101",
        ))
        self.assertTrue(MODULE.owned_notification_state_clean(
            "pkg=dev.meomeoplayer.root channel=root_watcher id=4101",
        ))
        self.assertTrue(MODULE.owned_notification_state_clean(
            "sbn=StatusBarNotification(pkg=dev.meomeoplayer.root id=4102)",
        ))
        self.assertTrue(MODULE.owned_media_session_clean("MediaSessionService: no sessions"))
        self.assertFalse(MODULE.owned_media_session_clean(
            "package=dev.meomeoplayer.systemuiprobe tag=MeoMeoSystemUIProbe",
        ))

    def test_owned_notification_surface_requires_exact_probe_identity(self) -> None:
        active = (
            "NotificationRecord(0x01: pkg=dev.meomeoplayer.systemuiprobe user=UserHandle{0})\n"
            "  channelId=systemui_probe\n"
            "  id=4101\n"
        )
        self.assertTrue(MODULE.owned_notification_present(active, notification_id="4101"))
        self.assertFalse(MODULE.owned_notification_present(active, notification_id="4102"))
        self.assertFalse(MODULE.owned_notification_present(
            active.replace("dev.meomeoplayer.systemuiprobe", "dev.meomeoplayer.root"),
            notification_id="4101",
        ))
        self.assertFalse(MODULE.owned_notification_present(
            active.replace("channelId=systemui_probe", "channelId=other"),
            notification_id="4101",
        ))

    def test_owned_media_session_surface_requires_probe_package_and_tag(self) -> None:
        self.assertTrue(MODULE.owned_media_session_present(
            "MediaSessionRecord package=dev.meomeoplayer.systemuiprobe tag=MeoMeoSystemUIProbe"
        ))
        self.assertFalse(MODULE.owned_media_session_present(
            "MediaSessionRecord package=dev.meomeoplayer.systemuiprobe tag=Other"
        ))

    def test_probe_scroll_coordinates_are_derived_from_native_scrollview(self) -> None:
        hierarchy = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" class="android.widget.ScrollView" '
            'scrollable="true" bounds="[0,0][320,400]">'
            '<node package="dev.meomeoplayer.systemuiprobe" class="android.widget.Button" '
            'text="Request camera access" clickable="true" enabled="true" '
            'bounds="[20,320][300,392]" />'
            '</node>'
        )
        self.assertEqual(MODULE.find_probe_scroll_container(hierarchy), (0, 0, 320, 400))
        self.assertEqual(MODULE.probe_scroll_swipe(hierarchy), (10, 350, 10, 150, 250))
        self.assertTrue(MODULE.probe_scroll_signature(hierarchy))
        not_scrollable = hierarchy.replace(b'scrollable="true"', b'scrollable="false"')
        self.assertIsNone(MODULE.find_probe_scroll_container(not_scrollable))

    def test_probe_scroll_signature_requires_real_geometry_progress(self) -> None:
        before = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" class="android.widget.ScrollView" '
            'scrollable="true" bounds="[0,0][320,400]">'
            '<node package="dev.meomeoplayer.systemuiprobe" class="android.widget.Button" '
            'text="Post a notification" clickable="true" enabled="true" '
            'bounds="[20,320][300,392]" />'
            '</node>'
        )
        after = before.replace(b"[20,320][300,392]", b"[20,100][300,172]")
        self.assertNotEqual(
            MODULE.probe_scroll_signature(before), MODULE.probe_scroll_signature(after)
        )

    def test_edge_navigation_swipes_use_owned_empty_lanes_and_safe_edges(self) -> None:
        hierarchy = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.ScrollView" scrollable="true" '
            'bounds="[0,0][1600,900]">'
            + node(
                MODULE.PACKAGE, text="Probe action", clickable="true",
                bounds="[80,112][1520,260]",
            )
            + '</node>'
        )
        window = (
            f"mCurrentFocus=Window{{aa u0 {MODULE.ACTIVITY}}}\n"
            "mDecorInsetsInfo:\n"
            "  ROTATION_0={nonDecorInsets=[0,0][0,0], "
            "overrideConfigInsets=[0,96][0,0], "
            "overrideConfigFrame=[0,96][1600,900]}\n"
        )
        for direction in MODULE.EDGE_NAVIGATION_DIRECTIONS:
            plan = MODULE.probe_edge_navigation_swipe(hierarchy, window, direction)
            self.assertEqual(plan.direction, direction)
            self.assertEqual(plan.coordinates[-1], MODULE.EDGE_NAVIGATION_DURATION_MS)
            self.assertEqual(plan.safe_viewport, (0, 96, 1600, 900))
            self.assertGreaterEqual(plan.obstacle_count, 1)

        with self.assertRaisesRegex(MODULE.SurfaceError, "bottom edge"):
            MODULE.probe_edge_navigation_swipe(
                hierarchy, window.replace("overrideConfigFrame=[0,96][1600,900]", "overrideConfigFrame=[0,96][1600,864]"),
                "bottom",
            )

    def test_edge_navigation_planner_fails_when_every_lane_is_semantic_content(self) -> None:
        hierarchy = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.ScrollView" scrollable="true" '
            'bounds="[0,0][320,400]">'
            + node(
                MODULE.PACKAGE, text="Full width content", clickable="true",
                bounds="[0,96][320,400]",
            )
            + '</node>'
        )
        with self.assertRaisesRegex(MODULE.SurfaceError, "no semantic empty"):
            MODULE.probe_edge_navigation_swipe(
                hierarchy, component_window(MODULE.ACTIVITY), "bottom",
            )

    def test_edge_navigation_uses_dedicated_non_scrollable_surface(self) -> None:
        hierarchy = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.FrameLayout" '
            f'content-desc="{MODULE.EDGE_SURFACE_DESCRIPTION}" '
            'bounds="[0,0][1600,900]">'
            + node(
                MODULE.PACKAGE,
                content_desc=MODULE.EDGE_MARKER_DESCRIPTION,
                class_name="android.view.View",
                bounds="[700,400][900,480]",
            )
            + "</node>"
        )
        self.assertEqual(MODULE.find_probe_edge_surface(hierarchy), (0, 0, 1600, 900))
        self.assertIsNone(MODULE.find_probe_scroll_container(hierarchy))
        self.assertTrue(MODULE.probe_edge_signature(hierarchy))
        for direction in MODULE.EDGE_NAVIGATION_DIRECTIONS:
            plan = MODULE.probe_edge_navigation_swipe(
                hierarchy,
                component_window(MODULE.ACTIVITY),
                direction,
                edge_mode=True,
            )
            self.assertEqual(plan.direction, direction)
            self.assertEqual(plan.coordinates[-1], MODULE.EDGE_NAVIGATION_DURATION_MS)

    def test_edge_navigation_rejects_scrollable_hit_in_dedicated_mode(self) -> None:
        hierarchy = xml(
            '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.FrameLayout" '
            f'content-desc="{MODULE.EDGE_SURFACE_DESCRIPTION}" '
            'bounds="[0,0][1600,900]">'
            + '<node package="dev.meomeoplayer.systemuiprobe" '
            'class="android.widget.ScrollView" scrollable="true" '
            'bounds="[0,0][1600,900]" />'
            + node(
                MODULE.PACKAGE,
                content_desc=MODULE.EDGE_MARKER_DESCRIPTION,
                class_name="android.view.View",
                bounds="[700,400][900,480]",
            )
            + "</node>"
        )
        with self.assertRaisesRegex(MODULE.SurfaceError, "scrollable container"):
            MODULE.probe_edge_navigation_swipe(
                hierarchy,
                component_window(MODULE.ACTIVITY),
                "bottom",
                edge_mode=True,
            )

    def test_navigation_window_parser_distinguishes_hidden_and_visible_bar(self) -> None:
        hidden = (
            "Window #0 Window{bottom u0 ScreenDecorOverlayBottom}:\n"
            "  mAttrs={(0,0)(fillxwrap) ty=NAVIGATION_BAR_PANEL}\n"
            "  mHasSurface=false isReadyForDisplay()=false\n"
            "  isVisible=false\n"
        )
        state = MODULE.navigation_window_state(hidden)
        self.assertEqual(state["status"], "hidden")
        self.assertFalse(state["present"])
        visible = hidden.replace(
            "ScreenDecorOverlayBottom", "NavigationBar0",
        ).replace(
            "mHasSurface=false isReadyForDisplay()=false", "mHasSurface=true isReadyForDisplay()=true",
        ).replace("isVisible=false", "isVisible=true")
        state = MODULE.navigation_window_state(visible)
        self.assertEqual(state["status"], "visible")
        self.assertTrue(state["present"])
        incomplete = visible.replace("isReadyForDisplay()=true", "isReadyForDisplay()=unknown")
        self.assertEqual(MODULE.navigation_window_state(incomplete)["status"], "unknown")
        self.assertEqual(MODULE.navigation_window_state("WINDOW MANAGER WINDOWS\n")["status"], "absent")

    def test_physical_navigation_allowlist_is_directional_and_bounded(self) -> None:
        prefix = "/data/local/tmp/meomeo-systemui-surface-qa/abc"
        self.assertTrue(MODULE.edge_navigation_swipe_is_allowlisted(
            ["shell", "input", "swipe", "12", "898", "12", "738", "300"],
            "edge-navigation:bottom",
        ))
        self.assertTrue(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "2", "104", "202", "104", "300"],
            "edge-navigation:left", prefix,
        ))
        self.assertFalse(MODULE.edge_navigation_swipe_is_allowlisted(
            ["shell", "input", "swipe", "2", "104", "202", "104", "300"],
            "edge-navigation:bottom",
        ))
        self.assertFalse(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "2", "104", "202", "104", "300"],
            "arbitrary-swipe", prefix,
        ))
        self.assertFalse(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "2", "104", "202", "104", "2500"],
            "edge-navigation:left", prefix,
        ))

    def test_top_resumed_activity_snapshot_binds_component_and_uid(self) -> None:
        snapshot = MODULE.top_resumed_activity_snapshot(
            activity_dump(MODULE.ACTIVITY, 10152),
        )
        self.assertEqual(snapshot["component"], MODULE.ACTIVITY)
        self.assertEqual(snapshot["uid"], 10152)
        self.assertEqual(
            MODULE.top_resumed_activity_snapshot("topResumedActivity=unknown\n")["component"],
            None,
        )

    def test_key_navigation_foreground_requires_expected_top_activity(self) -> None:
        home = {"top": {"component": "dev.meomeoplayer.home/.MainActivity"}}
        MODULE.GuestQA._assert_key_navigation_foreground(home, "home")
        recents = {"top": {"component": "com.android.launcher3/com.android.quickstep.RecentsActivity"}}
        MODULE.GuestQA._assert_key_navigation_foreground(recents, "recents")
        with self.assertRaisesRegex(MODULE.SurfaceError, "launcher"):
            MODULE.GuestQA._assert_key_navigation_foreground(
                {"top": {"component": MODULE.ACTIVITY}}, "home",
            )
        with self.assertRaisesRegex(MODULE.SurfaceError, "RecentsActivity"):
            MODULE.GuestQA._assert_key_navigation_foreground(home, "recents")

    def test_allowlist_accepts_only_bounded_probe_scroll(self) -> None:
        prefix = "/data/local/tmp/meomeo-systemui-surface-qa/abc"
        self.assertTrue(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "160", "350", "160", "50", "250"],
            "scroll-probe:Request camera access", prefix,
        ))
        self.assertFalse(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "160", "350", "160", "50", "2500"],
            "scroll-probe:Request camera access", prefix,
        ))
        self.assertFalse(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "160", "350", "160", "50", "250"],
            "arbitrary-swipe", prefix,
        ))
        self.assertTrue(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "800", "836", "800", "160", "250"],
            "scroll-permission:Allow", prefix,
        ))
        self.assertFalse(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "swipe", "800", "160", "800", "836", "250"],
            "scroll-permission:Allow", prefix + "/foreign",
        ))

    def test_verified_already_granted_permission_is_recorded_as_incomplete(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.report = {"surfaces": []}
        runner._write_report = lambda: None
        runner.record_verified_permission_skip(
            MODULE.Profile("baseline-320-font1", 320, "1.0"),
            "permission-camera", "android.permission.CAMERA", "granted",
        )
        row = runner.report["surfaces"][0]
        self.assertEqual(row["status"], "incomplete")
        self.assertIn("verified_already_granted_skip", row["reason"])
        self.assertTrue(row["verification"]["verified"])
        self.assertEqual(row["verification"]["state"], "granted")

    def test_record_failure_keeps_bounded_evidence_incomplete(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            runner = object.__new__(MODULE.GuestQA)
            runner.output = pathlib.Path(temporary)
            runner.timeout = 1.0
            runner.remote_prefix = "/data/local/tmp/meomeo-systemui-surface-qa/test"
            runner.report = {"surfaces": []}
            runner._write_report = lambda: None
            fence_calls = []
            runner.fence = lambda: fence_calls.append(True)

            def adb(args, **kwargs):
                if args == ["shell", "dumpsys", "window"]:
                    return MODULE.ADBResult(tuple(args), 0, "window-dump", "")
                if args == ["shell", "dumpsys", "activity", "activities"]:
                    return MODULE.ADBResult(tuple(args), 0, "activity-dump", "")
                raise AssertionError(f"unexpected diagnostic command: {args}")

            runner.adb = adb
            runner.ui_dump = lambda name, **kwargs: b"<hierarchy />"
            runner.screenshot = lambda **kwargs: valid_png()
            runner.record_failure(
                MODULE.Profile("high-640-font2", 640, "2.0"),
                "permission-notification", MODULE.SurfaceError("allow control was outside viewport"),
            )

            row = runner.report["surfaces"][0]
            diagnostics = row["failure_diagnostics"]
            self.assertEqual(row["status"], "incomplete")
            self.assertFalse(row["readiness_accepted"])
            self.assertEqual(diagnostics["status"], "captured")
            self.assertFalse(diagnostics["readiness_accepted"])
            self.assertTrue(diagnostics["same_session_fence"])
            self.assertGreaterEqual(len(fence_calls), 8)
            for filename in ("window.txt", "activity.txt", "hierarchy.xml", "screenshot.png"):
                self.assertTrue((pathlib.Path(diagnostics["path"]) / filename).is_file())

    def test_record_failure_fence_error_cannot_claim_diagnostic_capture(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.output = pathlib.Path(tempfile.mkdtemp())
        runner.timeout = 1.0
        runner.report = {"surfaces": []}
        runner._write_report = lambda: None
        runner.fence = lambda: (_ for _ in ()).throw(MODULE.FenceError("session changed"))
        runner.record_failure(
            MODULE.Profile("baseline-320-font1", 320, "1.0"),
            "home", MODULE.SurfaceError("surface disappeared"),
        )
        diagnostics = runner.report["surfaces"][0]["failure_diagnostics"]
        self.assertEqual(diagnostics["status"], "unavailable")
        self.assertFalse(diagnostics["same_session_fence"])
        self.assertFalse(diagnostics["readiness_accepted"])
        self.assertTrue(any("session changed" in error for error in diagnostics["errors"]))

    def test_record_skipped_is_explicitly_not_readiness_acceptance(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.report = {"surfaces": []}
        runner._write_report = lambda: None
        runner.record_skipped(
            MODULE.Profile("baseline-320-font1", 320, "1.0"),
            "power-menu", "unsupported long-press power policy ASSISTANT",
            details={"long_press_power_behavior": "LONG_PRESS_POWER_ASSISTANT"},
        )
        row = runner.report["surfaces"][0]
        self.assertEqual(row["status"], "skipped")
        self.assertFalse(row["readiness_accepted"])
        self.assertIn("unsupported", row["reason"])
        self.assertEqual(
            row["details"]["long_press_power_behavior"], "LONG_PRESS_POWER_ASSISTANT"
        )

    def test_owned_permission_cleanup_sends_one_back_and_verifies_focus_left(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10234
        runner.timeout = 1.0
        runner.fence = lambda: None
        permission_window = (
            "mCurrentFocus=Window{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity}\n"
        )
        probe_window = (
            f"mCurrentFocus=Window{{bb u0 {MODULE.PACKAGE}/.MainActivity}}\n"
        )
        owned_activity = (
            "mResumedActivity: ActivityRecord{aa u0 "
            "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t12}\n"
            "  launchedFromUid=10234\n"
            "  launchedFromPackage=dev.meomeoplayer.systemuiprobe\n"
        )
        probe_activity = (
            f"mResumedActivity: ActivityRecord{{bb u0 {MODULE.PACKAGE}/.MainActivity t12}}\n"
        )
        reads = iter([
            permission_window, owned_activity,
            probe_window, probe_activity,
        ])
        calls = []

        def adb(args, **kwargs):
            calls.append((list(args), kwargs))
            if args[-1] == "KEYCODE_BACK":
                return MODULE.ADBResult(tuple(args), 0, "", "")
            if args == ["shell", "dumpsys", "window"]:
                return MODULE.ADBResult(tuple(args), 0, next(reads), "")
            if args == ["shell", "dumpsys", "activity", "activities"]:
                return MODULE.ADBResult(tuple(args), 0, next(reads), "")
            raise AssertionError(args)

        runner.adb = adb
        result = runner.dismiss_owned_permission_dialog()
        self.assertTrue(result["dialog_attributed"])
        self.assertTrue(result["back_attempted"])
        self.assertTrue(result["dismissed"])
        self.assertEqual(
            sum(1 for args, _ in calls if args[-1] == "KEYCODE_BACK"), 1,
        )

    def test_permission_cleanup_never_backs_unattributed_permission_window(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.probe_uid = 10234
        runner.timeout = 1.0
        runner.fence = lambda: None
        calls = []

        def adb(args, **kwargs):
            calls.append(list(args))
            if args == ["shell", "dumpsys", "window"]:
                return MODULE.ADBResult(tuple(args), 0, (
                    "mCurrentFocus=Window{aa u0 "
                    "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity}\n"
                ), "")
            if args == ["shell", "dumpsys", "activity", "activities"]:
                return MODULE.ADBResult(tuple(args), 0, (
                    "mResumedActivity: ActivityRecord{aa u0 "
                    "com.android.permissioncontroller/.permission.ui.GrantPermissionsActivity t12}\n"
                    "  launchedFromUid=10235\n"
                    "  launchedFromPackage=com.example.other\n"
                ), "")
            raise AssertionError(args)

        runner.adb = adb
        result = runner.dismiss_owned_permission_dialog()
        self.assertFalse(result["dialog_attributed"])
        self.assertFalse(result["back_attempted"])
        self.assertFalse(any(args[-1] == "KEYCODE_BACK" for args in calls))
        self.assertIn("no permission Back", result["reason"])

    def test_package_certificate_parser_only_reads_signing_fields(self) -> None:
        digest = "a" * 64
        self.assertEqual(
            MODULE.parse_package_certificate_digests(
                f"versionName=1\nsigningCertificateHistory=[{digest}]\n"
                "randomField=" + "b" * 64,
            ),
            frozenset({digest}),
        )

    def test_process_argument_fence_requires_exact_values(self) -> None:
        tokens = ["/qa/emulator/qemu", "-avd", "orbit-1", "-grpc", "8554", "-grpc-use-token"]
        MODULE.require_one_exact_option(tokens, "-avd", "orbit-1", "test")
        MODULE.require_one_exact_option(tokens, "-grpc", "8554", "test")
        with self.assertRaises(MODULE.FenceError):
            MODULE.require_one_exact_option(tokens, "-avd", "orbit-2", "test")
        with self.assertRaises(MODULE.FenceError):
            MODULE.require_one_exact_option(tokens + ["-grpc", "9999"], "-grpc", "8554", "test")

    def test_discovery_fence_reports_consistency_without_authentication_claim(self) -> None:
        import os
        import tempfile
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            session = root / "session.json"
            session.write_text("{}", encoding="utf-8")
            executable = root / "emulator" / "qemu" / "darwin-aarch64" / "qemu"
            executable.parent.mkdir(parents=True)
            executable.write_text("", encoding="utf-8")
            executable = executable.resolve()
            discovery = root / "pid_7.ini"
            discovery.write_text(
                "port.serial=5554\n"
                "avd.dir=/tmp/avd\n"
                f"cmdline=\"{executable}\" \"-avd\" \"orbit-1\" \"-grpc\" \"8554\" \"-grpc-use-token\"\n"
                "grpc.port=8554\n"
                "grpc.token=opaque\n"
                f"launcher.dir={executable.parents[2]}\n",
                encoding="utf-8",
            )
            os.chmod(discovery, 0o600)
            binding = MODULE.SessionBinding(
                session_path=session, qa_root=root, adb_path=root / "adb",
                sdk_root=root, adb_server_port=5041, adb_serial="emulator-5554",
                device_id="11111111-1111-4111-8111-111111111111", session_id="s",
                epoch="22222222-2222-4222-8222-222222222222", process_id=7,
                avd_name="orbit-1", grpc_port=8554, process_executable_path=executable,
                process_start_signature="start", discovery_path=discovery,
                process_uid=os.getuid(),
            )
            result = MODULE.verify_discovery(binding)
            self.assertFalse(result["authenticated"])
            self.assertEqual(result["authentication_proof"].split(";", 1)[0], "not_proven")
            discovery.unlink()
            discovery.symlink_to(session)
            with self.assertRaises(MODULE.FenceError):
                MODULE.verify_discovery(binding)

    def test_changed_session_identity_is_a_fence_failure(self) -> None:
        kwargs = dict(
            session_path=pathlib.Path("/tmp/session.json"),
            qa_root=pathlib.Path("/tmp/qa"),
            adb_path=pathlib.Path("/tmp/adb"),
            sdk_root=pathlib.Path("/tmp/sdk"),
            adb_server_port=5038,
            adb_serial="emulator-5554",
            device_id="11111111-1111-4111-8111-111111111111",
            session_id="session-1",
            epoch="22222222-2222-4222-8222-222222222222",
            process_id=10,
            avd_name="meomeo",
            grpc_port=8554,
            process_executable_path=pathlib.Path("/tmp/qemu"),
            process_start_signature="Mon Jan 1 00:00:00 2026",
            discovery_path=pathlib.Path("/tmp/grpc.ini"),
        )
        expected = MODULE.SessionBinding(**kwargs)
        changed = MODULE.SessionBinding(**{**kwargs, "epoch": "33333333-3333-4333-8333-333333333333"})
        self.assertFalse(MODULE.same_session_identity(expected, changed))

    def test_preexisting_probe_is_refused_before_install(self) -> None:
        with self.assertRaisesRegex(MODULE.QAError, "preexisting_probe_refused"):
            MODULE.require_probe_absent(True)
        MODULE.require_probe_absent(False)

        runner = object.__new__(MODULE.GuestQA)
        runner.restore_state = MODULE.RestoreState(
            density_override=None, physical_density=320, font_scale="1.0",
            night_mode=None, system_locales=None, interactive=True,
            camera_permission="unknown", notification_permission="unknown",
        )
        runner.package_state = lambda: {"installed": True}
        install_calls = []
        runner.adb = lambda *args, **kwargs: install_calls.append((args, kwargs))
        runner.artifact = {}
        with self.assertRaisesRegex(MODULE.QAError, "preexisting_probe_refused"):
            runner.ensure_package()
        self.assertEqual(install_calls, [])

    def test_restore_failure_has_nonzero_exit(self) -> None:
        self.assertEqual(MODULE.final_exit_code("completed", "failed"), 1)
        self.assertEqual(MODULE.final_exit_code("completed", "blocked_session_fence"), 1)
        self.assertEqual(MODULE.final_exit_code("completed", "restored"), 0)

    def test_replace_existing_option_is_not_supported(self) -> None:
        parser = MODULE.build_parser()
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                parser.parse_args([
                    "run", "--session", "/tmp/session.json", "--artifact-receipt", "/tmp/receipt.json",
                    "--output", "/tmp/out",
                    "--replace-existing",
                ])

    def test_artifact_receipt_is_required(self) -> None:
        parser = MODULE.build_parser()
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                parser.parse_args(["run", "--session", "/tmp/session.json", "--output", "/tmp/out"])

    def test_profile_selector_defaults_to_all_profiles(self) -> None:
        self.assertEqual(MODULE.select_profiles(None), MODULE.PROFILES)

    def test_profile_selector_accepts_repeatable_known_profiles(self) -> None:
        selected = MODULE.select_profiles(["high-640-font2", "baseline-320-font1"])
        self.assertEqual(
            tuple(profile.name for profile in selected),
            ("high-640-font2", "baseline-320-font1"),
        )
        parser = MODULE.build_parser()
        args = parser.parse_args([
            "run", "--session", "/tmp/session.json",
            "--artifact-receipt", "/tmp/receipt.json", "--output", "/tmp/out",
            "--profile", "high-640-font2", "--profile", "baseline-320-font1",
        ])
        self.assertEqual(
            args.profile_names,
            ["high-640-font2", "baseline-320-font1"],
        )

        physical_args = parser.parse_args([
            "run", "--session", "/tmp/session.json",
            "--artifact-receipt", "/tmp/receipt.json", "--output", "/tmp/out",
            "--check-physical-navigation",
        ])
        self.assertTrue(physical_args.check_physical_navigation)

    def test_profile_selector_rejects_unknown_and_duplicate_profiles(self) -> None:
        with self.assertRaisesRegex(MODULE.QAError, "unknown profile"):
            MODULE.select_profiles(["high-640-font3"])
        with self.assertRaisesRegex(MODULE.QAError, "duplicate profile selector"):
            MODULE.select_profiles(["high-640-font2", "high-640-font2"])
        parser = MODULE.build_parser()
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                parser.parse_args([
                    "run", "--session", "/tmp/session.json",
                    "--artifact-receipt", "/tmp/receipt.json", "--output", "/tmp/out",
                    "--profile", "high-640-font3",
                ])

    def test_selected_profiles_are_recorded_before_guest_mutation(self) -> None:
        binding = MODULE.SessionBinding(
            session_path=pathlib.Path("/tmp/session.json"),
            qa_root=pathlib.Path("/tmp/qa"), adb_path=pathlib.Path("/tmp/adb"),
            sdk_root=pathlib.Path("/tmp/sdk"), adb_server_port=5038,
            adb_serial="emulator-5554", device_id="11111111-1111-4111-8111-111111111111",
            session_id="session-1", epoch="22222222-2222-4222-8222-222222222222",
            process_id=10, avd_name="meomeo", grpc_port=8554,
            process_executable_path=pathlib.Path("/tmp/qemu"),
            process_start_signature="Mon Jan 1 00:00:00 2026",
            discovery_path=pathlib.Path("/tmp/grpc.ini"),
        )
        with tempfile.TemporaryDirectory() as temporary:
            output = pathlib.Path(temporary) / "run"
            runner = MODULE.GuestQA(
                binding,
                {"_receipt_path": "/tmp/receipt.json", "artifact": {"sha256": "a" * 64}},
                output, timeout=1.0, grant_notifications_for_media=False,
                profiles=MODULE.select_profiles(["high-640-font2"]),
            )
            report = json.loads((output / "run.json").read_text(encoding="utf-8"))
            self.assertEqual(report["selected_profiles"], ["high-640-font2"])
            self.assertEqual([item["name"] for item in report["profiles"]], ["high-640-font2"])
            self.assertEqual(
                [item["name"] for item in report["available_profiles"]],
                [item.name for item in MODULE.PROFILES],
            )
            self.assertFalse(report["physical_navigation_check_requested"])

    def test_output_directory_must_be_empty(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as temporary:
            output = pathlib.Path(temporary) / "qa"
            MODULE.prepare_output_directory(output)
            (output / "old.json").write_text("{}", encoding="utf-8")
            with self.assertRaisesRegex(MODULE.QAError, "must be empty"):
                MODULE.prepare_output_directory(output)

    def test_mutation_timeout_is_recorded_before_dispatch(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.remote_prefix = "/data/local/tmp/meomeo-systemui-surface-qa/test"
        runner.mutation_started = False
        runner.mutation_log = []
        runner.report = {"mutation_log": runner.mutation_log}
        runner._write_report = lambda: None
        runner.fence = lambda: None
        runner._raw_command = lambda *args, **kwargs: (_ for _ in ()).throw(
            MODULE.ADBTimeout("timeout"))
        with self.assertRaises(MODULE.ADBTimeout):
            runner.adb(["shell", "input", "keyevent", "KEYCODE_HOME"],
                       label="key-home", mutate=True)
        self.assertTrue(runner.mutation_started)
        self.assertEqual(runner.mutation_log[0]["outcome"], "timeout")

    def test_install_attempt_is_recorded_before_dispatch_timeout(self) -> None:
        runner = object.__new__(MODULE.GuestQA)
        runner.restore_state = MODULE.RestoreState(
            density_override=None, physical_density=320, font_scale="1.0",
            night_mode=None, system_locales=None, interactive=True,
            camera_permission="unknown", notification_permission="unknown",
        )
        runner.package_state = lambda: {"installed": False}
        runner.artifact = {
            "_artifact_path": "/tmp/probe.apk",
            "artifact": {
                "sha256": "a" * 64,
                "signing": {"certificate_sha256": "b" * 64},
            },
        }
        runner.report = {}
        writes = []
        runner._write_report = lambda: writes.append(True)
        runner.adb = lambda *args, **kwargs: (_ for _ in ()).throw(MODULE.ADBTimeout("timeout"))
        with self.assertRaises(MODULE.ADBTimeout):
            runner.ensure_package()
        self.assertTrue(runner.restore_state.install_attempted)
        self.assertFalse(runner.restore_state.installed_by_run)
        self.assertTrue(writes)

    def test_permission_tap_allowlist_is_narrow(self) -> None:
        prefix = "/data/local/tmp/meomeo-systemui-surface-qa/abc"
        self.assertTrue(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "tap", "10", "20"], "tap-permission:allow", prefix,
        ))
        self.assertFalse(MODULE.GuestQA._mutation_is_allowlisted(
            ["shell", "input", "tap", "10", "20"], "arbitrary-tap", prefix,
        ))


class ProcessStartSignatureTests(unittest.TestCase):
    def binding(self):
        from types import SimpleNamespace
        return SimpleNamespace(
            process_id=7, process_executable_path=pathlib.Path("/tmp/qemu"),
            avd_name="owned-qa", grpc_port=8554,
            process_start_signature="Fri Nov 6 01:08:43 2026",
        )

    def verify(self, observed_start, command=None):
        command = command or "/tmp/qemu -avd owned-qa -grpc 8554 -grpc-use-token"
        with mock.patch.object(MODULE.os, "kill"), mock.patch.object(
            MODULE, "process_output", side_effect=[command, observed_start]
        ):
            return MODULE.verify_process(self.binding())

    def test_bsd_single_digit_day_padding_matches_runtime_timestamp(self):
        self.assertIn("owned-qa", self.verify("Fri Nov  6 01:08:43 2026"))

    def test_changed_start_second_still_refuses_process(self):
        with self.assertRaises(MODULE.FenceError):
            self.verify("Fri Nov  6 01:08:44 2026")

    def test_normalized_timestamp_does_not_relax_avd_fence(self):
        with self.assertRaises(MODULE.FenceError):
            self.verify("Fri Nov  6 01:08:43 2026", "/tmp/qemu -avd other -grpc 8554 -grpc-use-token")


if __name__ == "__main__":
    unittest.main()
