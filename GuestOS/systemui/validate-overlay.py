#!/usr/bin/env python3
"""Validate MeoMeoPlayer's SystemUI overlay against a pinned AOSP checkout.

This is a source-contract check. It proves resource/aconfig names are real in
the selected AOSP checkout; it does not claim that an image was built or booted.
"""

from __future__ import annotations

import argparse
import re
import xml.etree.ElementTree as ET
from pathlib import Path


RESOURCE_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
FLAG_NAME = re.compile(r'\bname:\s*"([^"]+)"')


def fail(message: str) -> None:
    raise SystemExit(f"validate-systemui-overlay: error: {message}")


def resource_names(root: Path) -> set[str]:
    names: set[str] = set()
    for path in sorted(root.rglob("*.xml")):
        try:
            tree = ET.parse(path)
        except ET.ParseError as exc:
            fail(f"invalid XML in {path}: {exc}")
        for child in tree.getroot():
            name = child.attrib.get("name")
            if name and RESOURCE_NAME.fullmatch(name):
                names.add(name)
    return names


def overlay_resource_names(root: Path) -> set[str]:
    names: set[str] = set()
    for path in sorted(root.rglob("*.xml")):
        try:
            tree = ET.parse(path)
        except ET.ParseError as exc:
            fail(f"invalid XML in {path}: {exc}")
        for child in tree.getroot():
            name = child.attrib.get("name")
            if not name:
                continue
            if not RESOURCE_NAME.fullmatch(name):
                fail(f"invalid resource name {name!r} in {path}")
            names.add(name)
    return names


def declared_flags(aconfig_dir: Path) -> set[str]:
    names: set[str] = set()
    for path in sorted(aconfig_dir.rglob("*.aconfig")):
        text = path.read_text(encoding="utf-8")
        names.update(FLAG_NAME.findall(text))
    return names


def validate_flag_file(path: Path, declared: set[str]) -> None:
    text = path.read_text(encoding="utf-8")
    if 'package: "com.android.systemui"' not in text:
        fail(f"{path} does not target com.android.systemui")
    names = FLAG_NAME.findall(text)
    if len(names) != 1:
        fail(f"{path} must contain exactly one flag name")
    if names[0] not in declared:
        fail(f"{path} references undeclared SystemUI flag {names[0]!r}")
    if re.search(r"\bstate:\s*ENABLED\b", text) is None:
        fail(f"{path} is not an ENABLED release value")
    if re.search(r"\bpermission:\s*READ_ONLY\b", text) is None:
        fail(f"{path} is not a READ_ONLY release value")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", type=Path, required=True)
    args = parser.parse_args()

    aosp = args.aosp_root.resolve()
    if not aosp.is_dir() or aosp.is_symlink():
        fail(f"AOSP root is not a regular directory: {aosp}")
    systemui_res = aosp / "frameworks/base/packages/SystemUI/res"
    aconfig_dir = aosp / "frameworks/base/packages/SystemUI/aconfig"
    repo_root = Path(__file__).resolve().parents[2]
    overlay = repo_root / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages/SystemUI"
    releaseflags = Path(__file__).resolve().parent / "releaseflags/bp4a/com.android.systemui"
    for required in (systemui_res, aconfig_dir, overlay, releaseflags):
        if not required.is_dir():
            fail(f"required directory is missing: {required}")

    source_resources = resource_names(systemui_res)
    overlaid_resources = overlay_resource_names(overlay / "res")
    missing_resources = sorted(overlaid_resources - source_resources)
    if missing_resources:
        fail("overlay contains resources absent from AOSP SystemUI: " + ", ".join(missing_resources))

    declared = declared_flags(aconfig_dir)
    for path in sorted(releaseflags.glob("*_flag_values.textproto")):
        validate_flag_file(path, declared)

    print(f"SystemUI overlay resources: PASS ({len(overlaid_resources)} names)")
    print(f"SystemUI release flags: PASS ({len(list(releaseflags.glob('*_flag_values.textproto')))} values)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
