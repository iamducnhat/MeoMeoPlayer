#!/usr/bin/env python3
"""Apply the bounded Android 16 continuous-corner SystemUI patch.

This helper owns only the notification, Quick Settings, volume-panel, and
media-output consumers listed in the accompanying provenance file.  It stages
the frozen MeoMeoUI geometry into SystemUI and rejects an unknown or mixed
source tree before patching.  It does not round an activity root, alter input
targets, or claim that an image or booted surface has been validated.

For a repeat build, ``--restore-composed-preimage`` reverses only the exact
continuous-corners postimage before the reviewed upstream helpers run again.
It uses the same pinned patch and zero-fuzz contract; an unknown or mixed tree
is still rejected.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


AOSP_TAG = "android-16.0.0_r4"
SYSTEMUI_PROJECT = Path("frameworks/base")
SYSTEMUI_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch"
)
PATCH_SHA256 = "58fc63582823638270916f88d717b7afb725ab6cc6e93f3d931e40ee81d8ecdb"
REPORT_SCHEMA = "meomeoplayer.android16-systemui-continuous-corners-patch.v1"
PROVENANCE_RELATIVE = Path(
    "GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json"
)

SOURCE_FILES = {
    Path("packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt"): {
        "before": "3e8c54b08778f6e12524f74fa27575a7b625f7e5dfa34f330b456fce46a17bae",
        "after": "eb1143e135a7e28572192249dc06ee7b0c7f03a49bfe6c544e2767a212ac68b7",
    },
    Path("packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/button/ui/composable/BottomComponentButtonSurface.kt"): {
        "before": "c554912c803afeeb898831191c453ef27c7333f77fb424ab25a857e90f0c7c16",
        "after": "65c2244a095f50aa8ab619a56a4a0e626458d2d5390f99d12b2cc089f7639df1",
    },
    Path("packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/button/ui/composable/ButtonComponent.kt"): {
        "before": "f16252b6a36c58b50eb6a726344a2daff579f1f0ec3384cf5be56365040044fc",
        "after": "e64e0627c02b41515ee8b3a7a1df38d1debd979de35cd4e2e0a7afe195f67517",
    },
    Path("packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"): {
        "before": "d7d1717940b5e11265458187bc7aa904483f71bfc996fa745906f3f692a1bd51",
        "after": "298316b6f722a02468619f38849bc50498f1af2d7ba9ad4ebb7cda84a0a6e9ea",
    },
    Path("packages/SystemUI/src/com/android/systemui/meomeo/ui/MeoMeoContinuousCornerShape.kt"): {
        "before": None,
        "after": "dacd9040b751e05fb4c71cda900a605189766e531165d703e56d7e72c6b04797",
    },
    Path("packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt"): {
        "before": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after": "d98ba2d0bf7e0810dfbba60275757f7fb2e0449f421236c90e7d8780861fa1b8",
    },
    Path("packages/SystemUI/src/com/android/systemui/statusbar/notification/row/ExpandableOutlineView.java"): {
        "before": "3e555626e4d053495bbcfd7e1314899ad54052785551da3d8b6276e5b584dbe5",
        "after": "9b3ae0da937113e904137aeabc79372ead3377d8f89c2cc6b4de39b90362b003",
    },
    Path("packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationBackgroundView.java"): {
        "before": "d90b726bae84b73fb9f11cce7abc736d7c8ef321439d8b8d755cefc916b4cc4b",
        "after": "bdb312a2003d908081356f7bd25e821a93af9f2d668ec62832b4b3e312a0ec82",
    },
    Path("packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/NotificationStackScrollLayout.java"): {
        "before": "2d639edb9b8639238c27da11e204647329b8d89df0f00c2d9b81fdc020812cda",
        "after": "27165a841ec4138f7a9bb0fe2f6e1fda79329f4303f744375c81716d299eeb9b",
    },
    Path("packages/SystemUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java"): {
        "before": None,
        "after": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
    },
    Path("packages/SystemUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java"): {
        "before": None,
        "after": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
    },
}

# The continuous-corner stage is applied after the reviewed volume-panel and
# compact-notification stages.  A repeat build may therefore encounter the
# exact continuous postimage before those earlier helpers run again.  These
# two upstream r4 hashes are accepted only by the restore preflight; the
# normal apply path remains bound to SOURCE_FILES' composed preimages.
UPSTREAM_BASE_SOURCE_SHA256 = {
    Path(
        "packages/SystemUI/compose/features/src/com/android/systemui/volume/"
        "panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
    ): "ada1a9f3d09cecaf9334e39f70075fcba3cec184e9beccba058e03260e05cc8d",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
        "NotificationStackScrollLayout.java"
    ): "a214a9c99ddcaf19d89933b145225cc57f843eeed4139455563eee6f25268970",
}


class PatchError(RuntimeError):
    """Raised when the pinned SystemUI source contract is not met."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{label} is missing or symlinked: {path}")


def require_directory(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_dir():
        raise PatchError(f"{label} is missing or symlinked: {path}")


def run_git(project: Path, *args: str) -> str:
    try:
        result = subprocess.run(
            ["git", "-C", str(project), *args],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        output = getattr(error, "stdout", "") or ""
        raise PatchError(f"git {' '.join(args)} failed: {output.strip() or error}") from error
    return result.stdout.strip()


def apply_patch_command(
    root: Path,
    patch: Path,
    *,
    dry_run: bool,
    reverse: bool = False,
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
    command.append("--reverse" if reverse else "--forward")
    if dry_run:
        command.append("--dry-run")
    result = subprocess.run(
        command,
        input=patch.read_bytes(),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )
    if result.returncode:
        output = result.stdout.decode("utf-8", "replace").strip()
        phase = "dry-run" if dry_run else "application"
        if reverse:
            phase = f"reverse {phase}"
        raise PatchError(f"continuous-corners patch {phase} failed: {output[-4000:]}")


def state_for(path: Path, expected: dict[str, str | None]) -> str:
    before = expected["before"]
    after = expected["after"]
    if before is None:
        if path.is_symlink():
            raise PatchError(f"new SystemUI source is symlinked: {path}")
        if not path.exists():
            return "base"
        require_regular(path, "continuous-corners new source")
        actual = sha256_bytes(path.read_bytes())
        if actual == after:
            return "patched"
        raise PatchError(f"new SystemUI source has an unknown hash: {path} ({actual})")
    require_regular(path, "continuous-corners source")
    actual = sha256_bytes(path.read_bytes())
    if actual == before:
        return "base"
    if actual == after:
        return "patched"
    raise PatchError(f"SystemUI source has an unknown hash: {path} ({actual})")


def matches_exact_source_state(
    root: Path,
    expected_hashes: dict[Path, str | None],
) -> bool:
    """Return whether every guarded source is exactly at one named state."""
    for relative, expected in expected_hashes.items():
        path = root / SYSTEMUI_PROJECT / relative
        if expected is None:
            if path.is_symlink() or path.exists():
                return False
            continue
        if path.is_symlink() or not path.is_file():
            return False
        if sha256_bytes(path.read_bytes()) != expected:
            return False
    return True


def restore_composed_preimage(
    aosp_root: Path,
    *,
    report: Path | None,
    dry_run: bool,
    supplied_patch_path: Path | None = None,
) -> dict[str, object]:
    """Reverse only an exact continuous-corners postimage.

    The build pipeline runs volume and compact-notification helpers before the
    continuous-corners helper.  A previous build can leave the latter's
    postimage in the checkout, so those earlier helpers would otherwise see an
    unknown source hash on restart.  This operation restores exactly the
    reviewed composed preimage with a zero-fuzz reverse patch.  It accepts the
    clean r4 baseline as a known no-op so the build can call it before the
    upstream helpers on both fresh and repeated checkouts.
    """
    root = aosp_root.expanduser()
    if not root.is_absolute() or root == Path("/"):
        raise PatchError("--aosp-root must be a non-root absolute path")
    require_directory(root, "AOSP root")
    project = root / SYSTEMUI_PROJECT
    require_directory(project, "frameworks/base project")
    top_level = Path(run_git(project, "rev-parse", "--show-toplevel")).resolve()
    if top_level != project.resolve():
        raise PatchError(f"frameworks/base git root escaped selected checkout: {top_level}")
    revision = run_git(project, "rev-parse", "HEAD")
    if revision != SYSTEMUI_PROJECT_REVISION:
        raise PatchError(
            f"frameworks/base revision mismatch: got {revision}, expected {SYSTEMUI_PROJECT_REVISION}"
        )

    patch = (
        supplied_patch_path.expanduser().resolve()
        if supplied_patch_path is not None
        else Path(__file__).resolve().parent
        / PATCH_RELATIVE.relative_to("GuestOS/systemui")
    )
    require_regular(patch, "continuous-corners patch")
    actual_patch_sha = sha256_bytes(patch.read_bytes())
    if actual_patch_sha != PATCH_SHA256:
        raise PatchError(f"continuous-corners patch hash mismatch: {actual_patch_sha}")

    upstream_hashes = {
        relative: UPSTREAM_BASE_SOURCE_SHA256.get(relative, expected["before"])
        for relative, expected in SOURCE_FILES.items()
    }
    states: dict[Path, str] = {}
    unknown_state: PatchError | None = None
    for relative, expected in SOURCE_FILES.items():
        try:
            states[relative] = state_for(root / SYSTEMUI_PROJECT / relative, expected)
        except PatchError as error:
            unknown_state = error
            break

    if unknown_state is not None:
        if not matches_exact_source_state(root, upstream_hashes):
            raise unknown_state
        state = "upstream_base"
    else:
        distinct_states = set(states.values())
        if len(distinct_states) != 1:
            raise PatchError(f"continuous-corners restore found a mixed state: {states}")
        state = next(iter(distinct_states))

    composed_preimages = {
        relative: expected["before"] for relative, expected in SOURCE_FILES.items()
    }
    if state == "patched":
        apply_patch_command(root, patch, dry_run=dry_run, reverse=True)
        status = "would_restore" if dry_run else "restored"
        if not dry_run and not matches_exact_source_state(root, composed_preimages):
            raise PatchError(
                "continuous-corners reverse application did not restore the composed preimage"
            )
    elif state == "base":
        status = "already_preimage"
    elif state == "upstream_base":
        status = "not_applied"
    else:
        raise PatchError(f"unsupported continuous-corners restore state: {state}")

    payload = {
        "schema": REPORT_SCHEMA,
        "operation": "restore_composed_preimage",
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "patch": {"path": str(PATCH_RELATIVE), "sha256": actual_patch_sha},
        "restore": {
            "reverse": state == "patched",
            "fuzz": 0,
            "source_state": state,
            "runtime_verified": False,
        },
        "source_files": [
            {
                "path": str(SYSTEMUI_PROJECT / relative),
                "sha256": expected["before"],
            }
            for relative, expected in SOURCE_FILES.items()
        ],
        "runtime_verified": False,
    }
    if report is not None:
        write_report(report, payload)
    return payload


def write_report(path: Path, payload: dict[str, object]) -> None:
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise PatchError(f"refusing non-regular continuous-corners report: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=path.parent, prefix=f".{path.name}.", delete=False
    ) as stream:
        json.dump(payload, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def patch_tree(
    aosp_root: Path,
    *,
    report: Path | None,
    dry_run: bool,
    supplied_patch_path: Path | None = None,
) -> dict[str, object]:
    root = aosp_root.expanduser()
    if not root.is_absolute() or root == Path("/"):
        raise PatchError("--aosp-root must be a non-root absolute path")
    require_directory(root, "AOSP root")
    project = root / SYSTEMUI_PROJECT
    require_directory(project, "frameworks/base project")
    top_level = Path(run_git(project, "rev-parse", "--show-toplevel")).resolve()
    if top_level != project.resolve():
        raise PatchError(f"frameworks/base git root escaped selected checkout: {top_level}")
    revision = run_git(project, "rev-parse", "HEAD")
    if revision != SYSTEMUI_PROJECT_REVISION:
        raise PatchError(
            f"frameworks/base revision mismatch: got {revision}, expected {SYSTEMUI_PROJECT_REVISION}"
        )

    patch = (
        supplied_patch_path.expanduser().resolve()
        if supplied_patch_path is not None
        else Path(__file__).resolve().parent
        / PATCH_RELATIVE.relative_to("GuestOS/systemui")
    )
    require_regular(patch, "continuous-corners patch")
    actual_patch_sha = sha256_bytes(patch.read_bytes())
    if actual_patch_sha != PATCH_SHA256:
        raise PatchError(f"continuous-corners patch hash mismatch: {actual_patch_sha}")

    states: dict[Path, str] = {}
    for relative, expected in SOURCE_FILES.items():
        states[relative] = state_for(root / SYSTEMUI_PROJECT / relative, expected)
    distinct_states = set(states.values())
    if len(distinct_states) != 1:
        raise PatchError(f"continuous-corners patch is partially applied: {states}")
    state = next(iter(distinct_states))
    if state == "base":
        apply_patch_command(root, patch, dry_run=True)
        if dry_run:
            return {
                "schema": REPORT_SCHEMA,
                "status": "dry_run",
                "aosp_tag": AOSP_TAG,
                "source_project_revision": revision,
                "patch_sha256": actual_patch_sha,
                "source_files": [str(SYSTEMUI_PROJECT / path) for path in SOURCE_FILES],
                "runtime_verified": False,
            }
        apply_patch_command(root, patch, dry_run=False)
    elif dry_run:
        return {
            "schema": REPORT_SCHEMA,
            "status": "already_applied",
            "aosp_tag": AOSP_TAG,
            "source_project_revision": revision,
            "patch_sha256": actual_patch_sha,
            "source_files": [str(SYSTEMUI_PROJECT / path) for path in SOURCE_FILES],
            "runtime_verified": False,
        }

    for relative, expected in SOURCE_FILES.items():
        path = root / SYSTEMUI_PROJECT / relative
        require_regular(path, "patched continuous-corners source")
        actual = sha256_bytes(path.read_bytes())
        if actual != expected["after"]:
            raise PatchError(f"patched source hash mismatch for {relative}: {actual}")

    payload = {
        "schema": REPORT_SCHEMA,
        "status": "already_applied" if state == "patched" else "applied",
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "patch": {"path": str(PATCH_RELATIVE), "sha256": actual_patch_sha},
        "provenance_path": str(PROVENANCE_RELATIVE),
        "scope": {
            "notification_rows_and_stack_clip": True,
            "quick_settings_tiles_and_footer": True,
            "volume_panel_and_media_output": True,
            "full_activity_root_clip": False,
            "input_or_accessibility_bounds_changed": False,
            "font_scale_clamped": False,
        },
        "source_files": [
            {
                "path": str(SYSTEMUI_PROJECT / relative),
                "sha256": expected["after"],
            }
            for relative, expected in SOURCE_FILES.items()
        ],
        "runtime_verified": False,
    }
    if report is not None:
        write_report(report, payload)
    return payload


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", type=Path, required=True)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument(
        "--restore-composed-preimage",
        action="store_true",
        help="reverse an exact continuous-corners postimage before upstream helpers run",
    )
    args = parser.parse_args()
    try:
        if args.restore_composed_preimage:
            result = restore_composed_preimage(
                args.aosp_root,
                report=args.report,
                dry_run=args.dry_run,
            )
        else:
            result = patch_tree(args.aosp_root, report=args.report, dry_run=args.dry_run)
    except (PatchError, OSError, subprocess.SubprocessError) as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
