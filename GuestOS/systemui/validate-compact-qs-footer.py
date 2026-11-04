#!/usr/bin/env python3
"""Validate the source and overlay contract for the compact QS footer fix.

This checker is intentionally source-only.  It validates the exact AOSP r4
footer patch, the narrow-profile resource selection, and the retained 48dp
interaction floor.  A passing check does not prove a compiled or booted guest
rendered the footer without animation overlap.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import re
from pathlib import Path
import subprocess
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
OVERLAY = ROOT / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages/SystemUI"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-footer-accessibility.patch"
HELPER = ROOT / "GuestOS/systemui/apply-compact-qs-footer-patch.py"
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-footer-accessibility.json"
SOURCE_RELATIVE = Path(
    "packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/"
    "FooterActions.kt"
)


def fail(message: str) -> None:
    raise SystemExit(f"validate-systemui-compact-qs-footer: error: {message}")


def require_file(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_file():
        fail(f"{description} is missing or symlinked: {path}")


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def parse_values(path: Path) -> dict[str, str]:
    require_file(path, "overlay resource file")
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as error:
        fail(f"invalid XML in {path}: {error}")
    values: dict[str, str] = {}
    for child in root:
        name = child.attrib.get("name")
        if name:
            values[name] = "" if child.text is None else " ".join(child.text.split())
    return values


def validate_aosp_footer_resources(systemui_res: Path) -> None:
    """Validate the base and landscape AOSP r4 resource contracts separately.

    Android resource qualifiers are selected by the framework at runtime.  A
    recursive, last-file-wins merge is therefore not a valid way to inspect
    them: the legitimate ``values-land`` override for ``qs_footer_padding``
    is 14dp while the unqualified resource is 20dp.  Keep the exact files
    distinct so a qualified value cannot silently replace the base contract.
    """

    base_values = parse_values(systemui_res / "values/dimens.xml")
    landscape_values = parse_values(systemui_res / "values-land/dimens.xml")
    for name, expected in (
        ("qs_footer_padding", "20dp"),
        ("qs_footer_action_button_size", "48dp"),
        ("footer_actions_height", "60dp"),
    ):
        actual = base_values.get(name)
        if actual != expected:
            fail(
                f"AOSP r4 values/dimens.xml {name} is {actual!r}, expected {expected}"
            )
    landscape_padding = landscape_values.get("qs_footer_padding")
    if landscape_padding != "14dp":
        fail(
            "AOSP r4 values-land/dimens.xml qs_footer_padding is "
            f"{landscape_padding!r}, expected 14dp"
        )


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_compact_qs_footer_patch", HELPER)
    if spec is None or spec.loader is None:
        fail(f"could not load helper: {HELPER}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def validate_patch(helper) -> None:
    require_file(PATCH, "compact QS footer source patch")
    if sha256(PATCH) != helper.PATCH_SHA256:
        fail(f"patch hash drifted: {sha256(PATCH)} != {helper.PATCH_SHA256}")
    text = PATCH.read_text(encoding="utf-8")
    paths = re.findall(r"^diff --git a/(.+?) b/(.+?)$", text, re.MULTILINE)
    expected = str(Path("frameworks/base") / SOURCE_RELATIVE)
    if paths != [(expected, expected)]:
        fail(f"patch touches unexpected paths: {paths!r}")
    added = [line for line in text.splitlines() if line.startswith("+") and not line.startswith("+++")]
    if sum(line[1:].strip() == ".fillMaxWidth()" for line in added) != 2:
        fail("patch must add fillMaxWidth to both native footer text rows")
    if any(
        line.startswith("-")
        and any(token in line for token in ("AnimatedContent", "TextOverflow", "maxLines", "contentDescription", "onClick"))
        for line in text.splitlines()
    ):
        fail("patch removes an AOSP animation, ellipsis, or semantic contract")
    # The patch context is intentionally narrow; the untouched source retains
    # the native AnimatedContent, maxLines=1 and ellipsis contract.
    if any(re.search(r"(navigation|quickstep|recents|launcher)", path, re.I) for pair in paths for path in pair):
        fail("navigation or launcher source entered the footer patch")


def validate_overlay(aosp_root: Path | None) -> None:
    compact = parse_values(OVERLAY / "res/values-land/dimens.xml")
    intermediate = parse_values(OVERLAY / "res/values-h300dp-land/dimens.xml")
    regular = parse_values(OVERLAY / "res/values-h400dp-land/dimens.xml")
    if compact.get("qs_footer_padding") != "8dp":
        fail(f"short landscape footer padding is {compact.get('qs_footer_padding')!r}, expected 8dp")
    for profile, values in (("h300dp-land", intermediate), ("h400dp-land", regular)):
        if values.get("qs_footer_padding") != "20dp":
            fail(f"{profile} footer padding does not restore native 20dp")
    if compact.get("overlay_qs_layout_brightness_thumb_height") != "48dp":
        fail("compact brightness interaction floor marker drifted from 48dp")
    for name, value in (
        ("notification_min_interaction_height", parse_values(OVERLAY / "res/values/dimens.xml").get("notification_min_interaction_height")),
        ("volume_dialog_tap_target_size", parse_values(OVERLAY / "res/values/dimens.xml").get("volume_dialog_tap_target_size")),
    ):
        if value != "48dp":
            fail(f"{name} is {value!r}, expected 48dp")
    if aosp_root is None:
        return
    aosp = aosp_root.resolve()
    systemui_res = aosp / "frameworks/base/packages/SystemUI/res"
    source = aosp / "frameworks/base" / SOURCE_RELATIVE
    if not systemui_res.is_dir() or systemui_res.is_symlink():
        fail(f"AOSP SystemUI resource directory is missing or symlinked: {systemui_res}")
    if not source.is_file() or source.is_symlink():
        fail(f"AOSP footer source is missing or symlinked: {source}")
    try:
        revision = subprocess.check_output(
            ["git", "-C", str(aosp / "frameworks/base"), "rev-parse", "HEAD"],
            text=True,
            stderr=subprocess.STDOUT,
        ).strip()
    except (OSError, subprocess.CalledProcessError) as error:
        fail(f"could not read frameworks/base revision: {error}")
    helper = load_helper()
    if revision != helper.SYSTEMUI_PROJECT_REVISION:
        fail(f"AOSP frameworks/base revision is {revision}, expected {helper.SYSTEMUI_PROJECT_REVISION}")
    current = sha256(source)
    if current not in {helper.SOURCE_BEFORE_SHA256, helper.SOURCE_AFTER_SHA256}:
        fail(f"AOSP footer source is neither the reviewed preimage nor postimage: {current}")
    validate_aosp_footer_resources(systemui_res)
    source_text = source.read_text(encoding="utf-8")
    for token in ("transition.AnimatedContent", "maxLines = 1", "TextOverflow.Ellipsis"):
        if token not in source_text:
            fail(f"AOSP footer source lost native {token} contract")


def validate_provenance(helper) -> None:
    require_file(PROVENANCE, "footer provenance")
    import json

    value = json.loads(PROVENANCE.read_text(encoding="utf-8"))
    if value.get("schema") != "meomeoplayer.android16-systemui-compact-qs-footer-accessibility.v1":
        fail("provenance schema drifted")
    if value.get("patch", {}).get("sha256") != helper.PATCH_SHA256:
        fail("provenance patch hash does not match the helper")
    if value.get("helper", {}).get("sha256") != sha256(HELPER):
        fail("provenance helper hash does not match the helper")
    if value.get("runtime_verified") is not False:
        fail("provenance must keep runtime_verified=false until live QA")
    if value.get("layout_contract", {}).get("footer_action_button_dp") != 48:
        fail("provenance interaction floor drifted")
    if value.get("layout_contract", {}).get("font_scale_clamped") is not False:
        fail("provenance must preserve font scale")
    if value.get("layout_contract", {}).get("navigation_touched") is not False:
        fail("provenance must exclude navigation")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", type=Path)
    args = parser.parse_args()
    helper = load_helper()
    validate_patch(helper)
    validate_overlay(args.aosp_root)
    validate_provenance(helper)
    print("compact QS footer source patch: PASS")
    print("compact QS footer overlay: PASS (8dp compact padding, native 48dp action floor)")
    print("runtime_verified=false (source contract only)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
