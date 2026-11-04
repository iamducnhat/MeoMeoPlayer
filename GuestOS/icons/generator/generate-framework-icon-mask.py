#!/usr/bin/env python3
"""Generate the framework adaptive-icon mask from the frozen Java geometry.

The framework resource is an SVG path in a normalized 100 by 100 viewport.
The geometry is deliberately calculated by ``MeoMeoCornerGeometry.java`` and
the segment order mirrors ``MeoMeoCornerPath.java``.  This script translates
those calculated parameters to SVG; it does not carry a second copy of the
corner-geometry formula.

This is a source/provenance generator.  It does not claim that a built system
image or an installed adaptive icon has been visually verified.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
from typing import Any


ROOT = Path(__file__).resolve().parents[3]
GEOMETRY_SOURCE = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"
PATH_SOURCE = ROOT / "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"
HOME_SOURCE = ROOT / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"
CONFIG_SOURCE = ROOT / (
    "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/core/res/res/values/config.xml"
)
PROVENANCE_DEFAULT = ROOT / "GuestOS/icons/framework-adaptive-mask.provenance.json"

SCHEMA = "meomeoplayer.framework-adaptive-icon-mask.v1"
VIEWPORT = 100.0
RADIUS_FRACTION = 0.22
SMOOTHING = 0.60


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _probe_source() -> str:
    """Return the Java adapter used to query the frozen pure geometry."""
    return r'''package dev.meomeoplayer.ui;

import java.util.Locale;

public final class MeoMeoFrameworkMaskProbe {
    private MeoMeoFrameworkMaskProbe() {
    }

    public static void main(String[] args) {
        MeoMeoCornerGeometry.NormalizedCorners normalized =
                MeoMeoCornerGeometry.normalizeCornerRadii(
                        100f, 100f,
                        MeoMeoCornerGeometry.CornerRadii.uniform(22f));
        float[] radii = {
                normalized.radii.topLeft,
                normalized.radii.topRight,
                normalized.radii.bottomRight,
                normalized.radii.bottomLeft
        };
        for (int i = 0; i < radii.length; i++) {
            MeoMeoCornerGeometry.CornerPathParams params =
                    MeoMeoCornerGeometry.getPathParamsForCorner(
                            radii[i],
                            MeoMeoCornerGeometry.CONTINUOUS_SMOOTHING,
                            normalized.budgetFor(i),
                            false);
            System.out.printf(Locale.ROOT,
                    "%d|%.9f|%.9f|%.9f|%.9f|%.9f|%.9f|%.9f|%.9f|%.9f|%.9f|%.9f%n",
                    i,
                    params.cornerRadius,
                    params.effectiveSmoothing,
                    params.roundingAndSmoothingBudget,
                    params.a,
                    params.b,
                    params.c,
                    params.d,
                    params.p,
                    params.arcSectionLength,
                    params.arcMeasureDegrees,
                    params.angleAlphaDegrees);
        }
    }
}
'''


def read_geometry_params() -> list[dict[str, float]]:
    """Compile and execute the actual Java geometry source, then parse it."""
    if not GEOMETRY_SOURCE.is_file():
        raise RuntimeError(f"geometry source is missing: {GEOMETRY_SOURCE}")
    with tempfile.TemporaryDirectory(prefix="meomeo-framework-mask-") as temporary:
        temporary_path = Path(temporary)
        probe_source = temporary_path / "MeoMeoFrameworkMaskProbe.java"
        probe_source.write_text(_probe_source(), encoding="utf-8")
        compile_result = subprocess.run(
            [
                "javac",
                "-encoding",
                "UTF-8",
                "-d",
                str(temporary_path / "classes"),
                str(GEOMETRY_SOURCE),
                str(probe_source),
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        if compile_result.returncode != 0:
            raise RuntimeError(
                "could not compile frozen MeoMeoCornerGeometry.java:\n"
                + compile_result.stdout
                + compile_result.stderr
            )
        run_result = subprocess.run(
            ["java", "-cp", str(temporary_path / "classes"),
             "dev.meomeoplayer.ui.MeoMeoFrameworkMaskProbe"],
            check=False,
            capture_output=True,
            text=True,
        )
        if run_result.returncode != 0:
            raise RuntimeError(
                "could not execute frozen MeoMeoCornerGeometry.java:\n"
                + run_result.stdout
                + run_result.stderr
            )

    names = (
        "corner_radius",
        "effective_smoothing",
        "budget",
        "a",
        "b",
        "c",
        "d",
        "p",
        "arc_section_length",
        "arc_measure_degrees",
        "angle_alpha_degrees",
    )
    params: list[dict[str, float]] = []
    for line in run_result.stdout.splitlines():
        if not line.strip():
            continue
        fields = line.split("|")
        if len(fields) != len(names) + 1:
            raise RuntimeError(f"unexpected geometry probe line: {line!r}")
        corner = int(fields[0])
        if corner != len(params):
            raise RuntimeError("geometry probe did not return corners in order")
        params.append({name: float(value) for name, value in zip(names, fields[1:])})
    if len(params) != 4:
        raise RuntimeError(f"geometry probe returned {len(params)} corners, expected 4")
    return params


def _fmt(value: float) -> str:
    # Nine decimal places retain the Java float result while avoiding locale
    # or scientific-notation differences in an Android resource path.
    text = f"{value:.9f}".rstrip("0").rstrip(".")
    return "0" if text in {"-0", ""} else text


def _path_for_params(params: dict[str, float]) -> str:
    """Translate MeoMeoCornerPath's four corner segments to SVG."""
    a, b, c, d = (params[key] for key in ("a", "b", "c", "d"))
    p = params["p"]
    arc = params["arc_section_length"]
    radius = params["corner_radius"]
    arc_measure = params["arc_measure_degrees"]

    def point(*values: float) -> str:
        return ",".join(_fmt(value) for value in values)

    right = VIEWPORT
    bottom = VIEWPORT
    left = 0.0
    top = 0.0
    parts = [f"M{point(right - p, top)}"]

    # Top right, matching appendTopRight in MeoMeoCornerPath.java.
    start_x = right - p
    parts.append(
        "C" + " ".join(
            (
                point(start_x + a, top),
                point(start_x + a + b, top),
                point(right - arc - d, top + d),
            )
        )
    )
    parts.append(
        f"A{_fmt(radius)},{_fmt(radius)} 0 0 1 "
        + point(right - d, top + arc + d)
    )
    parts.append(
        "C" + " ".join(
            (
                point(right, top + arc + d + c),
                point(right, top + arc + d + b + c),
                point(right, top + p),
            )
        )
    )
    parts.append(f"L{point(right, bottom - p)}")

    # Bottom right, matching appendBottomRight.
    start_y = bottom - p
    parts.append(
        "C" + " ".join(
            (
                point(right, start_y + a),
                point(right, start_y + a + b),
                point(right - d, bottom - arc - d),
            )
        )
    )
    parts.append(
        f"A{_fmt(radius)},{_fmt(radius)} 0 0 1 "
        + point(right - arc - d, bottom - d)
    )
    parts.append(
        "C" + " ".join(
            (
                point(right - arc - d - c, bottom),
                point(right - arc - d - b - c, bottom),
                point(right - p, bottom),
            )
        )
    )
    parts.append(f"L{point(left + p, bottom)}")

    # Bottom left, matching appendBottomLeft.
    start_x = left + p
    parts.append(
        "C" + " ".join(
            (
                point(start_x - a, bottom),
                point(start_x - a - b, bottom),
                point(left + arc + d, bottom - d),
            )
        )
    )
    parts.append(
        f"A{_fmt(radius)},{_fmt(radius)} 0 0 1 "
        + point(left + d, bottom - arc - d)
    )
    parts.append(
        "C" + " ".join(
            (
                point(left, bottom - arc - d - c),
                point(left, bottom - arc - d - b - c),
                point(left, bottom - p),
            )
        )
    )
    parts.append(f"L{point(left, top + p)}")

    # Top left, matching appendTopLeft.
    start_y = top + p
    parts.append(
        "C" + " ".join(
            (
                point(left, start_y - a),
                point(left, start_y - a - b),
                point(left + d, top + arc + d),
            )
        )
    )
    parts.append(
        f"A{_fmt(radius)},{_fmt(radius)} 0 0 1 "
        + point(left + arc + d, top + d)
    )
    parts.append(
        "C" + " ".join(
            (
                point(left + arc + d + c, top),
                point(left + arc + d + b + c, top),
                point(left + p, top),
            )
        )
    )
    parts.append("Z")
    return " ".join(parts)


def generated_path() -> tuple[str, list[dict[str, float]]]:
    params = read_geometry_params()
    # Uniform radii and dimensions make all four parameter records equal. Use
    # the top-left record as the canonical one after checking that invariant.
    canonical = params[0]
    for candidate in params[1:]:
        for key, value in canonical.items():
            if abs(value - candidate[key]) > 0.00001:
                raise RuntimeError(f"uniform mask geometry diverged at {key}")
    return _path_for_params(canonical), params


def home_legacy_anchor() -> str:
    source = HOME_SOURCE.read_text(encoding="utf-8")
    match = re.search(r"container\.setRadiusPx\(size \* 0\.22f\);", source)
    if not match:
        raise RuntimeError("Home legacy 22% radius anchor is missing")
    return match.group(0)


def build_provenance(path: str, params: list[dict[str, float]]) -> dict[str, Any]:
    return {
        "schema": SCHEMA,
        "status": "source_only",
        "runtime_verified": False,
        "purpose": "framework adaptive icon mask shared with Home's legacy 22% icon wrapper",
        "viewport": {"width": VIEWPORT, "height": VIEWPORT},
        "radius_fraction": RADIUS_FRACTION,
        "radius": params[0]["corner_radius"],
        "smoothing": params[0]["effective_smoothing"],
        "geometry_policy": "continuous 0.60 smoothing from frozen pure Java geometry; preserveSmoothing=false",
        "geometry_source": {
            "path": str(GEOMETRY_SOURCE.relative_to(ROOT)),
            "sha256": sha256(GEOMETRY_SOURCE),
        },
        "path_adapter_source": {
            "path": str(PATH_SOURCE.relative_to(ROOT)),
            "sha256": sha256(PATH_SOURCE),
            "translation": "SVG cubic and arc commands mirror MeoMeoCornerPath segment order",
        },
        "home_legacy_mask": {
            "path": str(HOME_SOURCE.relative_to(ROOT)),
            "sha256": sha256(HOME_SOURCE),
            "anchor": home_legacy_anchor(),
            "radius_fraction": RADIUS_FRACTION,
        },
        "generated_config": {
            "path": str(CONFIG_SOURCE.relative_to(ROOT)),
            "key": "config_icon_mask",
            "generated_path": path,
        },
        "parameters": params,
    }


def write_outputs(output: Path, provenance: Path) -> str:
    path, params = generated_path()
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(path + "\n", encoding="utf-8")
    provenance.parent.mkdir(parents=True, exist_ok=True)
    provenance.write_text(
        json.dumps(build_provenance(path, params), indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return path


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output",
        type=Path,
        help="write the generated SVG path to this file (default: stdout)",
    )
    parser.add_argument(
        "--provenance",
        type=Path,
        default=PROVENANCE_DEFAULT,
        help="write source bindings and geometry parameters to this JSON file",
    )
    return parser.parse_args()


def main() -> int:
    args = _parse_args()
    path, params = generated_path()
    if args.output is None:
        print(path)
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(path + "\n", encoding="utf-8")
    args.provenance.parent.mkdir(parents=True, exist_ok=True)
    args.provenance.write_text(
        json.dumps(build_provenance(path, params), indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
