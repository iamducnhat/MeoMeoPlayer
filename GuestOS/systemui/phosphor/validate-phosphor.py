#!/usr/bin/env python3
"""Validate the checked-in Phosphor SystemUI resource layer.

The check is deliberately structural.  It verifies the pinned provenance,
VectorDrawable shape and AOSP resource names; it does not claim that an
Android image was compiled, booted or visually accepted.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import xml.etree.ElementTree as ET
from pathlib import Path


ANDROID_NS = "http://schemas.android.com/apk/res/android"
RESOURCE_NAME = re.compile(r"^[a-z][a-z0-9_]*$")
EXPECTED_COMMIT = "2b75f3ad12b420c9504ef05df8d2564a28f8500e"
EXPECTED_WEIGHT = "bold"
EXPECTED_LICENSE = "MIT"

# These AOSP resources carry animation, runtime state, or caller-owned
# identity.  A static Phosphor vector must never silently replace them.
PROTECTED_DYNAMIC_NAMES = {
    "battery_unified_frame.xml",
    "ic_battery_unknown.xml",
    "ic_signal_wifi_off.xml",
    "ic_signal_mobile_data_off.xml",
    "qs_airplane_icon_off.xml",
    "qs_airplane_icon_on.xml",
    "qs_dnd_icon_off.xml",
    "qs_dnd_icon_on.xml",
    "qs_flashlight_icon_off.xml",
    "qs_flashlight_icon_on.xml",
    "qs_hotspot_icon_off.xml",
    "qs_hotspot_icon_on.xml",
    "qs_location_icon_off.xml",
    "qs_location_icon_on.xml",
    "qs_mic_access_off.xml",
    "qs_mic_access_on.xml",
    "qs_screen_record_icon_off.xml",
    "qs_screen_record_icon_on.xml",
}

# The pinned AOSP arrow drawables opt into framework RTL mirroring.  Keep the
# same contract; manually reversing path data here would double-flip them.
AUTO_MIRRORED_RESOURCES = {
    "ic_arrow_back.xml",
    "ic_arrow_forward.xml",
    "ic_legacy_speaker_mute.xml",
    "ic_legacy_speaker_on.xml",
    "ic_volume_off.xml",
}


def fail(message: str) -> None:
    raise SystemExit(f"validate-phosphor-systemui: error: {message}")


def android_attr(element: ET.Element, name: str) -> str | None:
    return element.attrib.get(f"{{{ANDROID_NS}}}{name}")


def load_manifest(path: Path) -> dict:
    if not path.is_file():
        fail(f"provenance manifest is missing: {path}")
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"invalid provenance manifest {path}: {exc}")
    if not isinstance(value, dict):
        fail("provenance manifest must contain an object")
    source = value.get("source")
    if not isinstance(source, dict):
        fail("provenance manifest is missing source metadata")
    for key, expected in (
        ("commit", EXPECTED_COMMIT),
        ("weight", EXPECTED_WEIGHT),
        ("license", EXPECTED_LICENSE),
    ):
        if source.get(key) != expected:
            fail(f"unexpected source {key}: {source.get(key)!r}")
    entries = value.get("entries")
    if not isinstance(entries, list) or not entries:
        fail("provenance manifest has no entries")
    return value


def validate_vector(path: Path) -> None:
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError) as exc:
        fail(f"invalid VectorDrawable {path}: {exc}")
    if root.tag != "vector":
        fail(f"{path} is not a native VectorDrawable")
    expected = {
        "width": "24dp",
        "height": "24dp",
        "viewportWidth": "256",
        "viewportHeight": "256",
    }
    for key, value in expected.items():
        if android_attr(root, key) != value:
            fail(
                f"{path} has unexpected android:{key}: "
                f"{android_attr(root, key)!r} (expected {value!r})"
            )
    if android_attr(root, "tint") != "?android:attr/textColorPrimary":
        fail(f"{path} must use the native SystemUI tint path")
    paths = list(root.findall("path"))
    if not paths:
        fail(f"{path} has no vector paths")
    for path_element in paths:
        if android_attr(path_element, "fillColor") != "#FFFFFFFF":
            fail(f"{path} must leave color to the caller tint")
        if not android_attr(path_element, "pathData"):
            fail(f"{path} contains an empty pathData")


def validate_product(repo_root: Path, manifest: dict) -> int:
    overlay = repo_root / (
        "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/"
        "packages/SystemUI/res/drawable"
    )
    if not overlay.is_dir():
        fail(f"SystemUI drawable overlay is missing: {overlay}")

    entries = manifest["entries"]
    seen: set[str] = set()
    for entry in entries:
        if not isinstance(entry, dict):
            fail("every provenance entry must be an object")
        resource = entry.get("resource")
        if not isinstance(resource, str) or not resource.endswith(".xml"):
            fail(f"invalid resource entry: {resource!r}")
        stem = resource[:-4]
        if not RESOURCE_NAME.fullmatch(stem):
            fail(f"invalid resource name in provenance: {resource!r}")
        if resource in seen:
            fail(f"duplicate provenance resource: {resource}")
        seen.add(resource)
        if resource in PROTECTED_DYNAMIC_NAMES:
            fail(f"dynamic/stateful resource was selected for static replacement: {resource}")
        phosphor = entry.get("phosphor")
        if not isinstance(phosphor, str) or not re.fullmatch(r"[a-z0-9-]+-bold\.svg", phosphor):
            fail(f"resource is not mapped to a Phosphor Bold asset: {resource}")
        vector = overlay / resource
        if not vector.is_file():
            fail(f"provenance resource is missing from overlay: {vector}")
        validate_vector(vector)
        source_url = entry.get("source_url", "")
        expected_source_url = (
            f"https://raw.githubusercontent.com/phosphor-icons/core/"
            f"{EXPECTED_COMMIT}/assets/bold/{phosphor}"
        )
        if source_url != expected_source_url:
            fail(
                f"resource source URL is not pinned to {EXPECTED_COMMIT}: "
                f"{resource}"
            )
        if not re.fullmatch(r"[0-9a-f]{64}", entry.get("source_sha256", "")):
            fail(f"resource has no SHA-256 source digest: {resource}")
        if not re.fullmatch(r"[0-9a-f]{64}", entry.get("vector_sha256", "")):
            fail(f"resource has no SHA-256 vector digest: {resource}")
        vector_digest = hashlib.sha256(vector.read_bytes()).hexdigest()
        if vector_digest != entry["vector_sha256"]:
            fail(
                f"vector digest does not match provenance for {resource}: "
                f"{vector_digest} != {entry['vector_sha256']}"
            )
        expected_auto_mirrored = resource in AUTO_MIRRORED_RESOURCES
        actual_auto_mirrored = android_attr(ET.parse(vector).getroot(), "autoMirrored")
        if expected_auto_mirrored and actual_auto_mirrored != "true":
            fail(f"{resource} must preserve AOSP android:autoMirrored=\"true\"")
        if not expected_auto_mirrored and actual_auto_mirrored is not None:
            fail(f"{resource} must not add an unsolicited android:autoMirrored attribute")
    return len(seen)


def validate_aosp(aosp_root: Path, resources: set[str]) -> None:
    source = aosp_root.resolve() / "frameworks/base/packages/SystemUI/res/drawable"
    if not source.is_dir() or source.is_symlink():
        fail(f"AOSP SystemUI drawable directory is not a regular directory: {source}")
    missing = sorted(resource for resource in resources if not (source / resource).is_file())
    if missing:
        fail("overlay resource is absent from AOSP r4: " + ", ".join(missing))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", type=Path)
    parser.add_argument(
        "--manifest",
        type=Path,
        default=Path(__file__).with_name("provenance.json"),
        help="provenance manifest to validate",
    )
    args = parser.parse_args()
    repo_root = Path(__file__).resolve().parents[3]
    manifest = load_manifest(args.manifest)
    count = validate_product(repo_root, manifest)
    resources = {entry["resource"] for entry in manifest["entries"]}
    print(f"Phosphor SystemUI vectors: PASS ({count} resources)")
    if args.aosp_root is not None:
        validate_aosp(args.aosp_root, resources)
        print("AOSP r4 SystemUI drawable contract: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
