#!/usr/bin/env python3
"""Generate the checked-in SystemUI Phosphor Bold VectorDrawables.

This is a release-time source tool, not an Android build action.  Its input
is pinned to one upstream commit so the generated resources are reviewable and
offline builds remain deterministic.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path


PHOSPHOR_REPOSITORY = "https://github.com/phosphor-icons/core"
PHOSPHOR_RAW = "https://raw.githubusercontent.com/phosphor-icons/core"
PHOSPHOR_COMMIT = "2b75f3ad12b420c9504ef05df8d2564a28f8500e"
# Resource names are AOSP r4 SystemUI resources.  Each value is a pinned
# Phosphor Bold source basename without the .svg suffix.
MAPPING: dict[str, str] = {
    "ic_settings.xml": "gear-bold",
    "ic_settings_24dp.xml": "gear-bold",
    "ic_qs_footer_settings.xml": "gear-bold",
    "ic_qs_footer_power.xml": "power-bold",
    "ic_qs_footer_info.xml": "info-bold",
    "ic_qs_plus.xml": "plus-bold",
    "ic_qs_minus.xml": "minus-bold",
    "ic_add.xml": "plus-bold",
    "ic_remove.xml": "minus-bold",
    "ic_close.xml": "x-bold",
    "ic_check.xml": "check-bold",
    "ic_arrow_back.xml": "arrow-left-bold",
    "ic_arrow_forward.xml": "arrow-right-bold",
    "ic_more_vert.xml": "dots-three-vertical-bold",
    "ic_menu.xml": "list-bold",
    "ic_volume_media.xml": "speaker-high-bold",
    "ic_volume_media_low.xml": "speaker-low-bold",
    "ic_volume_media_mute.xml": "speaker-slash-bold",
    "ic_volume_off.xml": "speaker-slash-bold",
    "ic_volume_ringer.xml": "bell-ringing-bold",
    "ic_volume_ringer_mute.xml": "bell-slash-bold",
    "ic_volume_ringer_vibrate.xml": "vibrate-bold",
    "ic_volume_system.xml": "speaker-high-bold",
    "ic_volume_system_mute.xml": "speaker-slash-bold",
    "ic_ring_volume.xml": "bell-bold",
    "ic_ring_volume_off.xml": "bell-slash-bold",
    "ic_legacy_speaker_on.xml": "speaker-high-bold",
    "ic_legacy_speaker_mute.xml": "speaker-slash-bold",
    "ic_legacy_volume_ringer_vibrate.xml": "vibrate-bold",
    "ic_speaker_on.xml": "speaker-high-bold",
    "ic_speaker_mute.xml": "speaker-slash-bold",
    "ic_speaker_rounded.xml": "speaker-simple-high-bold",
    "ic_volume_alarm.xml": "alarm-bold",
    "ic_volume_alarm_mute.xml": "bell-slash-bold",
    "ic_media_settings.xml": "gear-bold",
}

# These resources are direction-aware in the pinned AOSP source.  Preserve
# the source contract so the same drawable remains correct in RTL layouts.
AUTO_MIRRORED_RESOURCES = {
    "ic_arrow_back.xml",
    "ic_arrow_forward.xml",
    "ic_legacy_speaker_mute.xml",
    "ic_legacy_speaker_on.xml",
    "ic_volume_off.xml",
}


def fetch_svg(icon: str) -> tuple[bytes, str]:
    relative = f"assets/bold/{icon}.svg"
    url = f"{PHOSPHOR_RAW}/{PHOSPHOR_COMMIT}/{relative}"
    request = urllib.request.Request(
        url,
        headers={"User-Agent": "MeoMeoPlayer-SystemUI-Phosphor/1.0"},
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        data = response.read()
    return data, url


def path_data(svg_data: bytes, source: str) -> list[str]:
    try:
        root = ET.fromstring(svg_data)
    except ET.ParseError as exc:
        raise SystemExit(f"invalid Phosphor SVG {source}: {exc}") from exc
    view_box = root.attrib.get("viewBox")
    if view_box != "0 0 256 256":
        raise SystemExit(f"unexpected Phosphor viewBox in {source}: {view_box!r}")
    paths = [element.attrib.get("d", "") for element in root.iter() if element.tag.endswith("path")]
    if not paths or any(not item for item in paths):
        raise SystemExit(f"Phosphor SVG has no complete path data: {source}")
    return paths


def vector_xml(paths: list[str], *, auto_mirrored: bool = False) -> bytes:
    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        "<!-- Generated from official Phosphor Bold; see GuestOS/systemui/phosphor. -->",
        '<vector xmlns:android="http://schemas.android.com/apk/res/android"',
        '    android:width="24dp"',
        '    android:height="24dp"',
        '    android:viewportWidth="256"',
        '    android:viewportHeight="256"',
        '    android:tint="?android:attr/textColorPrimary">',
    ]
    if auto_mirrored:
        lines.insert(-1, '    android:autoMirrored="true"')
    for data in paths:
        escaped = data.replace("&", "&amp;").replace('"', "&quot;")
        lines.extend(
            [
                '    <path',
                '        android:fillColor="#FFFFFFFF"',
                f'        android:pathData="{escaped}" />',
            ]
        )
    lines.extend(["</vector>", ""])
    return "\n".join(lines).encode("utf-8")


def write_manifest(path: Path, entries: list[dict[str, str]]) -> None:
    manifest = {
        "schema": "meomeoplayer.systemui.phosphor-vectors.v1",
        "source": {
            "repository": PHOSPHOR_REPOSITORY,
            "commit": PHOSPHOR_COMMIT,
            "weight": "bold",
            "license": "MIT",
        },
        "entries": entries,
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument(
        "--manifest",
        type=Path,
        default=Path(__file__).with_name("provenance.json"),
        help="provenance file outside Android's res/ directory",
    )
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)

    entries: list[dict[str, str]] = []
    cache: dict[str, tuple[list[str], str, str]] = {}
    for resource, icon in MAPPING.items():
        if icon not in cache:
            data, url = fetch_svg(icon)
            cache[icon] = (path_data(data, url), url, hashlib.sha256(data).hexdigest())
        paths, url, source_sha256 = cache[icon]
        destination = output / resource
        rendered = vector_xml(
            paths, auto_mirrored=resource in AUTO_MIRRORED_RESOURCES
        )
        destination.write_bytes(rendered)
        entries.append(
            {
                "resource": resource,
                "phosphor": f"{icon}.svg",
                "source_url": url,
                "source_sha256": source_sha256,
                "vector_sha256": hashlib.sha256(rendered).hexdigest(),
            }
        )

    write_manifest(args.manifest.resolve(), entries)
    print(f"generated {len(entries)} SystemUI Phosphor vectors in {output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
