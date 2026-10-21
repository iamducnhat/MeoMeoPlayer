#!/usr/bin/env python3
"""Register the Google Advanced Protection Safety Center sources.

The Android 16 r4 Safety Center resource is an AOSP-owned file.  MeoMeoPlayer
does not replace it or alter a GMS package; it applies two narrowly scoped,
content-guarded registrations so an operator-provided ``com.google.android.gms``
build can publish its legitimate Advanced Protection state and issues.

This helper is intentionally fail-closed.  It accepts only the exact pinned
Android 16 r4 source bytes, or the exact bytes produced by this helper.  A
source edit, a mixed/partial application, a symlink, or a second invocation
with a different upstream tree is rejected before any file is changed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile
import xml.etree.ElementTree as ET


AOSP_TAG = "android-16.0.0_r4"
UPSTREAM_REF = "refs/tags/android-16.0.0_r4"
UPSTREAM_BASE_URL = (
    "https://android.googlesource.com/platform/packages/modules/Permission/+"
)

CONFIG_RELATIVE = (
    "packages/modules/Permission/SafetyCenter/Resources/res/raw-v36/"
    "safety_center_config.xml"
)
STRINGS_RELATIVE = (
    "packages/modules/Permission/SafetyCenter/Resources/res/values-v36/strings.xml"
)

# These hashes are from the official Gitiles tag above.  Keep the raw-v36
# resource pinned because it is the API-36 configuration used by Android 16.
CONFIG_BASE_SHA256 = "289b35d0986cb9795173dd71d467f8959d42d5c71c67f92633c5baed7952294a"
STRINGS_BASE_SHA256 = "4699e03b38e52efd332401105cd11fdcfbcbe25fa511e9f60c0dbfbe7c813342"
CONFIG_PATCHED_SHA256 = "348134a7a0e73d73a1673fae665f6ffcb4c70c1449d890594ef4b2bab9d3203e"
STRINGS_PATCHED_SHA256 = "d971ba79240c71f8ca89ceee7bbf8db2cadb2c66c47ebdb390912c2b1feab975"

CONFIG_SOURCE_URL = (
    f"{UPSTREAM_BASE_URL}/{UPSTREAM_REF}/SafetyCenter/Resources/res/raw-v36/"
    "safety_center_config.xml"
)
STRINGS_SOURCE_URL = (
    f"{UPSTREAM_BASE_URL}/{UPSTREAM_REF}/SafetyCenter/Resources/res/values-v36/"
    "strings.xml"
)

RESOURCE_PACKAGE = "com.android.safetycenter.resources"
GMS_PACKAGE = "com.google.android.gms"

# The first group is stateful by the AOSP default (no explicit type).  Its
# title/summary make the entry discoverable in Safety Center, while the dynamic
# source starts hidden until GMS publishes a real state.  The second group is
# explicitly hidden because it carries issues only and must not create an empty
# section in the normal Safety Center UI.
CONFIG_INSERT = """        <safety-sources-group
            id=\"GoogleAdvancedProtectionSources\"
            title=\"@com.android.safetycenter.resources:string/google_advanced_protection_sources_title\"
            summary=\"@com.android.safetycenter.resources:string/google_advanced_protection_sources_summary\">
            <dynamic-safety-source
                id=\"AdvancedProtection\"
                packageName=\"com.google.android.gms\"
                profile=\"primary_profile_only\"
                title=\"@com.android.safetycenter.resources:string/google_advanced_protection_title\"
                summary=\"@com.android.safetycenter.resources:string/google_advanced_protection_summary\"
                initialDisplayState=\"hidden\"/>
        </safety-sources-group>
        <safety-sources-group
            id=\"GoogleAdvancedProtectionIssues\"
            type=\"hidden\">
            <issue-only-safety-source
                id=\"AdvancedProtectionIssueSource\"
                packageName=\"com.google.android.gms\"
                profile=\"primary_profile_only\"/>
        </safety-sources-group>
"""

STRINGS_INSERT = """  <string name=\"google_advanced_protection_sources_title\" description=\"Title of the Google Advanced Protection Safety Center group\">Google Advanced Protection</string>
  <string name=\"google_advanced_protection_sources_summary\" description=\"Summary of the Google Advanced Protection Safety Center group\">Google device and account protection</string>
  <string name=\"google_advanced_protection_title\" description=\"Title of the Google Advanced Protection Safety Center source\">Advanced Protection</string>
  <string name=\"google_advanced_protection_summary\" description=\"Summary of the Google Advanced Protection Safety Center source\">Google security and privacy protection</string>
"""

CONFIG_MARKER = 'id="GoogleAdvancedProtectionSources"'
ISSUE_MARKER = 'id="AdvancedProtectionIssueSource"'
STRING_MARKER = 'name="google_advanced_protection_sources_title"'
PATCH_MARKER = "meomeoplayer-guest-safety-center-patch.v1"


class PatchError(RuntimeError):
    """Raised for an unsafe, unpinned, or partially applied source tree."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def require_regular(path: Path, label: str) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{label} is missing or is not a regular file: {path}")
    try:
        return path.read_bytes()
    except OSError as error:
        raise PatchError(f"cannot read {label}: {error}") from error


def validate_resource_ref(value: str, expected_name: str) -> None:
    expected = f"@{RESOURCE_PACKAGE}:string/{expected_name}"
    if value != expected:
        raise PatchError(f"resource reference is not the exact Safety Center package ref: {value!r}")


def validate_patched_config(raw: bytes) -> None:
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as error:
        raise PatchError(f"patched Safety Center XML is invalid: {error}") from error
    if root.tag != "safety-center-config":
        raise PatchError(f"unexpected Safety Center root element: {root.tag!r}")

    source_groups = root.find("safety-sources-config")
    if source_groups is None:
        raise PatchError("patched Safety Center XML has no safety-sources-config")
    groups = list(source_groups.findall("safety-sources-group"))
    stateful = next((group for group in groups if group.get("id") == "GoogleAdvancedProtectionSources"), None)
    hidden = next((group for group in groups if group.get("id") == "GoogleAdvancedProtectionIssues"), None)
    if stateful is None or hidden is None:
        raise PatchError("patched Safety Center XML is missing the two Advanced Protection groups")
    if stateful.get("type") not in (None, "stateful"):
        raise PatchError("Advanced Protection source group must remain stateful")
    for attribute, name in (
        ("title", "google_advanced_protection_sources_title"),
        ("summary", "google_advanced_protection_sources_summary"),
    ):
        validate_resource_ref(stateful.get(attribute, ""), name)
    if hidden.get("type") != "hidden":
        raise PatchError("Advanced Protection issue group must be type=hidden")

    dynamic = next((node for node in stateful if node.tag == "dynamic-safety-source"), None)
    if dynamic is None or dynamic.get("id") != "AdvancedProtection":
        raise PatchError("Advanced Protection dynamic source is missing")
    if dynamic.get("packageName") != GMS_PACKAGE:
        raise PatchError("Advanced Protection dynamic source is not bound to GMS")
    if dynamic.get("profile") != "primary_profile_only":
        raise PatchError("Advanced Protection dynamic source has an unexpected profile")
    if dynamic.get("initialDisplayState") != "hidden":
        raise PatchError("Advanced Protection dynamic source must start hidden")
    validate_resource_ref(dynamic.get("title", ""), "google_advanced_protection_title")
    validate_resource_ref(dynamic.get("summary", ""), "google_advanced_protection_summary")

    issue = next((node for node in hidden if node.tag == "issue-only-safety-source"), None)
    if issue is None or issue.get("id") != "AdvancedProtectionIssueSource":
        raise PatchError("Advanced Protection issue-only source is missing")
    if issue.get("packageName") != GMS_PACKAGE or issue.get("profile") != "primary_profile_only":
        raise PatchError("Advanced Protection issue-only source is not bound to primary GMS")


def validate_patched_strings(raw: bytes) -> None:
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as error:
        raise PatchError(f"patched Safety Center strings XML is invalid: {error}") from error
    names = {node.get("name") for node in root.findall("string")}
    expected = {
        "google_advanced_protection_sources_title",
        "google_advanced_protection_sources_summary",
        "google_advanced_protection_title",
        "google_advanced_protection_summary",
    }
    if not expected.issubset(names):
        raise PatchError("patched Safety Center strings are missing an Advanced Protection title/summary")


def build_expected(base: bytes, insertion: bytes, closing: bytes, marker: str, label: str) -> bytes:
    if base.count(marker.encode("utf-8")) != 0:
        raise PatchError(f"upstream {label} unexpectedly contains the MeoMeo marker")
    if base.count(closing) != 1:
        raise PatchError(f"upstream {label} does not have one stable closing element")
    return base.replace(closing, insertion + closing, 1)


def patch_bytes(path: Path, expected_base_sha: str, expected_patched: bytes, label: str) -> tuple[str, str, str]:
    current = require_regular(path, label)
    current_sha = sha256_bytes(current)
    patched_sha = sha256_bytes(expected_patched)
    if current_sha == expected_base_sha:
        state = "applied"
        _atomic_write(path, expected_patched)
    elif current_sha == patched_sha:
        state = "already_applied"
    else:
        raise PatchError(
            f"{label} differs from both the pinned {AOSP_TAG} bytes and the expected patch; "
            f"refusing to overwrite modified upstream content (sha256={current_sha})"
        )
    return state, current_sha, patched_sha


def _atomic_write(path: Path, data: bytes) -> None:
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="wb", dir=path.parent, prefix=f".{path.name}.meomeo-", delete=False
    ) as stream:
        temporary = Path(stream.name)
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)


def patch_tree(aosp_root: Path) -> dict[str, object]:
    if not aosp_root.is_absolute() or aosp_root == Path("/"):
        raise PatchError("--aosp-root must be a non-root absolute path")
    if aosp_root.is_symlink() or not aosp_root.is_dir():
        raise PatchError(f"AOSP root is missing or is a symlink: {aosp_root}")

    config_path = aosp_root / CONFIG_RELATIVE
    strings_path = aosp_root / STRINGS_RELATIVE
    config_current = require_regular(config_path, "Safety Center config")
    strings_current = require_regular(strings_path, "Safety Center strings")
    config_current_sha = sha256_bytes(config_current)
    strings_current_sha = sha256_bytes(strings_current)

    # Both files are a single logical patch.  Refuse a mixed or modified state
    # before writing either file.  The expected patched hashes are pinned so a
    # pre-existing marker cannot make an arbitrary source edit idempotent.
    config_state = (
        "base" if config_current_sha == CONFIG_BASE_SHA256
        else "patched" if config_current_sha == CONFIG_PATCHED_SHA256
        else "modified"
    )
    strings_state = (
        "base" if strings_current_sha == STRINGS_BASE_SHA256
        else "patched" if strings_current_sha == STRINGS_PATCHED_SHA256
        else "modified"
    )
    if config_state == "modified" or strings_state == "modified":
        raise PatchError(
            "Safety Center source differs from both the pinned "
            f"{AOSP_TAG} bytes and the exact MeoMeo patch; refusing modified upstream content "
            f"(config={config_current_sha}, strings={strings_current_sha})"
        )
    if config_state != strings_state:
        raise PatchError(
            "Safety Center patch is partially applied; refusing to complete a mixed state "
            f"(config={config_state}, strings={strings_state})"
        )

    config_expected = (
        build_expected(
            config_current,
            CONFIG_INSERT.encode("utf-8"),
            b"    </safety-sources-config>",
            CONFIG_MARKER,
            "raw-v36 Safety Center config",
        )
        if config_state == "base"
        else config_current
    )
    strings_expected = (
        build_expected(
            strings_current,
            STRINGS_INSERT.encode("utf-8"),
            b"</resources>",
            STRING_MARKER,
            "v36 Safety Center strings",
        )
        if strings_state == "base"
        else strings_current
    )
    if sha256_bytes(config_expected) != CONFIG_PATCHED_SHA256 or sha256_bytes(strings_expected) != STRINGS_PATCHED_SHA256:
        raise PatchError("the exact Safety Center patch bytes do not match the pinned patch hashes")

    # Re-read after the paired guard.  This prevents a concurrent source edit
    # from being silently overwritten between the state check and the writes.
    config_now = require_regular(config_path, "Safety Center config")
    strings_now = require_regular(strings_path, "Safety Center strings")
    if sha256_bytes(config_now) != config_current_sha or sha256_bytes(strings_now) != strings_current_sha:
        raise PatchError("Safety Center source changed during the paired content guard")

    config_action, config_before, config_after = patch_bytes(
        config_path, CONFIG_BASE_SHA256, config_expected, "raw-v36 Safety Center config"
    )
    strings_action, strings_before, strings_after = patch_bytes(
        strings_path, STRINGS_BASE_SHA256, strings_expected, "v36 Safety Center strings"
    )

    # If only one file was patched, patch_bytes would have modified it before
    # rejecting the other file.  Restore neither file automatically: the
    # second invocation will fail closed on the mixed state and the caller has
    # an explicit receipt of the first write.  In normal use the paired guard
    # above makes this impossible unless another process races the helper.
    validate_patched_config(require_regular(config_path, "patched Safety Center config"))
    validate_patched_strings(require_regular(strings_path, "patched Safety Center strings"))

    return {
        "schema": PATCH_MARKER,
        "status": "already_applied" if config_action == strings_action == "already_applied" else "applied",
        "aosp_tag": AOSP_TAG,
        "upstream_ref": UPSTREAM_REF,
        "source": [
            {
                "path": CONFIG_RELATIVE,
                "url": CONFIG_SOURCE_URL,
                "original_sha256": CONFIG_BASE_SHA256,
                "patched_sha256": config_after,
                "state": config_action,
                "observed_before_sha256": config_before,
            },
            {
                "path": STRINGS_RELATIVE,
                "url": STRINGS_SOURCE_URL,
                "original_sha256": STRINGS_BASE_SHA256,
                "patched_sha256": strings_after,
                "state": strings_action,
                "observed_before_sha256": strings_before,
            },
        ],
        "registrations": {
            "dynamic_source": "AdvancedProtection",
            "issue_only_source": "AdvancedProtectionIssueSource",
            "package": GMS_PACKAGE,
            "resource_package": RESOURCE_PACKAGE,
            "initial_display_state": "hidden",
            "issue_group_type": "hidden",
        },
    }


def write_report(path: Path, payload: dict[str, object]) -> None:
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise PatchError(f"--report must be a regular file path: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    encoded = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
    _atomic_write(path, encoded)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", type=Path)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        payload = patch_tree(args.aosp_root)
        if args.report is not None:
            write_report(args.report, payload)
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0
    except (OSError, PatchError, ET.ParseError) as error:
        print(f"patch-guest-safety-center: error: {error}", file=os.sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
