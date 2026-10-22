#!/usr/bin/env python3
"""Create and validate the smallest post-GPU Android visual QA matrix.

This module is deliberately an offline planner.  It never starts a guest,
connects to ADB, changes a setting, captures a screenshot, or opens a UI.  A
live worker can consume the command templates in the generated JSON after it
has bound an explicit disposable guest session.

The plan is intentionally smaller than the complete visual acceptance envelope
in ``Documentation/GuestVisualDesign.md``.  It covers the high-risk pairwise
interactions that caused the reported launcher overlap (low/high density,
200% text, dark mode, RTL, and a restored baseline), while recording portrait
as a known transport limitation.  The full six-density and system-surface
matrix remains a later acceptance pass.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys
from typing import Any, NoReturn


PLAN_SCHEMA = "meomeoplayer.guest-visual-matrix-plan.v1"
EXPECTED_MEMBERSHIP_SCHEMA = "meomeoplayer.b629-image-membership-readonly.v1"
EXPECTED_HOME = {
    "package": "dev.meomeoplayer.home",
    "version_name": "0.9.4",
    "version_code": 2026102208,
}
EXPECTED_ROOT = {
    "package": "dev.meomeoplayer.root",
    "version_name": "0.5.8",
    "version_code": 2026102207,
}
DEFAULT_MEMBERSHIP = Path(
    "Documentation/PrivateRecovery/AndroidImageMembership-20261022.json"
)
MIN_LOGICAL_EDGE_DP = 225


class MatrixPlanError(RuntimeError):
    """The offline plan or its image membership binding is incomplete."""


def fail(message: str) -> NoReturn:
    raise MatrixPlanError(message)


def _read_json(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"cannot read JSON membership {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"JSON membership must be an object: {path}")
    return value


def _expected_app(membership: dict[str, Any], key: str, expected: dict[str, Any]) -> dict[str, Any]:
    apps = membership.get("apps")
    if not isinstance(apps, list):
        fail("image membership has no apps list")
    matches = [
        item
        for item in apps
        if isinstance(item, dict) and item.get("expected_package") == expected["package"]
    ]
    if len(matches) != 1:
        fail(f"image membership must contain one {key} app entry")
    item = matches[0]
    for field in ("expected_version_name", "expected_version_code"):
        if item.get(field) != expected[field.replace("expected_", "")]:
            fail(
                f"{key} membership {field} is {item.get(field)!r}; "
                f"expected {expected[field.replace('expected_', '')]!r}"
            )
    observed = item.get("aapt_dump_badging")
    if not isinstance(observed, dict):
        fail(f"{key} membership has no aapt_dump_badging result")
    for field in ("package", "version_name", "version_code"):
        if observed.get(field) != expected[field]:
            fail(
                f"{key} badging {field} is {observed.get(field)!r}; "
                f"expected {expected[field]!r}"
            )
    digest = item.get("sha256")
    if not isinstance(digest, str) or len(digest) != 64:
        fail(f"{key} membership does not contain a 256-bit APK digest")
    return {
        "package": expected["package"],
        "version_name": expected["version_name"],
        "version_code": expected["version_code"],
        "apk_sha256": digest,
        "path_in_image": item.get("path_in_image"),
    }


def load_membership(path: Path, root: Path) -> dict[str, Any]:
    """Validate the tracked, read-only b629 image membership receipt.

    Only non-sensitive identity and digest fields are copied into the plan.
    The receipt's absolute source/output paths are intentionally omitted so a
    plan can be attached to a QA artifact without leaking a workstation path.
    """

    membership_path = path.expanduser().resolve(strict=True)
    membership = _read_json(membership_path)
    if membership.get("schema") != EXPECTED_MEMBERSHIP_SCHEMA:
        fail(
            "unexpected image membership schema: "
            f"{membership.get('schema')!r}; expected {EXPECTED_MEMBERSHIP_SCHEMA!r}"
        )
    for flag in ("all_sha256_match", "all_zip_valid", "all_actual_identity_matches"):
        if membership.get(flag) is not True:
            fail(f"image membership is not proven for {flag}")
    image_sha = membership.get("source_image_sha256_from_receipt")
    if not isinstance(image_sha, str) or len(image_sha) != 64:
        fail("image membership has no source image SHA-256")

    home = _expected_app(membership, "home", EXPECTED_HOME)
    root_app = _expected_app(membership, "root", EXPECTED_ROOT)
    try:
        relative_membership = membership_path.relative_to(root.expanduser().resolve())
    except ValueError:
        relative_membership = Path(membership_path.name)
    return {
        "release_label": "b629 / Home094 / Root058",
        "source_image_sha256": image_sha,
        "membership_file": relative_membership.as_posix(),
        "home": home,
        "root": root_app,
    }


def _case(
    case_id: str,
    *,
    width: int,
    height: int,
    dpi: int,
    font_scale: float,
    theme: str,
    rtl: bool,
    status: str = "required",
    surfaces: tuple[str, ...] = ("home", "root"),
    reason: str | None = None,
) -> dict[str, Any]:
    logical_width = width * 160 / dpi
    logical_height = height * 160 / dpi
    value: dict[str, Any] = {
        "id": case_id,
        "status": status,
        "display": {
            "width_px": width,
            "height_px": height,
            "density_dpi": dpi,
            "logical_width_dp": logical_width,
            "logical_height_dp": logical_height,
        },
        "font_scale": font_scale,
        "theme": theme,
        "rtl": rtl,
        "target_state": {
            "wm_size": f"{width}x{height}",
            "wm_density": dpi,
            "font_scale": str(font_scale),
            "ui_night_mode": "yes" if theme == "dark" else "no",
            "debug_force_rtl": 1 if rtl else 0,
            "system_locales": "preserve-captured-value",
        },
        "surfaces": list(surfaces),
        "restore_after_case": True,
    }
    if reason is not None:
        value["reason"] = reason
    return value


def _commands() -> dict[str, Any]:
    """Return shell templates for a live worker; this function never executes them."""

    adb = '"${MEOMEOPLAYER_ADB}"'
    host = '"${MEOMEOPLAYER_ADB_HOST}"'
    port = '"${MEOMEOPLAYER_ADB_SERVER_PORT}"'
    serial = '"${MEOMEOPLAYER_SERIAL}"'
    base = f"{adb} -H {host} -P {port} -s {serial}"
    shell = f"{base} shell"
    return {
        "placeholders": {
            "MEOMEOPLAYER_ADB": "canonical private ADB executable resolved from the bound session",
            "MEOMEOPLAYER_ADB_HOST": "host recorded by the bound session; normally 127.0.0.1",
            "MEOMEOPLAYER_ADB_SERVER_PORT": "private adbServerPort recorded by the bound session; never the default 5037",
            "MEOMEOPLAYER_SERIAL": "serial from the same bound session; never a guessed emulator-5554",
            "CASE_DIR": "per-case output directory created by the live worker",
        },
        "session_binding": {
            "required_record_fields": [
                "adb_path",
                "adbServerPort",
                "session.adbSerial",
                "session.deviceID",
                "session.epoch",
            ],
            "source_contract": "Documentation/ADB.md and Scripts/run-performance-workloads.py:429-471",
            "private_port_guard": "Reject a missing, default (5037), non-integer, or session-mismatched adbServerPort before any command is built.",
        },
        "session_guards": [
            f"{shell} cat /proc/sys/kernel/random/boot_id",
            f"{shell} getprop ro.build.fingerprint",
            f"{shell} cmd package resolve-activity --brief --user 0 -a android.intent.action.MAIN -c android.intent.category.HOME",
            f"{shell} dumpsys activity services dev.meomeoplayer.root/.RootConsentService",
        ],
        "state_capture": [
            f"{shell} wm size",
            f"{shell} wm density",
            f"{shell} settings get system font_scale",
            f"{shell} settings get secure ui_night_mode",
            f"{shell} cmd uimode night",
            f"{shell} settings get global debug.force_rtl",
            f"{shell} getprop debug.force_rtl",
            f"{shell} settings get system system_locales",
        ],
        "state_mutation": [
            f"{shell} wm size <WIDTH>x<HEIGHT>",
            f"{shell} wm density <DPI>",
            f"{shell} settings put system font_scale <FONT_SCALE>",
            f"{shell} cmd uimode night <yes|no>",
            f"{shell} am force-stop dev.meomeoplayer.home",
        ],
        "restore_command_templates": [
            f"{shell} wm size <CAPTURED_OVERRIDE_SIZE> OR {shell} wm size reset",
            f"{shell} wm density <CAPTURED_OVERRIDE_DENSITY> OR {shell} wm density reset",
            f"{shell} settings put system font_scale <CAPTURED_FONT_SCALE> OR {shell} settings delete system font_scale",
            f"{shell} settings put secure ui_night_mode <CAPTURED_UI_NIGHT_MODE>",
            f"{shell} settings put global debug.force_rtl <CAPTURED_DEBUG_FORCE_RTL> OR {shell} settings delete global debug.force_rtl",
            f"{shell} setprop debug.force_rtl <CAPTURED_DEBUG_FORCE_RTL>",
        ],
        "screenshot": (
            f"{base} exec-out screencap -p > \"${{CASE_DIR}}/<SURFACE>.png\""
        ),
        "launch": {
            "home": f"{shell} am start -W -n dev.meomeoplayer.home/.MainActivity",
            "root": f"{shell} am start -W -n dev.meomeoplayer.root/.MainActivity",
            "home_key": f"{shell} input keyevent KEYCODE_HOME",
        },
        "restore_rules": {
            "wm_size": (
                "if captured output contains an Override size, run `wm size <captured "
                "override>`; otherwise run `wm size reset`"
            ),
            "wm_density": (
                "if captured output contains an Override density, run `wm density "
                "<captured override>`; otherwise run `wm density reset`"
            ),
            "font_scale": (
                "if captured value is literal `null`, run `settings delete system "
                "font_scale`; otherwise restore the exact captured value"
            ),
            "ui_night_mode": (
                "run `settings put secure ui_night_mode <captured value>`, then "
                "verify `settings get secure ui_night_mode` and `cmd uimode night`; "
                "fail closed if the value is not recognized"
            ),
            "debug_force_rtl": (
                "if captured value is literal `null`, run `settings delete global "
                "debug.force_rtl`; otherwise restore the exact captured setting and "
                "the captured `debug.force_rtl` property"
            ),
            "system_locales": "never mutate this key; compare exact captured bytes after every restore",
        },
        "post_restore_guards": [
            "wm size and wm density match the captured override/default state exactly",
            "font_scale, ui_night_mode and debug.force_rtl match their captured values",
            "system_locales is byte-for-byte equal to the preflight value",
            "boot_id and ro.build.fingerprint still match the bound session",
        ],
    }


def _surfaces() -> dict[str, Any]:
    return {
        "home": {
            "launch": "launch.home or launch.home_key",
            "capture": "screenshot with SURFACE=home",
        },
        "root": {
            "launch": "launch.root",
            "capture": "screenshot with SURFACE=root",
        },
        "search_results": {
            "interaction": "focus the native SearchView, enter a known installed-app query, then capture",
            "capture": "screenshot with SURFACE=search-results",
        },
        "search_empty": {
            "interaction": "focus the native SearchView, enter a query with no matches, then capture",
            "capture": "screenshot with SURFACE=search-empty",
        },
        "consent": {
            "interaction": "issue a real RootProbe request and capture the native Allow once/Always allow/Deny prompt; never auto-approve",
            "capture": "screenshot with SURFACE=consent",
        },
    }


def _rtl_activation_contract() -> dict[str, Any]:
    """Record the official activation sequence without pretending shell writes are enough."""

    return {
        "status": "blocked_known_activation_limitation",
        "source": "https://android.googlesource.com/platform/packages/apps/Settings/+/master/src/com/android/settings/development/RtlLayoutPreferenceController.java",
        "official_operations": [
            "Settings.Global.putInt(Settings.Global.DEVELOPMENT_FORCE_RTL, 1)",
            "DisplayProperties.debug_force_rtl(true)",
            "LocalePicker.updateLocales(current Configuration locales)",
        ],
        "why_shell_settings_put_is_insufficient": (
            "The official controller performs the property write and locale/configuration "
            "refresh in addition to the global setting. This checkout has no privileged "
            "helper that invokes LocalePicker.updateLocales, and no live readback proving "
            "that a shell-only sequence recreated every target process."
        ),
        "required_readback": [
            "settings get global debug.force_rtl equals 1",
            "getprop debug.force_rtl equals 1",
            "a freshly recreated Home and Root view reports RTL layout direction",
        ],
        "allowed_until_fixed": "Keep RTL as blocked; do not count it as rendered coverage.",
    }


def build_plan(root: Path, membership_path: Path | None = None) -> dict[str, Any]:
    """Build a deterministic plan bound to the current b629 app identities."""

    root = root.expanduser().resolve(strict=True)
    membership = load_membership(
        membership_path or (root / DEFAULT_MEMBERSHIP), root
    )
    cases = [
        _case(
            "baseline-restored",
            width=1600,
            height=900,
            dpi=240,
            font_scale=1.0,
            theme="light",
            rtl=False,
            surfaces=("home", "search_results", "search_empty", "root", "consent"),
        ),
        _case(
            "baseline-dark",
            width=1600,
            height=900,
            dpi=240,
            font_scale=1.0,
            theme="dark",
            rtl=False,
            surfaces=("home", "root", "consent"),
        ),
        _case(
            "low-density",
            width=1600,
            height=900,
            dpi=72,
            font_scale=1.0,
            theme="light",
            rtl=False,
            surfaces=("home", "root"),
        ),
        _case(
            "high-density",
            width=1600,
            height=900,
            dpi=640,
            font_scale=1.0,
            theme="light",
            rtl=False,
            surfaces=("home", "root"),
        ),
        _case(
            "high-density-font2",
            width=1600,
            height=900,
            dpi=640,
            font_scale=2.0,
            theme="light",
            rtl=False,
            surfaces=("home", "search_empty", "root"),
        ),
        _case(
            "high-density-font2-dark-rtl",
            width=1600,
            height=900,
            dpi=640,
            font_scale=2.0,
            theme="dark",
            rtl=True,
            status="blocked_known_activation_limitation",
            surfaces=(),
            reason=(
                "AOSP Force RTL requires the global debug.force_rtl setting, the "
                "debug.force_rtl system property, and LocalePicker.updateLocales; "
                "the current checkout has no privileged helper or live readback "
                "for that complete sequence, so this is not rendered coverage"
            ),
        ),
        _case(
            "portrait-known-abi-limitation",
            width=900,
            height=1600,
            dpi=240,
            font_scale=1.0,
            theme="light",
            rtl=False,
            status="blocked_known_abi_limitation",
            surfaces=(),
            reason=(
                "mm_surface_metadata_t and the Swift Metal/input transport carry "
                "width/height but no orientation; do not claim portrait visual or "
                "touch acceptance until that ABI is extended"
            ),
        ),
    ]
    plan: dict[str, Any] = {
        "schema": PLAN_SCHEMA,
        "offline_only": True,
        "release": membership,
        "support_policy": {
            "minimum_logical_edge_dp": MIN_LOGICAL_EDGE_DP,
            "allowed_density_endpoints": [72, 160, 240, 320, 480, 640],
            "allowed_font_scales": [1.0, 1.3, 2.0],
            "note": "This bounded plan is pairwise coverage, not the full six-density acceptance matrix.",
        },
        "state_contract": {
            "capture_before_first_case": True,
            "restore_after_every_case": True,
            "abort_on_restore_guard_failure": True,
            "locale_policy": "capture and compare system_locales; no case mutates locale",
            "commands": _commands(),
        },
        "rtl_activation": _rtl_activation_contract(),
        "surfaces": _surfaces(),
        "cases": cases,
        "acceptance_gates": [
            "Every required case has actual rendered screenshots for each listed surface.",
            "Every case has pre/post state JSON and the post-restore guard passes.",
            "Record image identity, guest build fingerprint, boot_id and runtime epoch per case.",
            "Do not treat a screenshot as evidence of GPU stability, 240 FPS, Play Integrity, or long-run memory behavior.",
            "Portrait remains untestable under the current display/input ABI and must stay blocked rather than silently skipped.",
        ],
    }
    validate_plan(plan)
    return plan


def _is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def validate_plan(plan: dict[str, Any]) -> None:
    """Validate matrix completeness without touching a runtime."""

    if plan.get("schema") != PLAN_SCHEMA:
        fail("wrong visual matrix plan schema")
    if plan.get("offline_only") is not True:
        fail("planner output must be explicitly offline_only")
    release = plan.get("release")
    if not isinstance(release, dict) or release.get("release_label") != "b629 / Home094 / Root058":
        fail("plan is not bound to b629 / Home094 / Root058")
    cases = plan.get("cases")
    if not isinstance(cases, list) or not cases:
        fail("visual matrix has no cases")
    ids: set[str] = set()
    for case in cases:
        if not isinstance(case, dict):
            fail("visual matrix case must be an object")
        case_id = case.get("id")
        if not isinstance(case_id, str) or not case_id or case_id in ids:
            fail(f"invalid or duplicate visual matrix case id: {case_id!r}")
        ids.add(case_id)
        display = case.get("display")
        if not isinstance(display, dict):
            fail(f"case {case_id} has no display")
        width = display.get("width_px")
        height = display.get("height_px")
        dpi = display.get("density_dpi")
        if not all(isinstance(value, int) and value > 0 for value in (width, height, dpi)):
            fail(f"case {case_id} has invalid display dimensions")
        logical_width = width * 160 / dpi
        logical_height = height * 160 / dpi
        if logical_width < MIN_LOGICAL_EDGE_DP or logical_height < MIN_LOGICAL_EDGE_DP:
            fail(f"case {case_id} violates the {MIN_LOGICAL_EDGE_DP}dp logical edge floor")
        if display.get("logical_width_dp") != logical_width or display.get("logical_height_dp") != logical_height:
            fail(f"case {case_id} has stale logical dimensions")
        if dpi not in {72, 160, 240, 320, 480, 640}:
            fail(f"case {case_id} uses an undocumented density endpoint: {dpi}")
        if case.get("font_scale") not in {1.0, 1.3, 2.0}:
            fail(f"case {case_id} uses an undocumented font scale")
        if case.get("theme") not in {"light", "dark"}:
            fail(f"case {case_id} has no light/dark theme")
        if not isinstance(case.get("rtl"), bool):
            fail(f"case {case_id} has no boolean RTL state")
        target_state = case.get("target_state")
        if not isinstance(target_state, dict):
            fail(f"case {case_id} has no explicit target state")
        expected_target = {
            "wm_size": f"{width}x{height}",
            "wm_density": dpi,
            "font_scale": str(case["font_scale"]),
            "ui_night_mode": "yes" if case["theme"] == "dark" else "no",
            "debug_force_rtl": 1 if case["rtl"] else 0,
            "system_locales": "preserve-captured-value",
        }
        if target_state != expected_target:
            fail(f"case {case_id} target state does not match its flags")
        if case.get("status") not in {
            "required",
            "blocked_known_abi_limitation",
            "blocked_known_activation_limitation",
        }:
            fail(f"case {case_id} has an unknown status")
        if case.get("restore_after_case") is not True:
            fail(f"case {case_id} must restore state before the next case")
        if str(case.get("status", "")).startswith("blocked_") and case.get("surfaces"):
            fail(f"blocked case {case_id} cannot claim rendered surfaces")
        if str(case.get("status", "")).startswith("blocked_") and not case.get("reason"):
            fail(f"blocked case {case_id} must state its blocking reason")

    required = {case["id"] for case in cases if case.get("status") == "required"}
    required_ids = {
        "baseline-restored",
        "baseline-dark",
        "low-density",
        "high-density",
        "high-density-font2",
    }
    if not required_ids.issubset(required):
        fail(f"matrix is missing required pairwise cases: {sorted(required_ids - required)}")
    if not any(
        case["display"]["height_px"] > case["display"]["width_px"]
        and case.get("status") == "blocked_known_abi_limitation"
        for case in cases
    ):
        fail("portrait must be recorded as a blocked ABI case")
    if not any(case["display"]["density_dpi"] == 72 for case in cases):
        fail("matrix has no low-density endpoint")
    if not any(case["display"]["density_dpi"] == 640 for case in cases):
        fail("matrix has no high-density endpoint")
    if not any(case["font_scale"] == 2.0 for case in cases):
        fail("matrix has no font-scale-2 stress case")
    rtl_cases = [case for case in cases if case["rtl"]]
    if not rtl_cases:
        fail("matrix has no RTL stress case")
    if any(case.get("status") == "required" for case in rtl_cases):
        fail("RTL cannot be required until the official activation sequence is available")
    if not all(case.get("status") == "blocked_known_activation_limitation" for case in rtl_cases):
        fail("RTL stress cases must be explicitly blocked when activation is unavailable")
    if not any(case["theme"] == "dark" for case in cases):
        fail("matrix has no dark-theme case")
    if not any(case["theme"] == "light" for case in cases):
        fail("matrix has no light-theme case")
    if not isinstance(plan.get("state_contract"), dict):
        fail("matrix has no state contract")
    commands = plan["state_contract"].get("commands")
    if not isinstance(commands, dict):
        fail("matrix state contract has no commands")
    for key in ("state_capture", "state_mutation", "restore_rules", "post_restore_guards"):
        if not commands.get(key):
            fail(f"matrix state contract has no {key}")
    if plan["state_contract"].get("locale_policy") != "capture and compare system_locales; no case mutates locale":
        fail("matrix must preserve locale rather than silently changing it")
    rtl_contract = plan.get("rtl_activation")
    if not isinstance(rtl_contract, dict) or rtl_contract.get("status") != "blocked_known_activation_limitation":
        fail("matrix must keep RTL blocked until its activation contract is implemented")
    official_operations = " ".join(rtl_contract.get("official_operations", []))
    for operation in (
        "Settings.Global.putInt",
        "DisplayProperties.debug_force_rtl",
        "LocalePicker.updateLocales",
    ):
        if operation not in official_operations:
            fail(f"RTL contract is missing official operation {operation}")


def _default_root() -> Path:
    return Path(__file__).resolve().parents[1]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=_default_root(),
        help="recovery checkout containing Documentation/PrivateRecovery (offline only)",
    )
    parser.add_argument("--membership", type=Path, help="tracked image membership JSON")
    parser.add_argument("--output", type=Path, help="write JSON here instead of stdout")
    args = parser.parse_args(argv)
    try:
        plan = build_plan(args.root, args.membership)
        encoded = json.dumps(plan, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        if args.output:
            destination = args.output.expanduser()
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_text(encoded, encoding="utf-8")
        else:
            sys.stdout.write(encoded)
    except MatrixPlanError as exc:
        print(f"plan-guest-visual-matrix: error: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
