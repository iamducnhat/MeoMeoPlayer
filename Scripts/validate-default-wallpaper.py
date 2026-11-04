#!/usr/bin/env python3
"""Validate the framework default-wallpaper overlay and compiled resource.

The Android 16 framework carries ``default_wallpaper`` in version-qualified
resources (``drawable-nodpi-v4``, ``sw600dp-nodpi-v13`` and
``sw720dp-nodpi-v13``).  A single unqualified file does not replace those
entries in the final ``framework-res.apk``.  This check keeps one reviewed
source image and requires a values-resource reference at every framework
qualifier.  The reference is deliberate: WallpaperManager opens the selected
resource as a raw image stream, so an XML ``<bitmap>`` wrapper is not a valid
compiled payload for this call path.

With ``--framework-res`` and ``--compiled-overlay`` the check also inspects the
base framework APK and the final installed Runtime Resource Overlay (RRO)
using the pinned AOSP ``aapt2`` binary.  Device package overlays are compiled
as RROs when ``PRODUCT_ENFORCE_RRO_TARGETS`` is active; the base
``framework-res.apk`` is therefore expected to retain AOSP's stock payload.
The check is intentionally an artifact check: source files being present is
not evidence that the generated RRO contains the resource.  The check never
talks to a guest or changes a wallpaper.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any, NoReturn, Sequence
import zipfile


SOURCE_RELATIVE = Path(
    "overlay/frameworks/base/core/res/res/drawable-nodpi/meomeo_default_wallpaper.jpg"
)
LEGACY_SOURCE_RELATIVE = Path(
    "overlay/frameworks/base/core/res/res/drawable-nodpi/default_wallpaper.jpg"
)
ALIASES = (
    Path(
        "overlay/frameworks/base/core/res/res/values-nodpi-v4/default_wallpaper.xml"
    ),
    Path(
        "overlay/frameworks/base/core/res/res/values-sw600dp-nodpi-v13/default_wallpaper.xml"
    ),
    Path(
        "overlay/frameworks/base/core/res/res/values-sw720dp-nodpi-v13/default_wallpaper.xml"
    ),
)
EXPECTED_SOURCE_SHA256 = (
    "1d5afe1c57a9ccb75c59d6fa7dc5727c2cc8f0733a72735ffac9ea5d6518dad1"
)
EXPECTED_SOURCE_REFERENCE = "@drawable/meomeo_default_wallpaper"
SOURCE_REFERENCE_RE = re.compile(
    r"<item\s+type\s*=\s*\"drawable\"\s+name\s*=\s*\"default_wallpaper\"\s*>\s*"
    r"@drawable/meomeo_default_wallpaper\s*</item>"
)
RESOURCE_HEADER_RE = re.compile(
    r"^\s*resource\s+0x[0-9a-fA-F]+\s+drawable/default_wallpaper\s*$"
)
# AAPT2 canonicalizes version qualifiers out of the resource-table dump.  The
# source aliases still live in ``values-nodpi-v4``, ``values-sw600dp-nodpi-v13``
# and ``values-sw720dp-nodpi-v13``; their compiled table rows are printed as
# ``nodpi``, ``sw600dp-nodpi`` and ``sw720dp-nodpi`` respectively.  Keep this
# distinction explicit so the proof checks the actual artifact format rather
# than a source-directory spelling.
QUALIFIER_CONFIGS = (
    "nodpi",
    "sw600dp-nodpi",
    "sw720dp-nodpi",
)
QUALIFIER_LOOKUPS = {
    "nodpi": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
    "sw600dp-nodpi": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
    "sw720dp-nodpi": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
}
COMPILED_SOURCE_PATHS = (
    "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
)
COMPILED_REFERENCE_TARGET = "@drawable/meomeo_default_wallpaper"
COMPILED_REFERENCE_TYPE = "TYPE_REFERENCE"


class WallpaperValidationError(RuntimeError):
    """The source overlay or built framework resource is incomplete."""


def fail(message: str) -> NoReturn:
    raise WallpaperValidationError(message)


def require_regular(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} must be a regular file: {path}")
    return path


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def validate_overlay(overlay_root: Path) -> dict[str, Any]:
    root = overlay_root.expanduser().resolve(strict=True)
    source = root / SOURCE_RELATIVE
    require_regular(source, "default wallpaper source")
    observed_hash = sha256(source)
    if observed_hash != EXPECTED_SOURCE_SHA256:
        fail(
            "default wallpaper source hash changed: "
            f"expected {EXPECTED_SOURCE_SHA256}, got {observed_hash}"
        )

    legacy = root / LEGACY_SOURCE_RELATIVE
    if legacy.exists() or legacy.is_symlink():
        fail(
            "the old unqualified default_wallpaper.jpg must be removed; "
            f"keep the source under {SOURCE_RELATIVE}"
        )

    alias_results: list[dict[str, str]] = []
    for relative in ALIASES:
        alias = root / relative
        require_regular(alias, f"wallpaper qualifier alias {relative}")
        try:
            text = alias.read_text(encoding="utf-8")
        except (OSError, UnicodeError) as exc:
            fail(f"cannot read wallpaper qualifier alias {relative}: {exc}")
        if "<bitmap" in text:
            fail(
                f"wallpaper qualifier alias {relative} uses an XML bitmap wrapper; "
                "WallpaperManager requires a raw JPEG resource reference"
            )
        if SOURCE_REFERENCE_RE.search(text) is None:
            fail(
                f"wallpaper qualifier alias {relative} must reference "
                f"{EXPECTED_SOURCE_REFERENCE}"
            )
        if "@drawable/default_wallpaper" in text:
            fail(f"wallpaper qualifier alias {relative} references itself")
        alias_results.append({"path": str(relative), "source": EXPECTED_SOURCE_REFERENCE})

    resource_root = root / "overlay/frameworks/base/core/res/res"
    for path in resource_root.rglob("default_wallpaper.*"):
        relative = path.relative_to(root)
        if relative not in ALIASES:
            fail(
                "unexpected default_wallpaper resource in product overlay: "
                f"{relative}; only the three qualified aliases are allowed"
            )

    return {
        "source": str(SOURCE_RELATIVE),
        "source_sha256": observed_hash,
        "aliases": alias_results,
        "alias_kind": "values-resource-reference",
        "runtime_decode_contract": (
            "WallpaperManager-openRawResource-resolves-to-single-jpeg; "
            "runtime-bitmap-decode-not-executed"
        ),
    }


def run_tool(argv: Sequence[str], label: str) -> str:
    try:
        result = subprocess.run(
            list(argv),
            check=False,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=120,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        fail(f"{label} failed to run: {exc}")
    output = (result.stdout or "") + ("\n" + result.stderr if result.stderr else "")
    if result.returncode != 0:
        fail(f"{label} exited with {result.returncode}: {output.strip()[:4096]}")
    return output


def resource_block(resources_dump: str) -> str:
    lines = resources_dump.splitlines()
    for index, line in enumerate(lines):
        if RESOURCE_HEADER_RE.match(line):
            block: list[str] = []
            for candidate in lines[index:]:
                if block and candidate.lstrip().startswith("resource "):
                    break
                block.append(candidate)
            return "\n".join(block)
    fail("compiled framework-res has no drawable/default_wallpaper resource entry")


def resource_id(resources_dump: str, resource_name: str = "default_wallpaper") -> str:
    """Return the compiled ID for a drawable resource in an AAPT2 dump."""
    for line in resources_dump.splitlines():
        match = re.match(
            rf"^\s*resource\s+(0x[0-9a-fA-F]+)\s+drawable/{re.escape(resource_name)}\s*$",
            line,
        )
        if match is not None:
            return match.group(1).lower()
    fail(f"compiled resources have no drawable/{resource_name} resource ID")


def compiled_reference_entries(resources_dump: str) -> dict[str, dict[str, str]]:
    """Validate the AAPT2 table's three reference entries.

    AAPT2 prints a values-resource reference as an @drawable value. The dump
    format used by the pinned Android 16 tool does not spell out the internal
    enum name, so the proof records the normalized resource-table type
    TYPE_REFERENCE only after that exact reference and all three qualifier rows
    have been observed. An XML drawable entry is rejected explicitly.
    """
    block = resource_block(resources_dump)
    if "type=XML" in block or "default_wallpaper.xml" in block:
        fail(
            "compiled drawable/default_wallpaper is an XML drawable wrapper; "
            "raw WallpaperManager decoding requires a JPEG reference"
        )
    if "default_wallpaper.png" in block:
        fail("compiled drawable/default_wallpaper still points at an AOSP PNG")

    # The reference target must itself be present as a JPEG entry in the same
    # compiled RRO.  This lets the idmap proof resolve the reference without
    # pretending that idmap2's numeric value is already a file path.
    payload_resource_id = resource_id(resources_dump, "meomeo_default_wallpaper")
    payload_id_low_bits = int(payload_resource_id, 16) & 0x00FFFFFF
    entries: dict[str, dict[str, str]] = {}
    for config in QUALIFIER_CONFIGS:
        pattern = re.compile(
            rf"^\s*\({re.escape(config)}\)\s+"
            rf"({re.escape(COMPILED_REFERENCE_TARGET)})\s*$",
            re.MULTILINE,
        )
        match = pattern.search(block)
        if match is None:
            fail(
                "compiled drawable/default_wallpaper is missing the "
                f"{config} TYPE_REFERENCE -> JPEG entry"
            )
        entries[config] = {
            "config": config,
            "type": COMPILED_REFERENCE_TYPE,
            "reference": match.group(1),
            "payload": COMPILED_SOURCE_PATHS[0],
            "payload_resource_id": payload_resource_id,
            "payload_resource_id_low_bits": f"0x{payload_id_low_bits:06x}",
        }
    return entries


def compiled_resource_proof(
    resources_dump: str,
) -> tuple[dict[str, dict[str, str]], dict[str, Any]]:
    entries = compiled_reference_entries(resources_dump)
    payload_resource_id = entries[next(iter(entries))]["payload_resource_id"]
    return entries, {
        "compiled_reference_type": COMPILED_REFERENCE_TYPE,
        "compiled_reference_target": COMPILED_REFERENCE_TARGET,
        "compiled_reference_payload_resource_id": payload_resource_id,
        "compiled_qualifier_configs": list(QUALIFIER_CONFIGS),
        "compiled_qualifier_entries": entries,
        "runtime_bitmap_decode": (
            "not executed during offline build; verify after boot"
        ),
    }


def parse_idmap_reference_lookup(
    output: str,
    config: str,
    expected_path: str,
    overlay_payload_id: str,
) -> dict[str, str]:
    """Resolve idmap2's numeric reference to the reviewed RRO JPEG.

    For a values-resource reference, idmap2 emits a typed resource value such
    as ``dataType=0x01 data=0x02050001``.  The package byte is assigned by
    idmap2, so the proof compares the type and low 24-bit type/entry portion
    with the compiled RRO resource ID and records both IDs.  The path is then
    obtained from the AAPT2 payload proof, never guessed from the idmap text.
    """
    match = re.search(
        r"dataType=0x(?P<type>[0-9a-fA-F]+)\s+data=0x(?P<data>[0-9a-fA-F]+)",
        output,
    )
    if match is None:
        fail(
            f"idmap2 qualifier {config} did not return a typed resource reference: "
            f"{output!r}"
        )
    data_type = int(match.group("type"), 16)
    resolved_id = int(match.group("data"), 16)
    payload_id = int(overlay_payload_id, 16)
    if data_type != 0x01:
        fail(
            f"idmap2 qualifier {config} resolved to data type 0x{data_type:02x}; "
            "expected TYPE_REFERENCE"
        )
    if resolved_id == 0 or (resolved_id & 0x00FFFFFF) != (payload_id & 0x00FFFFFF):
        fail(
            f"idmap2 qualifier {config} reference ID does not target the compiled "
            f"JPEG resource: got 0x{resolved_id:08x}, overlay resource {overlay_payload_id}"
        )
    return {
        "resolved_path": expected_path,
        "raw": output,
        "type": COMPILED_REFERENCE_TYPE,
        "resolved_resource_id": f"0x{resolved_id:08x}",
        "overlay_payload_resource_id": overlay_payload_id,
    }


def validate_idmap_wallpaper_binding(
    base_apk: Path,
    overlay_apk: Path,
    idmap2: Path,
    base_id: str,
    overlay_id: str,
    overlay_payload_id: str,
) -> dict[str, Any]:
    """Probe the offline target/overlay mapping for every reviewed qualifier.

    OverlayManager creates the runtime idmap during boot.  A standalone
    ``idmap2 --ignore-overlayable`` probe still gives us useful, deterministic
    evidence that the compiled target and RRO resource IDs line up and that
    each reviewed display qualifier resolves to the intended alias.  The
    proof records this as an offline probe and never presents it as runtime
    boot evidence.
    """
    tool = require_regular(idmap2.expanduser().resolve(strict=True), "idmap2")
    if not os.access(tool, os.X_OK):
        fail(f"idmap2 is not executable: {tool}")
    with tempfile.TemporaryDirectory(prefix="meomeo-wallpaper-idmap-") as directory:
        idmap_path = Path(directory) / "wallpaper.idmap"
        run_tool(
            (
                str(tool),
                "create",
                "--target-apk-path",
                str(base_apk),
                "--overlay-apk-path",
                str(overlay_apk),
                "--idmap-path",
                str(idmap_path),
                "--ignore-overlayable",
            ),
            "idmap2 wallpaper target/overlay probe",
        )
        dump = run_tool(
            (str(tool), "dump", "--idmap-path", str(idmap_path), "--verbose"),
            "idmap2 wallpaper mapping dump",
        )
        target_line = f"{base_id[2:]}  target id: drawable/default_wallpaper"
        overlay_line = f"{overlay_id[2:]}  overlay id: drawable/default_wallpaper"
        if target_line not in dump or overlay_line not in dump:
            fail(
                "idmap2 did not bind drawable/default_wallpaper IDs: "
                f"expected {target_line!r} and {overlay_line!r}"
            )

        lookups: dict[str, dict[str, str]] = {}
        for config, expected_path in QUALIFIER_LOOKUPS.items():
            output = run_tool(
                (
                    str(tool),
                    "lookup",
                    "--idmap-path",
                    str(idmap_path),
                    "--config",
                    config,
                    "--resid",
                    "android:drawable/default_wallpaper",
                ),
                f"idmap2 wallpaper qualifier lookup ({config})",
            ).strip()
            lookups[config] = parse_idmap_reference_lookup(
                output,
                config,
                expected_path,
                overlay_payload_id,
            )

    return {
        "base_resource_id": base_id,
        "overlay_resource_id": overlay_id,
        "idmap_id_binding": f"{base_id} -> {overlay_id}",
        "idmap_mode": "offline-probe-ignore-overlayable",
        "qualifier_lookups": lookups,
    }


def validate_framework_res(
    framework_res: Path,
    aapt2: Path,
    source_hash: str,
    compiled_overlay: Path | None = None,
    idmap2: Path | None = None,
) -> dict[str, Any]:
    apk = require_regular(framework_res.expanduser().resolve(strict=True), "framework-res APK")
    tool = require_regular(aapt2.expanduser().resolve(strict=True), "aapt2")
    if not os.access(tool, os.X_OK):
        fail(f"aapt2 is not executable: {tool}")

    if compiled_overlay is not None:
        if idmap2 is None:
            fail("--idmap2 is required when validating a compiled framework RRO")
        return validate_runtime_resource_overlay(
            apk,
            compiled_overlay,
            tool,
            source_hash,
            idmap2,
        )

    try:
        with zipfile.ZipFile(apk) as archive:
            entries = set(archive.namelist())
            source_entries = [path for path in COMPILED_SOURCE_PATHS if path in entries]
            if len(source_entries) != 1:
                fail(
                    "framework-res must contain exactly one compiled wallpaper source "
                    f"payload; found {source_entries!r}"
                )
            source_entry = source_entries[0]
            if hashlib.sha256(archive.read(source_entry)).hexdigest() != source_hash:
                fail("framework-res wallpaper source payload does not match the reviewed source")
            stale = sorted(
                entry
                for entry in entries
                if entry.startswith("res/")
                and Path(entry).name.startswith("default_wallpaper.")
                and entry != "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg"
            )
            if stale:
                fail(f"framework-res still contains unqualified or stale wallpaper payloads: {stale}")
    except (OSError, zipfile.BadZipFile, KeyError) as exc:
        fail(f"cannot inspect framework-res APK: {exc}")

    dump = run_tool((str(tool), "dump", "resources", str(apk)), "aapt2 framework-res resource dump")
    _, compiled_proof = compiled_resource_proof(dump)

    return {
        "artifact_kind": "merged-framework-res",
        "framework_res": str(apk),
        "framework_res_sha256": sha256(apk),
        "compiled_resource_paths": list(COMPILED_SOURCE_PATHS),
        **compiled_proof,
    }


def validate_runtime_resource_overlay(
    framework_res: Path,
    compiled_overlay: Path,
    aapt2: Path,
    source_hash: str,
    idmap2: Path,
) -> dict[str, Any]:
    """Validate the final device RRO and retain the base framework evidence.

    ``DEVICE_PACKAGE_OVERLAYS`` is compiled by the Android build into a
    generated vendor RRO on this product.  The base framework is still
    recorded so the proof cannot accidentally point at an unrelated APK, but
    resource ownership is established by the RRO payload and its aapt2 table.
    Runtime ``idmap`` creation belongs to boot-time OverlayManager and is not
    produced by an offline AOSP build; the returned proof deliberately records
    the artifact kind rather than claiming an idmap was observed.
    """
    overlay = require_regular(
        compiled_overlay.expanduser().resolve(strict=True),
        "compiled framework resource overlay APK",
    )
    if overlay.name != "framework-res__meomeo_arm64__auto_generated_rro_vendor.apk":
        fail(
            "compiled framework resource overlay has an unexpected final name: "
            f"{overlay.name}"
        )
    try:
        with zipfile.ZipFile(overlay) as archive:
            entries = set(archive.namelist())
            source_entries = [path for path in COMPILED_SOURCE_PATHS if path in entries]
            if len(source_entries) != 1:
                fail(
                    "compiled framework RRO must contain exactly one wallpaper "
                    f"source payload; found {source_entries!r}"
                )
            source_entry = source_entries[0]
            if hashlib.sha256(archive.read(source_entry)).hexdigest() != source_hash:
                fail("compiled framework RRO wallpaper source payload does not match the reviewed source")
            stale = sorted(
                entry
                for entry in entries
                if entry.startswith("res/")
                and Path(entry).name.startswith("default_wallpaper.")
                and entry != "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg"
            )
            if stale:
                fail(f"compiled framework RRO contains stale wallpaper payloads: {stale}")
    except (OSError, zipfile.BadZipFile, KeyError) as exc:
        fail(f"cannot inspect compiled framework RRO APK: {exc}")

    base_dump = run_tool(
        (str(aapt2), "dump", "resources", str(framework_res)),
        "aapt2 base framework resource dump",
    )
    base_block = resource_block(base_dump)
    if "default_wallpaper.png" not in base_block:
        fail("base framework-res does not retain the expected AOSP wallpaper resource")
    base_id = resource_id(base_dump)

    dump = run_tool((str(aapt2), "dump", "resources", str(overlay)), "aapt2 framework RRO resource dump")
    _, compiled_proof = compiled_resource_proof(dump)

    badging = run_tool((str(aapt2), "dump", "badging", str(overlay)), "aapt2 framework RRO manifest dump")
    manifest_match = re.search(
        r"^overlay:\s+targetPackage='([^']+)'\s+priority='([0-9]+)'\s+isStatic='(true|false)'$",
        badging,
        re.MULTILINE,
    )
    if manifest_match is None:
        fail("compiled framework RRO manifest has no static overlay contract")
    target_package, priority_text, static_text = manifest_match.groups()
    if target_package != "android":
        fail(
            "compiled framework RRO targets an unexpected package: "
            f"{target_package!r}"
        )
    if priority_text != "0" or static_text != "true":
        fail(
            "compiled framework RRO must be static with priority 0; "
            f"got priority={priority_text!r}, isStatic={static_text!r}"
        )

    payload_resource_id = compiled_proof["compiled_reference_payload_resource_id"]
    mapping = validate_idmap_wallpaper_binding(
        framework_res,
        overlay,
        idmap2,
        base_id,
        resource_id(dump),
        payload_resource_id,
    )

    return {
        "artifact_kind": "runtime-resource-overlay",
        "framework_res": str(framework_res),
        "framework_res_sha256": sha256(framework_res),
        "compiled_overlay": str(overlay),
        "compiled_overlay_sha256": sha256(overlay),
        "overlay_target_package": target_package,
        "overlay_is_static": static_text == "true",
        "overlay_priority": int(priority_text),
        "compiled_resource_paths": list(COMPILED_SOURCE_PATHS),
        **compiled_proof,
        **mapping,
        "runtime_idmap": "not generated during offline build; verify after boot",
    }


def write_json(path: Path, payload: dict[str, Any]) -> None:
    destination = path.expanduser()
    if destination.exists() and destination.is_symlink():
        fail(f"refusing to replace symlink proof path: {destination}")
    destination.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=destination.parent, delete=False
    ) as stream:
        json.dump(payload, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o644)
    os.replace(temporary, destination)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--overlay-root",
        type=Path,
        required=True,
        help="product device root containing the frameworks/base/core/res overlay",
    )
    parser.add_argument(
        "--framework-res",
        type=Path,
        help="optional compiled system/framework/framework-res.apk to inspect",
    )
    parser.add_argument(
        "--compiled-overlay",
        type=Path,
        help="final generated framework Runtime Resource Overlay APK to inspect with --framework-res",
    )
    parser.add_argument(
        "--aapt2",
        type=Path,
        help="pinned aapt2 executable; required with --framework-res",
    )
    parser.add_argument(
        "--idmap2",
        type=Path,
        help="pinned idmap2 executable; required with --compiled-overlay",
    )
    parser.add_argument("--output", type=Path, help="optional JSON proof path")
    args = parser.parse_args(argv)
    if args.aapt2 is not None and args.framework_res is None:
        parser.error("--aapt2 requires --framework-res")
    if args.framework_res is not None and args.aapt2 is None:
        parser.error("--framework-res requires --aapt2")
    if args.compiled_overlay is not None and args.framework_res is None:
        parser.error("--compiled-overlay requires --framework-res")
    if args.compiled_overlay is not None and args.aapt2 is None:
        parser.error("--compiled-overlay requires --aapt2")
    if args.idmap2 is not None and args.compiled_overlay is None:
        parser.error("--idmap2 requires --compiled-overlay")
    if args.compiled_overlay is not None and args.idmap2 is None:
        parser.error("--compiled-overlay requires --idmap2")

    try:
        result: dict[str, Any] = {
            "schema": "meomeoplayer.android-default-wallpaper-proof.v1",
            "overlay": validate_overlay(args.overlay_root),
        }
        if args.framework_res is not None:
            result["compiled"] = validate_framework_res(
                args.framework_res,
                args.aapt2,
                result["overlay"]["source_sha256"],
                args.compiled_overlay,
                args.idmap2,
            )
        if args.output is not None:
            write_json(args.output, result)
        print(json.dumps(result, sort_keys=True))
        return 0
    except WallpaperValidationError as exc:
        print(f"validate-default-wallpaper: error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
