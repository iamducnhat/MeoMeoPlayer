#!/usr/bin/env python3
"""Import the small, offline Phosphor subset used by MeoMeoPlayer.

The input is an official checkout of ``phosphor-icons/core``.  We pin the
checkout to the revision recorded below, copy only the requested SVGs, and
convert those vectors to PDF so AppKit can render them at any size without a
network request or a font installation.

Usage:
    python3 Scripts/import-phosphor-icons.py \
        --source /path/to/phosphor-icons/core \
        --output Sources/OrbitApp/Resources/Phosphor \
        --force

The generated ``manifest.json`` records the source revision and SHA-256 of
each official SVG and generated PDF.  Do not edit generated PDFs by hand;
rerun this importer from the pinned source checkout instead.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path


PINNED_REPOSITORY = "https://github.com/phosphor-icons/core"
PINNED_COMMIT = "2b75f3ad12b420c9504ef05df8d2564a28f8500e"
EXPECTED_PACKAGE_VERSION = "2.1.1"

# These are actual filenames from the official assets/{bold,fill}
# directories.  The Swift adapter uses the same semantic stem as the
# packaged PDF, so increasing the outline weight does not change any call
# site or legacy alias.
ICON_SPECS: tuple[tuple[str, str], ...] = (
    ("bold", "app-window"),
    ("bold", "arrow-circle-down"),
    ("bold", "arrow-clockwise"),
    ("bold", "arrow-line-down"),
    ("bold", "arrow-square-out"),
    ("bold", "arrows-in"),
    ("bold", "arrows-out"),
    ("bold", "camera"),
    ("bold", "caret-left"),
    ("bold", "check-circle"),
    ("bold", "circle"),
    ("bold", "clock-counter-clockwise"),
    ("bold", "copy"),
    ("bold", "crosshair"),
    ("bold", "cpu"),
    ("bold", "cursor-click"),
    ("bold", "desktop"),
    ("bold", "device-mobile"),
    ("bold", "devices"),
    ("bold", "dots-three-circle"),
    ("bold", "download-simple"),
    ("bold", "gear"),
    ("bold", "hand"),
    ("bold", "hard-drive"),
    ("bold", "house"),
    ("bold", "info"),
    ("bold", "keyboard"),
    ("bold", "lock-key"),
    ("bold", "magnifying-glass"),
    ("bold", "map-pin"),
    ("bold", "memory"),
    ("bold", "minus-circle"),
    ("bold", "monitor"),
    ("bold", "network"),
    ("bold", "package"),
    ("bold", "pause"),
    ("bold", "pause-circle"),
    ("bold", "person"),
    ("bold", "play"),
    ("bold", "plus"),
    ("bold", "power"),
    ("bold", "question"),
    ("bold", "seal-check"),
    ("bold", "shield"),
    ("bold", "shield-check"),
    ("bold", "sliders-horizontal"),
    ("bold", "speaker-high"),
    ("bold", "squares-four"),
    ("bold", "stack"),
    ("bold", "star"),
    ("bold", "stop"),
    ("bold", "terminal"),
    ("bold", "text-align-left"),
    ("bold", "trash"),
    ("bold", "toggle-right"),
    ("bold", "user-circle"),
    ("bold", "user-circle-gear"),
    ("bold", "users-three"),
    ("bold", "video-camera"),
    ("bold", "warning"),
    ("bold", "warning-circle"),
    ("bold", "waveform"),
    ("bold", "wifi-slash"),
    ("bold", "x"),
    ("bold", "x-circle"),
    ("bold", "record"),
    ("bold", "folder-open"),
    ("bold", "file-arrow-up"),
    ("bold", "file-arrow-down"),
    ("bold", "game-controller"),
    ("fill", "app-window-fill"),
    ("fill", "arrow-circle-down-fill"),
    ("fill", "camera-fill"),
    ("fill", "check-circle-fill"),
    ("fill", "circle-fill"),
    ("fill", "device-mobile-fill"),
    ("fill", "dots-three-circle-fill"),
    ("fill", "gear-fill"),
    ("fill", "house-fill"),
    ("fill", "package-fill"),
    ("fill", "pause-circle-fill"),
    ("fill", "pause-fill"),
    ("fill", "play-fill"),
    ("fill", "seal-check-fill"),
    ("fill", "shield-check-fill"),
    ("fill", "stop-fill"),
    ("fill", "terminal-fill"),
    ("fill", "warning-fill"),
    ("fill", "x-circle-fill"),
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def git_revision(source: Path) -> str:
    try:
        return subprocess.check_output(
            ["git", "-C", str(source), "rev-parse", "HEAD"],
            text=True,
            stderr=subprocess.STDOUT,
        ).strip()
    except (OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"Source is not a readable git checkout: {error}") from error


def package_version(source: Path) -> str | None:
    package = source / "package.json"
    if not package.is_file():
        return None
    try:
        return json.loads(package.read_text(encoding="utf-8")).get("version")
    except (OSError, json.JSONDecodeError):
        return None


def magick_version(magick: str) -> str:
    try:
        output = subprocess.check_output([magick, "-version"], text=True, stderr=subprocess.STDOUT)
    except (OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"Unable to execute ImageMagick ({magick}): {error}") from error
    return output.splitlines()[0] if output else magick


def convert_svg(magick: str, source_svg: Path, destination_pdf: Path) -> None:
    # CurrentColor is intentionally retained in the source asset.  AppKit
    # loads the resulting one-page PDF as a template image, so SwiftUI can
    # apply the surrounding foregroundStyle at render time.
    subprocess.run(
        [magick, "-background", "none", str(source_svg), str(destination_pdf)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True, help="Official phosphor-icons/core checkout")
    parser.add_argument("--output", type=Path, required=True, help="Resources/Phosphor output directory")
    parser.add_argument(
        "--converter",
        help="SVG converter (defaults to rsvg-convert; ImageMagick is only used with --allow-raster-fallback)",
    )
    parser.add_argument(
        "--allow-raster-fallback",
        action="store_true",
        help="Permit ImageMagick when librsvg is unavailable; this produces raster-backed PDFs",
    )
    parser.add_argument(
        "--only",
        nargs="+",
        metavar="ASSET",
        help="Import only these asset stems and merge them into an existing manifest without touching other PDFs",
    )
    parser.add_argument("--force", action="store_true", help="Replace existing generated PDFs and manifest")
    args = parser.parse_args()

    source = args.source.resolve()
    output = args.output.resolve()
    if not source.is_dir():
        raise SystemExit(f"Official source directory does not exist: {source}")
    revision = git_revision(source)
    if revision != PINNED_COMMIT:
        raise SystemExit(
            f"Unexpected Phosphor revision {revision}; checkout the pinned {PINNED_COMMIT} before importing."
        )
    version = package_version(source)
    if version != EXPECTED_PACKAGE_VERSION:
        raise SystemExit(f"Unexpected Phosphor package version {version!r}; expected {EXPECTED_PACKAGE_VERSION!r}.")
    if output.exists() and any(output.iterdir()) and not args.force:
        raise SystemExit(f"Output is not empty; pass --force to regenerate: {output}")
    output.mkdir(parents=True, exist_ok=True)

    upstream_license = source / "LICENSE"
    if not upstream_license.is_file():
        raise SystemExit(f"Missing upstream license file: {upstream_license}")
    license_text = upstream_license.read_text(encoding="utf-8")
    if "MIT License" not in license_text or "Phosphor Icons" not in license_text:
        raise SystemExit("The source LICENSE does not look like the official Phosphor MIT license.")
    (output / "LICENSE.txt").write_text(license_text, encoding="utf-8")

    converter_path = args.converter or shutil.which("rsvg-convert")
    converter_kind = "rsvg"
    if converter_path is None:
        if not args.allow_raster_fallback:
            raise SystemExit(
                "rsvg-convert is required for vector PDFs; install librsvg or explicitly pass "
                "--allow-raster-fallback."
            )
        converter_path = shutil.which("magick") or "magick"
        converter_kind = "imagemagick-raster-fallback"
    if args.converter and Path(args.converter).name == "magick":
        converter_kind = "imagemagick-raster-fallback"
    if converter_kind == "rsvg":
        converter = subprocess.check_output(
            [converter_path, "--version"], text=True, stderr=subprocess.STDOUT
        ).splitlines()[0]
    else:
        converter = magick_version(converter_path)
    requested_specs = list(ICON_SPECS)
    existing_manifest: dict[str, object] | None = None
    if args.only:
        requested_names = set(args.only)
        known_names = {stem for _, stem in ICON_SPECS}
        unknown_names = sorted(requested_names - known_names)
        if unknown_names:
            raise SystemExit(f"Unknown asset stem(s) for --only: {', '.join(unknown_names)}")
        requested_specs = [spec for spec in ICON_SPECS if spec[1] in requested_names]
        manifest_path = output / "manifest.json"
        if manifest_path.is_file():
            try:
                candidate = json.loads(manifest_path.read_text(encoding="utf-8"))
            except json.JSONDecodeError as error:
                raise SystemExit(f"Existing manifest is not valid JSON: {manifest_path}") from error
            if not isinstance(candidate, dict) or not isinstance(candidate.get("icons"), list):
                raise SystemExit(f"Existing manifest has no icon list: {manifest_path}")
            existing_manifest = candidate

    manifest_icons: list[dict[str, str]] = []
    for weight, stem in requested_specs:
        # Regular and fill assets already use the semantic filename in this
        # manifest (for example ``house.svg`` and ``house-fill.svg``). The
        # official bold directory appends ``-bold`` to the same stem. Keep
        # the packaged PDF name stable so MeoIcon aliases and call sites do
        # not change when the visual weight changes.
        source_stem = stem if weight in {"regular", "fill"} else f"{stem}-{weight}"
        source_svg = source / "assets" / weight / f"{source_stem}.svg"
        destination_pdf = output / f"{stem}.pdf"
        if not source_svg.is_file():
            raise SystemExit(f"Missing official asset: {source_svg}")
        if destination_pdf.exists() and not args.force:
            raise SystemExit(f"Refusing to overwrite {destination_pdf}; pass --force.")
        if converter_kind == "rsvg":
            subprocess.run(
                [converter_path, "--format", "pdf", "--output", str(destination_pdf), str(source_svg)],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        else:
            convert_svg(converter_path, source_svg, destination_pdf)
        manifest_icons.append(
            {
                "asset": stem,
                "weight": weight,
                "source": f"assets/{weight}/{source_stem}.svg",
                "source_sha256": sha256(source_svg),
                "pdf_sha256": sha256(destination_pdf),
            }
        )

    if existing_manifest is not None:
        # Preserve existing order and hashes byte-for-byte for a focused
        # import. Only the explicitly requested new/updated stems change.
        merged: dict[str, dict[str, str]] = {
            item["asset"]: item
            for item in existing_manifest["icons"]
            if isinstance(item, dict) and isinstance(item.get("asset"), str)
        }
        merged.update({item["asset"]: item for item in manifest_icons})
        manifest_icons = list(merged.values())

    manifest = {
        "source": {
            "repository": PINNED_REPOSITORY,
            "commit": PINNED_COMMIT,
            "package_version": version,
            "license": "MIT",
            "license_sha256": sha256(upstream_license),
        },
        "conversion": {"format": "PDF", "converter": converter, "kind": converter_kind},
        "icons": manifest_icons,
    }
    (output / "manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    print(f"Imported {len(manifest_icons)} Phosphor assets from {PINNED_COMMIT} into {output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
