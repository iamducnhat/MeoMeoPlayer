#!/usr/bin/env python3
"""Validate and optionally stage native app resource overlays.

Default mode is read-only. --apply copies only allow-listed resource files
into the supplied AOSP/device overlay destination. It never edits an AOSP
app source project and never enables a feature flag unless the pinned
release aconfig value is already ENABLED.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

DESKCLOCK_REVISION = "862d59edb22a4dba31066ece596e87c1cbfe36d0"
DOCUMENTSUI_REVISION = "ca99454776b47322576e6dfb5f00cb778e3b3fd0"
ALLOWED_APP_ROOTS = ("DeskClock", "DocumentsUI")
PREIMAGE_EXPECTED = {
    "DeskClock/res/values/themes.xml": "8c28b46ffcaf4642f38a1b317c15ba2567f4a4ff1315755ed8ac3ea25d54d03c",
    "DeskClock/res/values/colors.xml": "21d1d56ad026d738906676631c07b438d1b641b2aa0f0feec0afd0740f36e826",
    "DeskClock/res/values/dimens.xml": "eb708eaff7438348adaff35b574c1c75f68c504ca98f78083fc80c9394d1133e",
    "DeskClock/AndroidManifest.xml": "a2dd2f65dc45020cc58c199a2a17203f1a2e317b77723aa829149563b09e7239",
    "DocumentsUI/res/values/themes.xml": "4b1f7cebe2abd7d92d0f382f927aa530ae9ca61ed29d3ed2402a8158f26c34de",
    "DocumentsUI/res/values/colors.xml": "267443acd865c67bb6480c6528ed3bae37b987bb9ac300fa39137f8b4eb340c5",
    "DocumentsUI/res/values/dimens.xml": "cdc2f53d9b86df926c091359f855beeb71d08a4a11281cc1cdac438faa283259",
    "DocumentsUI/AndroidManifest.xml": "9a50bed10044c7bc4cda5405b255897c56f74b272a0d998e35b3379e62723d8c",
}
# The native UI patch helper runs immediately before this resource-only helper
# in the guest build. Its exact source additions are the only app-project dirty
# paths accepted here. Keeping these hashes local makes this gate fail closed
# even if the UI-patch receipt is replaced or omitted.
UI_PATCH_ALLOWED_DIRTY = {
    "DeskClock": {
        "Android.bp": "2a41aa4abb29777d425d5cea8300368b9d3afc7514001ce0d93ebce7b7b9a7ac",
        "src/dev/meomeoplayer/ui/MeoMeoColorMath.java": "cd5f1be8b40ebca86765611d195feb3a67ca268448ffab839779e0d65fde412d",
        "src/dev/meomeoplayer/ui/MeoMeoContinuousCornerDrawable.java": "0d83b4b95f2f8cf55fa53c1d62147839efdfd4b738250254b8f5ca1be89cc932",
        "src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
        "src/dev/meomeoplayer/ui/MeoMeoCornerPath.java": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
        "src/dev/meomeoplayer/ui/MeoMeoDensity.java": "b0449e6abe29e21da4269799a7da1e6222eeb52eb1d45b0bbd00503517071a8f",
        "src/dev/meomeoplayer/ui/MeoMeoDesignTokens.java": "8b97b0b39e53701e76a32e6f8539c259002703540c74a82f16e966e38eafd3d5",
        "src/dev/meomeoplayer/ui/MeoMeoIconMetrics.java": "7f5ad165aabb4c4437f830f2634952f9d38a6a5c0e27d3ff9a7a03fd4fe42c5c",
        "src/dev/meomeoplayer/ui/MeoMeoMotion.java": "68017508a6c260f4f7e0edd71607ad5102419f47a2046960f9ad7ef3595256ff",
        "src/com/android/deskclock/MeoMeoAlarmActionDrawable.java": "384033d43482d3ba54f826308c4a440cb9166af0641d540e471345b5922a39f2",
    },
    "DocumentsUI": {
        "src/dev/meomeoplayer/ui/MeoMeoColorMath.java": "cd5f1be8b40ebca86765611d195feb3a67ca268448ffab839779e0d65fde412d",
        "src/dev/meomeoplayer/ui/MeoMeoContinuousCornerDrawable.java": "0d83b4b95f2f8cf55fa53c1d62147839efdfd4b738250254b8f5ca1be89cc932",
        "src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
        "src/dev/meomeoplayer/ui/MeoMeoCornerPath.java": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
        "src/dev/meomeoplayer/ui/MeoMeoDensity.java": "b0449e6abe29e21da4269799a7da1e6222eeb52eb1d45b0bbd00503517071a8f",
        "src/dev/meomeoplayer/ui/MeoMeoDesignTokens.java": "8b97b0b39e53701e76a32e6f8539c259002703540c74a82f16e966e38eafd3d5",
        "src/dev/meomeoplayer/ui/MeoMeoIconMetrics.java": "7f5ad165aabb4c4437f830f2634952f9d38a6a5c0e27d3ff9a7a03fd4fe42c5c",
        "src/dev/meomeoplayer/ui/MeoMeoMotion.java": "68017508a6c260f4f7e0edd71607ad5102419f47a2046960f9ad7ef3595256ff",
        "src/com/android/documentsui/MeoMeoBottomSheetDrawable.java": "b250a4aa259c5cc692b9432c6885d1e432ff60a0c4951c4ae937ce03c16faeab",
    },
}
OVERLAY_ROOT = (
    Path(__file__).resolve().parents[1]
    / "device/meomeo/meomeo_arm64/overlay/packages/apps"
)

def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()

def run_git(project: Path, *args: str) -> str:
    return subprocess.check_output(
        ["git", "-C", str(project), *args], text=True, stderr=subprocess.STDOUT
    ).rstrip()


def _manifest_failures(manifest_path: Path) -> tuple[list[str], list[dict[str, str]]]:
    try:
        value = json.loads(manifest_path.read_text())
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        return [f"preimage manifest is not valid JSON: {error}"], []
    if not isinstance(value, list):
        return ["preimage manifest must be a JSON array"], []
    if len(value) != len(PREIMAGE_EXPECTED):
        return [
            f"preimage manifest must contain exactly {len(PREIMAGE_EXPECTED)} pinned entries; found {len(value)}"
        ], []
    failures = []
    entries = []
    seen = set()
    for index, entry in enumerate(value):
        if not isinstance(entry, dict) or set(entry) != {"path", "sha256"}:
            failures.append(f"preimage entry {index} must contain exactly path and sha256")
            continue
        relative = entry.get("path")
        digest = entry.get("sha256")
        if not isinstance(relative, str) or relative in seen:
            failures.append(f"preimage entry {index} has a missing or duplicate path")
            continue
        seen.add(relative)
        if relative not in PREIMAGE_EXPECTED:
            failures.append(f"unexpected preimage path: {relative}")
        if not isinstance(digest, str) or digest != PREIMAGE_EXPECTED.get(relative):
            failures.append(f"preimage manifest SHA is not the pinned value: {relative}")
        entries.append({"path": relative, "sha256": digest})
    missing = sorted(set(PREIMAGE_EXPECTED) - seen)
    if missing:
        failures.append(f"preimage manifest omitted pinned entries: {missing}")
    return failures, entries


def _validate_known_ui_dirty_paths(
    project_name: str, project: Path, status: str
) -> list[str]:
    allowed = UI_PATCH_ALLOWED_DIRTY[project_name]
    dirty = []
    failures = []
    for line in status.splitlines():
        if not line:
            continue
        if len(line) < 4:
            failures.append(f"{project_name}: malformed git status line: {line!r}")
            continue
        relative = line[3:]
        if relative not in allowed:
            failures.append(f"{project_name}: unexpected dirty source path: {relative}")
            continue
        path = project / relative
        if not path.is_file() or sha256(path) != allowed[relative]:
            failures.append(f"{project_name}: known UI-patch path has unexpected bytes: {relative}")
            continue
        dirty.append(relative)
    if dirty and set(dirty) != set(allowed):
        missing = sorted(set(allowed) - set(dirty))
        failures.append(f"{project_name}: UI patch dirty state is incomplete; missing {missing}")
    return failures


def verify_preimages(aosp_root: Path, manifest_path: Path) -> list[str]:
    manifest_failures, entries = _manifest_failures(manifest_path)
    failures = list(manifest_failures)
    expected = {
        "DeskClock": (
            aosp_root / "packages/apps/DeskClock",
            DESKCLOCK_REVISION,
        ),
        "DocumentsUI": (
            aosp_root / "packages/apps/DocumentsUI",
            DOCUMENTSUI_REVISION,
        ),
    }
    for project_name, (project, revision) in expected.items():
        actual = run_git(project, "rev-parse", "HEAD")
        if actual != revision:
            failures.append(
                f"{project_name}: expected revision {revision}, found {actual}"
            )
        status = run_git(project, "status", "--short", "--untracked-files=all")
        failures.extend(_validate_known_ui_dirty_paths(project_name, project, status))
    for entry in entries:
        relative = entry.get("path")
        if not isinstance(relative, str):
            continue
        if "/" not in relative:
            failures.append(f"invalid preimage path: {relative}")
            continue
        project_name, app_relative = relative.split("/", 1)
        if project_name not in ALLOWED_APP_ROOTS:
            failures.append(f"unexpected preimage project: {project_name}")
            continue
        if relative not in PREIMAGE_EXPECTED:
            continue
        path = aosp_root / "packages/apps" / project_name / app_relative
        if not path.is_file():
            failures.append(f"missing preimage: {path}")
            continue
        actual = sha256(path)
        if actual != PREIMAGE_EXPECTED[relative]:
            failures.append(
                f"preimage SHA mismatch: {path}: {actual} != {PREIMAGE_EXPECTED[relative]}"
            )
    return failures

def overlay_files(overlay_root: Path) -> list[Path]:
    return sorted(path for path in overlay_root.rglob("*") if path.is_file())

def verify_overlay(overlay_root: Path) -> list[str]:
    failures = []
    for path in overlay_files(overlay_root):
        relative = path.relative_to(overlay_root).as_posix()
        parts = relative.split("/", 2)
        if len(parts) < 2 or parts[0] not in ALLOWED_APP_ROOTS:
            failures.append(f"overlay outside allowed app roots: {relative}")
            continue
        if parts[1] != "res":
            failures.append(f"overlay outside res/: {relative}")
        if path.suffix == ".xml":
            try:
                ET.parse(path)
            except ET.ParseError as error:
                failures.append(f"invalid XML {relative}: {error}")
    config = overlay_root / "DocumentsUI/res/values/config.xml"
    if not config.is_file() or "force_material3" not in config.read_text():
        failures.append("DocumentsUI force_material3 resource overlay is missing")
    return failures

def verify_flag(aosp_root: Path) -> list[str]:
    flag = (
        aosp_root
        / "build/release/aconfig/bp4a/com.android.documentsui.flags"
        / "use_material3_flag_values.textproto"
    )
    if not flag.is_file() or "state: ENABLED" not in flag.read_text():
        return [f"bp4a use_material3 is not proven enabled: {flag}"]
    return []

def stage(overlay_root: Path, destination: Path) -> None:
    for path in overlay_files(overlay_root):
        relative = path.relative_to(overlay_root)
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, target)

def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", type=Path, required=True)
    parser.add_argument("--preimage-manifest", type=Path, required=True)
    parser.add_argument("--overlay-root", type=Path, default=OVERLAY_ROOT)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()

    aosp_root = args.aosp_root.resolve()
    overlay_root = args.overlay_root.resolve()
    failures = []
    failures.extend(
        verify_preimages(aosp_root, args.preimage_manifest.resolve())
    )
    failures.extend(verify_flag(aosp_root))
    failures.extend(verify_overlay(overlay_root))
    report = {
        "schema": "meomeo.system-apps-modernization-check.v1",
        "mode": "apply" if args.apply else "check",
        "aosp_root": str(aosp_root),
        "overlay_root": str(overlay_root),
        "overlay_files": [
            {
                "path": path.relative_to(overlay_root).as_posix(),
                "sha256": sha256(path),
            }
            for path in overlay_files(overlay_root)
        ],
        "failures": failures,
    }
    if not failures and args.apply:
        destination = (
            aosp_root / "device/meomeo/meomeo_arm64/overlay/packages/apps"
        )
        stage(overlay_root, destination)
        report["staged_destination"] = str(destination)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(
            json.dumps(report, indent=2, sort_keys=True) + "\n"
        )
    if failures:
        for failure in failures:
            print("FAIL: " + failure, file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
