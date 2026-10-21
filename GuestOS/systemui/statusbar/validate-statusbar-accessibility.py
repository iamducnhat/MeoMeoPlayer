#!/usr/bin/env python3
"""Validate the high-density status-bar accessibility contract.

This is a source-contract check.  It proves that the product changes the
resource consumed by AOSP ``SystemBarUtils`` and leaves the icon dimensions
and derived height aliases to the platform.  It does not build an image or
claim that a booted guest rendered correctly.
"""

from __future__ import annotations

import argparse
import re
import xml.etree.ElementTree as ET
from pathlib import Path


RESOURCE_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
OVERLAY_DEFAULT = {"status_bar_height_default": "24sp"}
CORE_REQUIRED = {
    "status_bar_height_default",
    "status_bar_height_portrait",
    "status_bar_height_landscape",
    "status_bar_icon_size_sp",
    "status_bar_system_icon_size",
}
SYSTEMUI_REQUIRED = {
    "status_bar_system_icons_height",
    "status_bar_clock_size",
}
CORE_FORBIDDEN_OVERLAY = {
    "status_bar_height",
    "status_bar_height_portrait",
    "status_bar_height_landscape",
}
SYSTEMUI_FORBIDDEN_OVERLAY = {
    "status_bar_system_icons_height",
    "status_bar_icon_size_sp",
    "status_bar_icon_size",
    "status_bar_clock_size",
}


def fail(message: str) -> None:
    raise SystemExit(f"validate-statusbar-accessibility: error: {message}")


def parse_values(path: Path, *, allow_feature_flag_duplicates: bool = False) -> dict[str, str]:
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError) as exc:
        fail(f"invalid XML in {path}: {exc}")
    if root.tag != "resources":
        fail(f"{path} does not have a resources root")

    values: dict[str, str] = {}
    for child in root:
        name = child.attrib.get("name")
        if not name or not RESOURCE_NAME.fullmatch(name):
            fail(f"invalid resource name {name!r} in {path}")
        text = "" if child.text is None else " ".join(child.text.split())
        if name in values and not allow_feature_flag_duplicates:
            fail(f"duplicate resource {name!r} in {path}")
        values[name] = text
    return values


def values_dir(path: Path, *, allow_feature_flag_duplicates: bool = False) -> dict[str, str]:
    if not path.is_dir():
        fail(f"values directory is missing: {path}")
    values: dict[str, str] = {}
    for xml_path in sorted(path.glob("*.xml")):
        for name, value in parse_values(
            xml_path,
            allow_feature_flag_duplicates=allow_feature_flag_duplicates,
        ).items():
            if name in values and not allow_feature_flag_duplicates:
                fail(f"duplicate resource {name!r} across {path}")
            values[name] = value
    return values


def product_paths(repo_root: Path) -> tuple[Path, Path]:
    base = repo_root / (
        "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base"
    )
    return (
        base / "core/res/res/values",
        base / "packages/SystemUI/res/values",
    )


def validate_product(repo_root: Path) -> None:
    core_values, systemui_values = product_paths(repo_root)
    if not core_values.is_dir():
        fail(f"product core values directory is missing: {core_values}")
    if not systemui_values.is_dir():
        fail(f"product SystemUI values directory is missing: {systemui_values}")

    core = values_dir(core_values)
    if core.get("status_bar_height_default") != OVERLAY_DEFAULT[
        "status_bar_height_default"
    ]:
        fail(
            "product status_bar_height_default must be exactly 24sp; "
            f"found {core.get('status_bar_height_default')!r}"
        )

    missing = sorted(set(OVERLAY_DEFAULT) - set(core))
    if missing:
        fail("product core overlay is missing: " + ", ".join(missing))

    forbidden_core = sorted(CORE_FORBIDDEN_OVERLAY & set(core))
    if forbidden_core:
        fail(
            "product core overlay must not replace derived status-bar aliases: "
            + ", ".join(forbidden_core)
        )

    systemui = values_dir(systemui_values)
    forbidden_systemui = sorted(SYSTEMUI_FORBIDDEN_OVERLAY & set(systemui))
    if forbidden_systemui:
        fail(
            "product SystemUI overlay must keep icon/clock dimensions AOSP-owned: "
            + ", ".join(forbidden_systemui)
        )


def validate_aosp(aosp_root: Path) -> None:
    aosp = aosp_root.resolve()
    if not aosp.is_dir() or aosp.is_symlink():
        fail(f"AOSP root is not a regular directory: {aosp}")

    # Read only the two source files that own the contract. Scanning every XML
    # under values/ would incorrectly reject legitimate AOSP names such as
    # dotted style names in styles.xml; those resources are unrelated to the
    # status-bar geometry being checked here.
    core_path = aosp / "frameworks/base/core/res/res/values/dimens.xml"
    systemui_path = (
        aosp / "frameworks/base/packages/SystemUI/res/values/dimens.xml"
    )
    if not core_path.is_file():
        fail(f"AOSP core dimens.xml is missing: {core_path}")
    if not systemui_path.is_file():
        fail(f"AOSP SystemUI dimens.xml is missing: {systemui_path}")

    # AOSP r4 has feature-flagged duplicate declarations for a few unrelated
    # resources. Resource names remain the contract here; the status-bar
    # declarations being checked are unambiguous.
    core = parse_values(core_path, allow_feature_flag_duplicates=True)
    systemui = parse_values(systemui_path, allow_feature_flag_duplicates=True)

    missing_core = sorted(CORE_REQUIRED - set(core))
    if missing_core:
        fail("AOSP core lacks status-bar resources: " + ", ".join(missing_core))
    missing_systemui = sorted(SYSTEMUI_REQUIRED - set(systemui))
    if missing_systemui:
        fail(
            "AOSP SystemUI lacks status-bar resources: "
            + ", ".join(missing_systemui)
        )

    expected_core = {
        "status_bar_height_default": "24dp",
        "status_bar_height_portrait": "24dp",
        "status_bar_icon_size_sp": "22sp",
        "status_bar_system_icon_size": "15dp",
    }
    for name, expected in expected_core.items():
        if core[name] != expected:
            fail(
                f"unexpected AOSP r4 value for {name}: "
                f"{core[name]!r} (expected {expected!r})"
            )
    if core["status_bar_height_landscape"] != "@dimen/status_bar_height_portrait":
        fail(
            "AOSP r4 status_bar_height_landscape must remain derived from "
            "status_bar_height_portrait"
        )

    expected_systemui = {
        "status_bar_system_icons_height": "@dimen/status_bar_icon_size_sp",
        "status_bar_clock_size": "14sp",
    }
    for name, expected in expected_systemui.items():
        if systemui[name] != expected:
            fail(
                f"unexpected AOSP r4 value for {name}: "
                f"{systemui[name]!r} (expected {expected!r})"
            )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--aosp-root",
        type=Path,
        help="optional AOSP r4 checkout used to resolve the source contract",
    )
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[3]
    validate_product(repo_root)
    print("status-bar accessibility overlay: PASS (status_bar_height_default=24sp)")
    if args.aosp_root is not None:
        validate_aosp(args.aosp_root)
        print("AOSP r4 status-bar resource contract: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
