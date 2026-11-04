#!/usr/bin/env python3
"""Validate the compiled MeoMeo Android app resources before export.

This check intentionally inspects the APK produced by the Android build.  It
does not infer resource availability from Java source strings or from the
source ``res`` directory.  ``aapt2 dump resources`` proves that the compiled
resource table contains the names used by the launcher, while the ZIP check
proves that the corresponding payload files are present in the APK.  The
manifest/version and platform signer are checked with the same AAPT/APK
signing tools used by the guest build.
"""

from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Any, Mapping, NoReturn, Sequence
import zipfile
import xml.etree.ElementTree as ET


SCHEMA = "meomeoplayer.android-app-resource-proof.v1"
HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
PACKAGE_LINE_RE = re.compile(
    r"^package:\s+name='([^']+)'\s+versionCode='([^']+)'\s+versionName='([^']+)'"
)
ACTIVITY_RE = re.compile(r"^launchable-activity:\s+name='([^']+)'(?:\s|$)")
SIGNER_RE = re.compile(
    r"Signer #1 certificate SHA-256 digest:\s*([0-9a-fA-F]{64})"
)
V3_RE = re.compile(r"Verified using v3(?:\.1)? scheme.*:\s*true\b", re.IGNORECASE)
RESOURCE_RE = re.compile(r"\bresource\s+0x[0-9a-fA-F]+\s+([A-Za-z0-9_]+)/([A-Za-z0-9_]+)\b")


class ResourceValidationError(RuntimeError):
    """The compiled app artifact did not satisfy the guest resource contract."""


def fail(message: str) -> NoReturn:
    raise ResourceValidationError(message)


def require_file(path: Path, label: str, *, executable: bool = False) -> Path:
    value = path.expanduser()
    if value.is_symlink() or not value.is_file():
        fail(f"{label} must be a regular file: {value}")
    if executable and not os.access(value, os.X_OK):
        fail(f"{label} is not executable: {value}")
    return value.resolve(strict=True)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def run_tool(argv: Sequence[str], label: str) -> str:
    try:
        result = subprocess.run(
            list(argv),
            check=False,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        fail(f"{label} failed to run: {exc}")
    output = (result.stdout or "") + ("\n" + result.stderr if result.stderr else "")
    if result.returncode != 0:
        fail(f"{label} exited with {result.returncode}: {output.strip()[:4096]}")
    return output


def parse_badging(output: str, label: str) -> dict[str, str]:
    package_line = next(
        (line.strip() for line in output.splitlines() if line.strip().startswith("package:")),
        None,
    )
    if package_line is None:
        fail(f"{label} aapt2 badging output has no package line")
    package_match = PACKAGE_LINE_RE.match(package_line)
    if package_match is None:
        fail(f"{label} aapt2 badging package line is malformed: {package_line!r}")
    activity = None
    for line in output.splitlines():
        activity_match = ACTIVITY_RE.match(line.strip())
        if activity_match is not None:
            activity = activity_match.group(1)
            break
    if activity is None:
        fail(f"{label} aapt2 badging output has no launchable activity")
    return {
        "package": package_match.group(1),
        "version_code": package_match.group(2),
        "version_name": package_match.group(3),
        "launchable_activity": activity,
    }


def parse_signing(output: str, label: str) -> dict[str, Any]:
    match = SIGNER_RE.search(output)
    if match is None:
        fail(f"{label} apksigner output has no active signer certificate digest")
    if V3_RE.search(output) is None:
        fail(f"{label} is not verified with APK Signature Scheme v3")
    return {
        "certificate_sha256": match.group(1).lower(),
        "v3_verified": True,
    }


def resource_names(output: str, label: str, *, allow_empty: bool = False) -> set[str]:
    names = {f"{kind}/{name}" for kind, name in RESOURCE_RE.findall(output)}
    if not names and not allow_empty:
        fail(f"{label} aapt2 resource dump contains no compiled resource entries")
    return names


def zip_entries(apk: Path, label: str) -> set[str]:
    try:
        with zipfile.ZipFile(apk) as archive:
            raw_names = archive.namelist()
            duplicate_names = sorted(
                name for name, count in Counter(raw_names).items() if count > 1
            )
            if duplicate_names:
                fail(f"{label} contains duplicate ZIP entries: {duplicate_names[0]!r}")
            names = set(raw_names)
            bad = [name for name in names if name.startswith("/") or ".." in Path(name).parts]
            if bad:
                fail(f"{label} contains unsafe ZIP paths: {bad[0]!r}")
            if "AndroidManifest.xml" not in names or "resources.arsc" not in names:
                fail(f"{label} is missing AndroidManifest.xml or resources.arsc")
            return names
    except zipfile.BadZipFile as exc:
        fail(f"{label} is not a valid APK ZIP: {exc}")


def _payload_entry(entries: set[str], resource_type: str, name: str, suffix: str) -> str:
    prefix = f"res/{resource_type}"
    candidates = sorted(
        entry
        for entry in entries
        if entry.startswith(prefix) and Path(entry).name == f"{name}{suffix}"
    )
    if len(candidates) != 1:
        fail(
            f"APK resource {resource_type}/{name} must have exactly one compiled payload "
            f"entry; found {candidates!r}"
        )
    return candidates[0]


def source_app_contract(
    manifest: Path,
    expected: Mapping[str, Any],
    label: str,
) -> dict[str, str]:
    """Read an Android app package/version contract from its source manifest."""

    manifest = require_file(manifest, f"{label} source manifest")
    try:
        document = ET.parse(manifest)
    except (ET.ParseError, OSError) as exc:
        fail(f"{label} source manifest cannot be parsed: {manifest}: {exc}")
    root = document.getroot()
    android_namespace = "{http://schemas.android.com/apk/res/android}"
    package = root.attrib.get("package", "")
    version_code = root.attrib.get(f"{android_namespace}versionCode", "")
    version_name = root.attrib.get(f"{android_namespace}versionName", "")
    if package != expected["package"]:
        fail(
            f"{label} source manifest package must be "
            f"{expected['package']!r}; got {package!r}"
        )
    if not version_code.isdigit() or int(version_code) <= 0 or not version_name:
        fail(
            f"{label} source manifest must declare a positive versionCode "
            "and non-empty versionName"
        )
    return {
        "package": package,
        "version_code": version_code,
        "version_name": version_name,
        "manifest_path": str(manifest),
        "manifest_sha256": sha256(manifest),
    }


def validate_browser_manifest_handlers(manifest: Path, label: str) -> None:
    """Require the product browser to own the normal web URL role.

    A launcher-only APK can look valid in an installed-app check while links
    still resolve to an inherited AOSP browser or an unhandled intent. Keep
    the handler requirement at the source-manifest boundary so the compiled
    proof cannot silently describe a browser that is not the web entry point.
    """

    manifest = require_file(manifest, f"{label} source manifest")
    try:
        document = ET.parse(manifest)
    except (ET.ParseError, OSError) as exc:
        fail(f"{label} source manifest cannot be parsed: {manifest}: {exc}")
    android_namespace = "{http://schemas.android.com/apk/res/android}"
    view_schemes: set[str] = set()
    root = document.getroot()
    for component in root.iter():
        if component.tag.rsplit("}", 1)[-1] not in {"activity", "activity-alias"}:
            continue
        for intent_filter in component:
            if intent_filter.tag.rsplit("}", 1)[-1] != "intent-filter":
                continue
            actions = {
                child.attrib.get(f"{android_namespace}name")
                for child in intent_filter
                if child.tag.rsplit("}", 1)[-1] == "action"
            }
            categories = {
                child.attrib.get(f"{android_namespace}name")
                for child in intent_filter
                if child.tag.rsplit("}", 1)[-1] == "category"
            }
            if (
                "android.intent.action.VIEW" not in actions
                or not {
                    "android.intent.category.DEFAULT",
                    "android.intent.category.BROWSABLE",
                }.issubset(categories)
            ):
                continue
            for data in intent_filter:
                if data.tag.rsplit("}", 1)[-1] != "data":
                    continue
                scheme = data.attrib.get(f"{android_namespace}scheme")
                if scheme in {"http", "https"}:
                    view_schemes.add(scheme)
    if view_schemes != {"http", "https"}:
        fail(
            f"{label} source manifest must handle VIEW/DEFAULT/BROWSABLE http and https intents; "
            f"got {sorted(view_schemes)!r}"
        )


APP_CONTRACTS: Mapping[str, Mapping[str, Any]] = {
    "home": {
        "apk_name": "MeoMeoHome.apk",
        "package": "dev.meomeoplayer.home",
        "version_code": "2026102507",
        "version_name": "0.9.26",
        "activity": "dev.meomeoplayer.home.MainActivity",
        "resources": (
            "drawable/meomeo_root",
            "drawable/meomeo_settings",
            "drawable/meomeo_folder",
            "drawable/ic_home_foreground",
            "drawable/phosphor_folder_simple_bold",
            "drawable/phosphor_gear_bold",
            "drawable/phosphor_magnifying_glass_bold",
            "drawable/phosphor_shield_check_bold",
            "drawable/phosphor_x_bold",
            "anim/meomeo_home_enter",
            "anim/meomeo_home_exit",
            "mipmap/ic_launcher",
        ),
        # Values resources are compiled into resources.arsc and therefore do
        # not have a standalone res/ ZIP member to validate.
        "compiled_only": (
            "color/meomeo_home_icon_background",
        ),
        "payloads": (
            ("drawable", "meomeo_root", ".png"),
            ("drawable", "meomeo_settings", ".png"),
            ("drawable", "meomeo_folder", ".png"),
            ("drawable", "ic_home_foreground", ".xml"),
            ("drawable", "phosphor_folder_simple_bold", ".xml"),
            ("drawable", "phosphor_gear_bold", ".xml"),
            ("drawable", "phosphor_magnifying_glass_bold", ".xml"),
            ("drawable", "phosphor_shield_check_bold", ".xml"),
            ("drawable", "phosphor_x_bold", ".xml"),
            ("anim", "meomeo_home_enter", ".xml"),
            ("anim", "meomeo_home_exit", ".xml"),
            ("mipmap", "ic_launcher", ".xml"),
        ),
    },
    "root": {
        "apk_name": "MeoMeoRoot.apk",
        "package": "dev.meomeoplayer.root",
        "version_code": "2026102503",
        "version_name": "0.5.13",
        # The launcher icon is an adaptive Phosphor shield-check asset.  The
        # dialog backgrounds and styles also compile into the resource table,
        # but they intentionally do not form part of this ZIP-payload contract:
        # drawable-night and day variants are allowed to produce more than one
        # compiled entry for the same logical resource.
        "resources": (
            "drawable/ic_root_foreground",
            "drawable/phosphor_magnifying_glass_bold",
            "drawable/phosphor_shield_check_bold",
            "drawable/phosphor_x_bold",
            "mipmap/ic_launcher",
        ),
        "payloads": (
            ("drawable", "ic_root_foreground", ".xml"),
            ("drawable", "phosphor_magnifying_glass_bold", ".xml"),
            ("drawable", "phosphor_shield_check_bold", ".xml"),
            ("drawable", "phosphor_x_bold", ".xml"),
            ("mipmap", "ic_launcher", ".xml"),
        ),
        "activity": "dev.meomeoplayer.root.MainActivity",
    },
    "browser": {
        "apk_name": "MeoMeoBrowser.apk",
        "package": "dev.meomeoplayer.browser",
        "version_code": "2026102501",
        "version_name": "1.0.0",
        "activity": "dev.meomeoplayer.browser.MainActivity",
        "resources": (
            "drawable/ic_arrow_clockwise",
            "drawable/ic_arrow_left",
            "drawable/ic_arrow_right",
            "drawable/ic_bookmarks_simple",
            "drawable/ic_dots_three_vertical",
            "drawable/ic_download_simple",
            "drawable/ic_globe_regular",
            "drawable/ic_info",
            "drawable/ic_magnifying_glass",
            "drawable/ic_plus",
            "drawable/ic_share_network",
            "drawable/ic_star",
            "drawable/ic_x",
        ),
        "payloads": (
            ("drawable", "ic_arrow_clockwise", ".xml"),
            ("drawable", "ic_arrow_left", ".xml"),
            ("drawable", "ic_arrow_right", ".xml"),
            ("drawable", "ic_bookmarks_simple", ".xml"),
            ("drawable", "ic_dots_three_vertical", ".xml"),
            ("drawable", "ic_download_simple", ".xml"),
            ("drawable", "ic_globe_regular", ".xml"),
            ("drawable", "ic_info", ".xml"),
            ("drawable", "ic_magnifying_glass", ".xml"),
            ("drawable", "ic_plus", ".xml"),
            ("drawable", "ic_share_network", ".xml"),
            ("drawable", "ic_star", ".xml"),
            ("drawable", "ic_x", ".xml"),
        ),
    },
}

# Home 0.9.27 introduced the regular-weight Phosphor vectors used by the
# accessibility-aware launcher controls.  Keep the original contract as the
# default for legacy receipts and fixtures; a current Home source manifest
# opts into this stricter compiled-resource contract below.
HOME_REGULAR_ICON_MIN_VERSION_CODE = 2026102508
HOME_REGULAR_ICON_RESOURCES = (
    "drawable/phosphor_folder_simple_regular",
    "drawable/phosphor_gear_regular",
    "drawable/phosphor_magnifying_glass_regular",
    "drawable/phosphor_shield_check_regular",
    "drawable/phosphor_x_regular",
)
HOME_REGULAR_ICON_PAYLOADS = (
    ("drawable", "phosphor_folder_simple_regular", ".xml"),
    ("drawable", "phosphor_gear_regular", ".xml"),
    ("drawable", "phosphor_magnifying_glass_regular", ".xml"),
    ("drawable", "phosphor_shield_check_regular", ".xml"),
    ("drawable", "phosphor_x_regular", ".xml"),
)


def apply_current_home_resource_contract(
    contract: dict[str, Any], source_version_code: str
) -> None:
    """Require Home's regular vectors for the current source contract."""

    if int(source_version_code) < HOME_REGULAR_ICON_MIN_VERSION_CODE:
        return
    contract["resources"] = tuple(contract["resources"]) + HOME_REGULAR_ICON_RESOURCES
    contract["payloads"] = tuple(contract["payloads"]) + HOME_REGULAR_ICON_PAYLOADS


def inspect_app(
    role: str,
    apk: Path,
    aapt2: Path,
    apksigner: Path,
    contract: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    contract = APP_CONTRACTS[role] if contract is None else contract
    apk = require_file(apk, f"{role} APK")
    label = f"{role} APK {apk}"
    badging = parse_badging(
        run_tool((str(aapt2), "dump", "badging", str(apk)), f"{label} aapt2 badging"),
        label,
    )
    if badging["package"] != contract["package"]:
        fail(f"{label} package must be {contract['package']!r}; got {badging['package']!r}")
    if badging["version_code"] != contract["version_code"] or badging["version_name"] != contract["version_name"]:
        fail(
            f"{label} must be version {contract['version_code']}/{contract['version_name']}; "
            f"got {badging['version_code']}/{badging['version_name']}"
        )
    if badging["launchable_activity"] != contract["activity"]:
        fail(
            f"{label} launchable activity must be {contract['activity']!r}; "
            f"got {badging['launchable_activity']!r}"
        )

    resources_output = run_tool(
        (str(aapt2), "dump", "resources", str(apk)),
        f"{label} aapt2 resources",
    )
    compiled_resources = resource_names(
        resources_output,
        label,
        allow_empty=not bool(contract["resources"]),
    )
    required_compiled_resources = set(contract["resources"]) | set(
        contract.get("compiled_only", ())
    )
    missing_resources = sorted(required_compiled_resources - compiled_resources)
    if missing_resources:
        fail(f"{label} is missing compiled resource IDs: {', '.join(missing_resources)}")
    entries = zip_entries(apk, label)
    payloads = {
        f"{resource_type}/{name}": _payload_entry(entries, resource_type, name, suffix)
        for resource_type, name, suffix in contract["payloads"]
    }
    # A filename alone is insufficient evidence that the resource was baked
    # into the APK.  Require a non-empty ZIP member for every contract payload
    # so an accidentally generated empty placeholder cannot pass export.
    try:
        with zipfile.ZipFile(apk) as archive:
            for resource_name, payload_entry in payloads.items():
                if archive.getinfo(payload_entry).file_size <= 0:
                    fail(
                        f"APK resource {resource_name} has an empty compiled payload: "
                        f"{payload_entry}"
                    )
    except KeyError as exc:
        fail(f"{label} payload entry disappeared while validating ZIP: {exc}")
    except zipfile.BadZipFile as exc:
        fail(f"{label} is not a valid APK ZIP while validating payloads: {exc}")
    signing = parse_signing(
        run_tool(
            (str(apksigner), "verify", "--verbose", "--print-certs", str(apk)),
            f"{label} apksigner",
        ),
        label,
    )
    return {
        "apk_name": contract["apk_name"],
        "apk_path": str(apk),
        "apk_sha256": sha256(apk),
        "package": badging["package"],
        "version_code": int(badging["version_code"]),
        "version_name": badging["version_name"],
        "launchable_activity": badging["launchable_activity"],
        "signer_cert_sha256": signing["certificate_sha256"],
        "v3_verified": signing["v3_verified"],
        "compiled_resources": sorted(required_compiled_resources),
        "payload_entries": payloads,
    }


def validate(
    home_apk: Path,
    root_apk: Path,
    aapt2: Path,
    apksigner: Path,
    expected_platform_cert_sha256: str | None = None,
    root_manifest: Path | None = None,
    home_manifest: Path | None = None,
    browser_apk: Path | None = None,
    browser_manifest: Path | None = None,
) -> dict[str, Any]:
    aapt2 = require_file(aapt2, "aapt2", executable=True)
    apksigner = require_file(apksigner, "apksigner", executable=True)
    if expected_platform_cert_sha256 is not None:
        expected_platform_cert_sha256 = expected_platform_cert_sha256.lower()
        if not HASH_RE.fullmatch(expected_platform_cert_sha256):
            fail("expected platform certificate must be a SHA-256 digest")
    contracts = {
        role: dict(contract)
        for role, contract in APP_CONTRACTS.items()
    }
    source_contracts: dict[str, dict[str, str]] = {}
    for role, manifest, label in (
        ("home", home_manifest, "Home"),
        ("root", root_manifest, "RootManager"),
        ("browser", browser_manifest, "Browser"),
    ):
        if manifest is None:
            continue
        if role == "browser":
            validate_browser_manifest_handlers(manifest, label)
        source_contract = source_app_contract(manifest, contracts[role], label)
        if role == "home":
            apply_current_home_resource_contract(
                contracts[role], source_contract["version_code"]
            )
        contracts[role].update(
            version_code=source_contract["version_code"],
            version_name=source_contract["version_name"],
        )
        source_contracts[role] = source_contract
    apps = {
        "home": inspect_app("home", home_apk, aapt2, apksigner, contracts["home"]),
        "root": inspect_app("root", root_apk, aapt2, apksigner, contracts["root"]),
    }
    if (browser_apk is None) != (browser_manifest is None):
        fail("browser APK and browser source manifest must be supplied together")
    if browser_apk is not None:
        apps["browser"] = inspect_app(
            "browser", browser_apk, aapt2, apksigner, contracts["browser"]
        )
    signers = {apps[role]["signer_cert_sha256"] for role in apps}
    if len(signers) != 1:
        fail("product app APKs are signed by different certificates")
    platform_cert = next(iter(signers))
    if expected_platform_cert_sha256 is not None and platform_cert != expected_platform_cert_sha256:
        fail(
            "Home/Root signer does not match the expected platform certificate: "
            f"expected {expected_platform_cert_sha256}, got {platform_cert}"
        )
    result = {
        "schema": SCHEMA,
        "status": "PASSED",
        "platform_cert_sha256": platform_cert,
        "apps": apps,
        "contract": {
            "home_resources": list(contracts["home"]["resources"]),
            "root_resources": list(contracts["root"]["resources"]),
            "home_version_code": int(contracts["home"]["version_code"]),
            "root_version_code": int(contracts["root"]["version_code"]),
        },
        "tools": {"aapt2": str(aapt2), "apksigner": str(apksigner)},
    }
    if "browser" in apps:
        result["contract"]["browser_version_code"] = int(contracts["browser"]["version_code"])
    if source_contracts:
        result["source_contracts"] = {
            role: {
                "manifest_path": source_contract["manifest_path"],
                "manifest_sha256": source_contract["manifest_sha256"],
                "package": source_contract["package"],
                "version_code": int(source_contract["version_code"]),
                "version_name": source_contract["version_name"],
            }
            for role, source_contract in source_contracts.items()
        }
    # Preserve the original Root-only receipt shape for existing guest proof
    # readers while exposing the generalized source contracts above.
    if "root" in source_contracts:
        source_contract = source_contracts["root"]
        result["source_contract"] = {
            "root_manifest_path": source_contract["manifest_path"],
            "root_manifest_sha256": source_contract["manifest_sha256"],
            "root_package": source_contract["package"],
            "root_version_code": int(source_contract["version_code"]),
            "root_version_name": source_contract["version_name"],
        }
    return result


def write_json(path: Path, value: Mapping[str, Any]) -> None:
    if path.is_symlink() or (path.exists() and not path.is_file()):
        fail(f"resource proof output is not a replaceable regular file: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    try:
        temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
        os.chmod(path, 0o600)
    finally:
        temporary.unlink(missing_ok=True)


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home-apk", required=True, type=Path)
    parser.add_argument("--root-apk", required=True, type=Path)
    parser.add_argument("--aapt2", required=True, type=Path)
    parser.add_argument("--apksigner", required=True, type=Path)
    parser.add_argument("--expected-platform-cert-sha256")
    parser.add_argument(
        "--root-manifest",
        type=Path,
        help="Read the RootManager package/version contract from this source manifest",
    )
    parser.add_argument(
        "--home-manifest",
        type=Path,
        help="Read the Home package/version contract from this source manifest",
    )
    parser.add_argument(
        "--browser-apk",
        type=Path,
        help="Validate the product browser APK and require its source manifest",
    )
    parser.add_argument(
        "--browser-manifest",
        type=Path,
        help="Read the product browser package/version and URL-handler contract",
    )
    parser.add_argument("--output", required=True, type=Path)
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    try:
        args = parse_args(sys.argv[1:] if argv is None else argv)
        result = validate(
            args.home_apk,
            args.root_apk,
            args.aapt2,
            args.apksigner,
            args.expected_platform_cert_sha256,
            args.root_manifest,
            args.home_manifest,
            args.browser_apk,
            args.browser_manifest,
        )
        write_json(args.output, result)
        print(json.dumps(result, sort_keys=True))
        return 0
    except ResourceValidationError as exc:
        print(f"validate-meomeo-app-resources: error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
