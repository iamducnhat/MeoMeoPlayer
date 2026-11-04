#!/usr/bin/env python3
"""Apply the pinned Android 16 Quickstep modern Recents source patch.

The patch styles the native Launcher3 Recents task card, snapshot thumbnail,
legacy thumbnail path, and task action popup.  It also gives the real
fallback Recents activity an opaque, dynamic Material surface so an empty
overview does not expose the Home wallpaper and dock.  The task stack, snapshot
binding, launch, dismiss, switch, and popup action callbacks remain owned by
AOSP Quickstep.  A small resource-qualified layout policy lets the real popup
remain usable at 225dp and fontScale >= 1.5 without changing the user's
fontScale or shrinking platform touch targets.

This is a source contract helper.  It requires the reviewed Launcher3
revision, rejects an unknown or mixed state for every touched file, applies a
zero-fuzz patch, and records a provenance receipt.  It does not claim that an
AOSP image was built, booted, or visually/runtime validated.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from typing import Mapping


AOSP_TAG = "android-16.0.0_r4"
LAUNCHER_PROJECT = Path("packages/apps/Launcher3")
LAUNCHER_PROJECT_TAG_OBJECT = "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e"
LAUNCHER_PROJECT_REVISION = "bbd0e27be08cf2f957b62f5af95669b3203b92a0"
PATCH_RELATIVE = Path("GuestOS/navigation/quickstep-modern-recents.patch")
PATCH_SHA256 = "0e8afde005e03d51dc23563aea0d5dfb017cf766941c377789d148cc53ec8992"
V12_LEGACY_PATCH_RELATIVE = Path("GuestOS/navigation/quickstep-modern-recents-v12.patch")
V12_LEGACY_PATCH_SHA256 = "973d3421ab110de00fc8247a4ac08714a2424c9dd9c1c73956d9b872cd8ec89a"
REPORT_SCHEMA = "meomeoplayer.quickstep-modern-recents-patch.v2"

# Paths are relative to packages/apps/Launcher3.  The five pre-existing
# sources also carry their pinned Git object ids so a dirty unrelated
# TouchInteractionService.java (the hidden-nav patch) does not weaken this
# helper's source gate.
SOURCE_FILES: dict[Path, dict[str, str | None]] = {
    Path("quickstep/res/values/dimens.xml"): {
        "blob_sha1": "1b0a6ed69516cf11c26a95eafad86b6d39011e8c",
        "before": "33ca5caf64a8a44e012128be2cd721d820a4f5dab5b7d09e6ded98a2955f5d37",
        "after": "156ca9c0d9bbfe4892cf5272b8c6028ef9f2e1032233a0744e68ad2938c70f84",
        "v12_after": "156ca9c0d9bbfe4892cf5272b8c6028ef9f2e1032233a0744e68ad2938c70f84",
        "v12_touched": "true",
    },
    Path("quickstep/res/values-w225dp/dimens.xml"): {
        "blob_sha1": None,
        "before": None,
        "after": "3554921270318afa51807a5b2769d9f173cabe06ac3332cb4cd17738e3cbebff",
        "v12_after": "3554921270318afa51807a5b2769d9f173cabe06ac3332cb4cd17738e3cbebff",
        "v12_touched": "true",
    },
    Path("quickstep/src/com/android/quickstep/MeoMeoRecentsGeometry.kt"): {
        "blob_sha1": None,
        "before": None,
        "after": "8d6759355c818e06ba808d9b032d0a32d7112e9d6c7a0ece3a19c4a88495ce4d",
        "v12_after": "80fb9ec6b4300d3a566cfd5ea318b0a22499f1ea894a2aee5eec021e1e48ad81",
        "v12_touched": "true",
    },
    Path("quickstep/src/com/android/quickstep/task/thumbnail/TaskContentView.kt"): {
        "blob_sha1": "dabb20b92d21ed1dfb5c41e99785544dddc80302",
        "before": "9c9c835d2f5e7f869dbdc85cf5747621e575df6d531bcb887d61e7a8bda465d8",
        "after": "a9c80b62a78edc2f97dd84aebea961f74a8aa81564e8a60059cab7fdf9c4965d",
        "v12_after": "a9c80b62a78edc2f97dd84aebea961f74a8aa81564e8a60059cab7fdf9c4965d",
        "v12_touched": "true",
    },
    Path("quickstep/src/com/android/quickstep/task/thumbnail/TaskThumbnailView.kt"): {
        "blob_sha1": "b6928ae67b1d48ebb9df88a9d4b13ddfae56d7ea",
        "before": "3cda99dccfd26828e32461a726fd5cd72aae09fc6fc0ecb799b3c2d9461f8ba4",
        "after": "37cf75bc3d470de3f0a66690fa529621724496aa61b4e9971ff7a7643341eb12",
        "v12_after": "37cf75bc3d470de3f0a66690fa529621724496aa61b4e9971ff7a7643341eb12",
        "v12_touched": "true",
    },
    Path("quickstep/src/com/android/quickstep/views/TaskMenuView.kt"): {
        "blob_sha1": "da61ab1739a751dc9aee525c206a05a7ec7fad8d",
        "before": "6a9bf7112ca58d0de2d80d6a4dbfb9ebaf4174bd4753a2dddab1e405526ae384",
        "after": "198d6ed812aeebbcd77fc6b14ca3017e61a0bce98e3010980f023f2feaee536c",
        "v12_after": "198d6ed812aeebbcd77fc6b14ca3017e61a0bce98e3010980f023f2feaee536c",
        "v12_touched": "true",
    },
    Path("quickstep/src/com/android/quickstep/views/TaskThumbnailViewDeprecated.java"): {
        "blob_sha1": "a39100ebc2af1fe135a46fc1b15fba207e447eee",
        "before": "2f9ed587bab426395830ad11882b96816608bbc379ccfadfb18ebe50e0ad40a7",
        "after": "0a4b2d35639ef7da27ba07d22cf9440992b9d6f459ea78c72e44e6273bfa96db",
        "v12_after": "0a4b2d35639ef7da27ba07d22cf9440992b9d6f459ea78c72e44e6273bfa96db",
        "v12_touched": "true",
    },
    Path("quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"): {
        "blob_sha1": None,
        "before": None,
        "after": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
        "v12_after": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
        "v12_touched": "true",
    },
    Path("quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"): {
        "blob_sha1": None,
        "before": None,
        "after": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
        "v12_after": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
        "v12_touched": "true",
    },
    Path("res/values/styles.xml"): {
        "blob_sha1": "e6eb8313a77153529e61a1d9bc5d71380a0ba276",
        "before": "a8339af720af9e3bf0ec587f209ba25cc2103a5b7f8f40242287905d1702a7a4",
        "after": "69934d90740a1a69e78052833050db5b1d28bc212fcab6bd140312be61b94e62",
        "v12_after": None,
        "v12_touched": "false",
    },
}

# The V12 image is a complete historical postimage, not a collection of
# independently acceptable file states.  In particular, styles.xml was still
# the upstream base in V12 while the other nine files had the old patch.  Keep
# the full tuples explicit so a mixed checkout cannot be mistaken for a
# resumable migration.
BASE_SOURCE_SHA256: dict[Path, str | None] = {
    relative: expected["before"] for relative, expected in SOURCE_FILES.items()
}
V12_LEGACY_POSTIMAGE_SOURCE_SHA256: dict[Path, str | None] = {
    relative: (
        expected["v12_after"]
        if expected.get("v12_touched") == "true"
        else expected["before"]
    )
    for relative, expected in SOURCE_FILES.items()
}
CURRENT_POSTIMAGE_SOURCE_SHA256: dict[Path, str | None] = {
    relative: expected["after"] for relative, expected in SOURCE_FILES.items()
}

SHARED_UI_FILES: dict[Path, str] = {
    Path("GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"):
        "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
    Path("GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"):
        "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
}


class PatchError(RuntimeError):
    """Raised when the pinned Quickstep source contract is not met."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{label} is missing or symlinked: {path}")


def require_directory(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_dir():
        raise PatchError(f"{label} is missing or symlinked: {path}")


def run_git(project: Path, *arguments: str) -> str:
    try:
        result = subprocess.run(
            ["git", "-C", str(project), *arguments],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        output = getattr(error, "stdout", "") or ""
        raise PatchError(
            f"git {' '.join(arguments)} failed for {project}: "
            f"{output.strip() or error}"
        ) from error
    return result.stdout.strip()


def patch_command(
    root: Path,
    patch_path: Path,
    *,
    dry_run: bool,
    reverse: bool = False,
    label: str = "modern Recents patch",
) -> None:
    command = [
        "patch",
        "--batch",
        "--fuzz=0",
        "--no-backup-if-mismatch",
        "-p1",
        "-d",
        str(root),
    ]
    if reverse:
        command.insert(2, "--reverse")
    else:
        command.insert(2, "--forward")
    if dry_run:
        command.append("--dry-run")
    try:
        result = subprocess.run(
            command,
            input=patch_path.read_bytes(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
    except OSError as error:
        raise PatchError(f"could not execute patch: {error}") from error
    if result.returncode:
        output = result.stdout.decode("utf-8", "replace").strip()
        phase = "dry-run" if dry_run else "application"
        raise PatchError(f"{label} {phase} failed: {output[-4000:]}")


def state_for(path: Path, expected: Mapping[str, str | None]) -> str:
    before = expected["before"]
    after = expected["after"]
    v12_after = expected.get("v12_after")
    if before is None:
        if path.is_symlink():
            raise PatchError(f"new Quickstep source is symlinked: {path}")
        if not path.exists():
            return "base"
        require_regular(path, "new Quickstep source")
        actual = sha256_bytes(path.read_bytes())
        if actual == after:
            return "patched"
        if v12_after is not None and actual == v12_after:
            return "v12_postimage"
        raise PatchError(f"new Quickstep source has an unknown hash: {path} ({actual})")
    require_regular(path, "Quickstep source")
    actual = sha256_bytes(path.read_bytes())
    if actual == before:
        return "base"
    if actual == after:
        return "patched"
    if v12_after is not None and actual == v12_after:
        return "v12_postimage"
    raise PatchError(f"Quickstep source has an unknown hash: {path} ({actual})")


def verify_shared_source(product_root: Path) -> None:
    for relative, expected in SHARED_UI_FILES.items():
        path = product_root / relative
        require_regular(path, "shared MeoMeoUI source")
        actual = sha256_bytes(path.read_bytes())
        if actual != expected:
            raise PatchError(
                f"shared MeoMeoUI source drifted: {relative}: {actual}; expected {expected}"
            )


def resolve_patch_path(aosp_root: Path, supplied: Path | None) -> Path:
    candidates: list[Path] = []
    if supplied is not None:
        candidates.append(supplied.expanduser().resolve())
    candidates.extend(
        [
            aosp_root / PATCH_RELATIVE,
            Path(__file__).resolve().parents[2] / PATCH_RELATIVE,
        ]
    )
    for candidate in candidates:
        if candidate.exists() and not candidate.is_symlink():
            require_regular(candidate, "modern Recents source patch")
            return candidate
    raise PatchError("modern Recents source patch was not found")


def resolve_v12_legacy_patch_path(product_root: Path) -> Path:
    path = product_root / V12_LEGACY_PATCH_RELATIVE
    require_regular(path, "V12 modern Recents source patch")
    return path


def matches_exact_source_state(
    launcher_root: Path, expected: Mapping[Path, str | None]
) -> bool:
    """Match a complete named source tuple, including absent generated files."""
    for relative, digest in expected.items():
        path = launcher_root / relative
        if digest is None:
            if path.exists() or path.is_symlink():
                return False
            continue
        if path.is_symlink() or not path.is_file():
            return False
        if sha256_bytes(path.read_bytes()) != digest:
            return False
    return True


def write_report(report_path: Path, record: dict[str, object]) -> None:
    if report_path.is_symlink() or (report_path.exists() and not report_path.is_file()):
        raise PatchError(f"refusing non-regular patch report: {report_path}")
    report_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w",
        encoding="utf-8",
        dir=report_path.parent,
        prefix=f".{report_path.name}.",
        delete=False,
    ) as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, report_path)


def apply_patch(
    aosp_root: Path,
    report_path: Path,
    *,
    dry_run: bool = False,
    supplied_patch_path: Path | None = None,
) -> dict[str, object]:
    root = aosp_root.expanduser()
    if not root.is_absolute() or root == Path("/"):
        raise PatchError("--aosp-root must be a non-root absolute path")
    require_directory(root, "AOSP root")
    launcher_root = root / LAUNCHER_PROJECT
    require_directory(launcher_root, "Launcher3 project")

    top_level = Path(run_git(launcher_root, "rev-parse", "--show-toplevel")).resolve()
    if top_level != launcher_root.resolve():
        raise PatchError(f"Launcher3 git root escaped selected AOSP checkout: {top_level}")
    revision = run_git(launcher_root, "rev-parse", "HEAD")
    if revision != LAUNCHER_PROJECT_REVISION:
        raise PatchError(
            f"Launcher3 revision drifted: observed {revision}, "
            f"expected {LAUNCHER_PROJECT_REVISION} ({AOSP_TAG})"
        )

    product_root = Path(__file__).resolve().parents[2]
    verify_shared_source(product_root)
    patch_path = resolve_patch_path(root, supplied_patch_path)
    observed_patch_sha256 = sha256_bytes(patch_path.read_bytes())
    if observed_patch_sha256 != PATCH_SHA256:
        raise PatchError(
            f"modern Recents source patch hash changed: {observed_patch_sha256}; "
            f"expected {PATCH_SHA256}"
        )

    for relative, expected in SOURCE_FILES.items():
        blob_sha1 = expected["blob_sha1"]
        if blob_sha1 is None:
            continue
        observed_blob = run_git(launcher_root, "rev-parse", f"HEAD:{relative}")
        if observed_blob != blob_sha1:
            raise PatchError(
                f"Quickstep baseline blob drifted for {relative}: "
                f"{observed_blob}; expected {blob_sha1}"
            )

    if matches_exact_source_state(launcher_root, CURRENT_POSTIMAGE_SOURCE_SHA256):
        state = "patched"
    elif matches_exact_source_state(launcher_root, V12_LEGACY_POSTIMAGE_SOURCE_SHA256):
        state = "v12_postimage"
    elif matches_exact_source_state(launcher_root, BASE_SOURCE_SHA256):
        state = "base"
    else:
        states = {
            relative: state_for(launcher_root / relative, expected)
            for relative, expected in SOURCE_FILES.items()
        }
        raise PatchError(f"modern Recents patch found an unknown or mixed source state: {states}")
    states = {
        relative: {
            "base": "base",
            "v12_postimage": "v12_postimage",
            "patched": "patched",
        }[state]
        for relative in SOURCE_FILES
    }
    if state == "base":
        patch_command(root, patch_path, dry_run=True)
        if dry_run:
            record = make_record("dry_run", revision, observed_patch_sha256, states)
            if report_path is not None:
                write_report(report_path, record)
            return record
        patch_command(root, patch_path, dry_run=False)
    elif state == "v12_postimage":
        legacy_path = resolve_v12_legacy_patch_path(product_root)
        observed_legacy_sha256 = sha256_bytes(legacy_path.read_bytes())
        if observed_legacy_sha256 != V12_LEGACY_PATCH_SHA256:
            raise PatchError(
                f"V12 modern Recents source patch hash changed: {observed_legacy_sha256}; "
                f"expected {V12_LEGACY_PATCH_SHA256}"
            )
        if dry_run:
            patch_command(
                root,
                legacy_path,
                dry_run=True,
                reverse=True,
                label="V12 modern Recents reverse migration",
            )
            record = make_record(
                "migration_required",
                revision,
                observed_patch_sha256,
                states,
                v12_legacy_patch_sha256=observed_legacy_sha256,
            )
            if report_path is not None:
                write_report(report_path, record)
            return record
        patch_command(
            root,
            legacy_path,
            dry_run=False,
            reverse=True,
            label="V12 modern Recents reverse migration",
        )
        if not matches_exact_source_state(launcher_root, BASE_SOURCE_SHA256):
            raise PatchError("V12 modern Recents reverse migration did not restore the exact base tuple")
        patch_command(root, patch_path, dry_run=True)
        patch_command(root, patch_path, dry_run=False)
    elif dry_run:
        record = make_record("already_applied", revision, observed_patch_sha256, states)
        if report_path is not None:
            write_report(report_path, record)
        return record

    for relative, expected in SOURCE_FILES.items():
        path = launcher_root / relative
        require_regular(path, "patched Quickstep source")
        actual = sha256_bytes(path.read_bytes())
        if actual != expected["after"]:
            raise PatchError(
                f"patched Quickstep source hash mismatch for {relative}: "
                f"{actual}; expected {expected['after']}"
            )

    final_states = {
        relative: state_for(launcher_root / relative, expected)
        for relative, expected in SOURCE_FILES.items()
    }
    if set(final_states.values()) != {"patched"}:
        raise PatchError(f"patched Quickstep source state is incomplete: {final_states}")
    record = make_record(
        "already_applied" if state == "patched" else ("migrated_from_v12" if state == "v12_postimage" else "applied"),
        revision,
        observed_patch_sha256,
        final_states,
        v12_legacy_patch_sha256=(observed_legacy_sha256 if state == "v12_postimage" else None),
    )
    if report_path is not None:
        write_report(report_path, record)
    return record


def make_record(
    status: str,
    revision: str,
    patch_sha256: str,
    states: Mapping[Path, str],
    v12_legacy_patch_sha256: str | None = None,
) -> dict[str, object]:
    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(LAUNCHER_PROJECT),
        "source_project_revision": revision,
        "source_project_tag_object": LAUNCHER_PROJECT_TAG_OBJECT,
        "patch": {"path": str(PATCH_RELATIVE), "sha256": patch_sha256},
        "shared_ui_sources": [
            {"path": str(relative), "sha256": expected}
            for relative, expected in SHARED_UI_FILES.items()
        ],
        "scope": {
            "actual_quickstep_task_cards": True,
            "actual_snapshot_thumbnails": True,
            "actual_task_action_popup": True,
            "task_stack_snapshot_binding_launch_dismiss_switch_preserved": True,
            "continuous_corner_smoothing": 0.60,
            "compact_max_width_dp": 225,
            "compact_font_scale_threshold": 1.5,
            "font_scale_mutated_or_clamped": False,
            "platform_touch_target_shrunk": False,
            "activity_root_clipped": False,
            "software_rendering_requested": False,
            "fallback_recents_opaque_material_surface": True,
            "fallback_recents_dynamic_light_dark_surface": True,
            "fallback_recents_home_state_unchanged": True,
            "fallback_recents_empty_state_semantics_preserved": True,
            "non_finite_corner_radius_sanitized": True,
        },
        "source_files": [
            {
                "path": str(LAUNCHER_PROJECT / relative),
                "status": states[relative],
                "blob_sha1": expected["blob_sha1"],
                "before_sha256": expected["before"],
                "after_sha256": expected["after"],
                "v12_after_sha256": expected.get("v12_after"),
            }
            for relative, expected in SOURCE_FILES.items()
        ],
        "runtime_verified": False,
    }
    if v12_legacy_patch_sha256 is not None:
        record["v12_legacy_patch"] = {
            "path": str(V12_LEGACY_PATCH_RELATIVE),
            "sha256": v12_legacy_patch_sha256,
            "reverse_applied_before_current_patch": True,
        }
    return record


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--patch", type=Path)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    try:
        record = apply_patch(
            args.aosp_root.resolve(),
            args.report,
            dry_run=args.dry_run,
            supplied_patch_path=args.patch,
        )
    except (PatchError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"quickstep-modern-recents: error: {error}") from error
    print(json.dumps(record, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
