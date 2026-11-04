#!/usr/bin/env python3
"""Validate the rectangular-display SystemUI fallback against AOSP r4.

This checker intentionally validates source contracts only. The host emulator
must still select ``hw.device.name=meomeo_rectangular``; a static overlay
cannot reliably override a higher-priority runtime Pixel RRO.
"""

from __future__ import annotations

import argparse
import re
import xml.etree.ElementTree as ET
from pathlib import Path


RESOURCE_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")

SYSTEMUI_VALUES = {
    "config_frontBuiltInDisplayCutoutProtection": "",
    "config_protectedCameraId": "",
    "config_protectedPhysicalCameraId": "",
    "config_protectedScreenUniqueId": "",
    "config_innerBuiltInDisplayCutoutProtection": "",
    "config_protectedInnerCameraId": "",
    "config_protectedInnerPhysicalCameraId": "",
    "config_protectedInnerScreenUniqueId": "",
    "config_cameraProtectionExcludedPackages": "",
    "config_enableDisplayCutoutProtection": "false",
}


def fail(message: str) -> None:
    raise SystemExit(f"validate-rectangular-profile: error: {message}")


def parse_values(path: Path) -> dict[str, str]:
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as exc:
        fail(f"invalid XML in {path}: {exc}")
    if root.tag != "resources":
        fail(f"{path} does not have a resources root")

    values: dict[str, str] = {}
    for child in root:
        name = child.attrib.get("name")
        if not name or not RESOURCE_NAME.fullmatch(name):
            fail(f"invalid resource name {name!r} in {path}")
        text = "" if child.text is None else " ".join(child.text.split())
        values[name] = text
    return values


def source_names(aosp_root: Path, relative: str) -> set[str]:
    values_dir = aosp_root / relative
    if not values_dir.is_dir():
        fail(f"AOSP values directory is missing: {values_dir}")
    names: set[str] = set()
    for path in sorted(values_dir.glob("*.xml")):
        try:
            root = ET.parse(path).getroot()
        except ET.ParseError as exc:
            fail(f"invalid XML in AOSP source {path}: {exc}")
        for child in root:
            name = child.attrib.get("name")
            if name:
                names.add(name)
    return names


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", type=Path)
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[3]
    overlay = (
        repo_root
        / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages"
        / "SystemUI/res/values/rectangular_display.xml"
    )
    if not overlay.is_file():
        fail(f"missing SystemUI rectangular fallback: {overlay}")

    values = parse_values(overlay)
    missing = sorted(set(SYSTEMUI_VALUES) - set(values))
    if missing:
        fail("fallback is missing resources: " + ", ".join(missing))
    wrong = sorted(
        name
        for name, expected in SYSTEMUI_VALUES.items()
        if values[name] != expected
    )
    if wrong:
        details = ", ".join(
            f"{name}={values[name]!r} (expected {SYSTEMUI_VALUES[name]!r})"
            for name in wrong
        )
        fail("fallback has unsafe values: " + details)

    if args.aosp_root is not None:
        aosp = args.aosp_root.resolve()
        if not aosp.is_dir() or aosp.is_symlink():
            fail(f"AOSP root is not a regular directory: {aosp}")
        names = source_names(
            aosp, "frameworks/base/packages/SystemUI/res/values"
        )
        absent = sorted(set(SYSTEMUI_VALUES) - names)
        if absent:
            fail("AOSP r4 lacks SystemUI resources: " + ", ".join(absent))

    print(f"rectangular SystemUI fallback: PASS ({len(SYSTEMUI_VALUES)} resources)")
    if args.aosp_root is not None:
        print("AOSP SystemUI resource contract: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
