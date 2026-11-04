#!/usr/bin/env python3
"""Apply the bounded Android 16 continuous-corner SystemUI patch.

This helper owns only the notification, Quick Settings, volume-panel, and
media-output consumers listed in the accompanying provenance file.  It stages
the frozen MeoMeoUI geometry into SystemUI and rejects an unknown or mixed
source tree before patching.  It does not round an activity root, alter input
targets, or claim that an image or booted surface has been validated.

For a repeat build, ``--restore-composed-preimage`` reverses only the exact
continuous-corners postimage before the reviewed upstream helpers run again.
It also recognizes the untouched r4 preimage, one named legacy composed
preimage left by the predecessor corner stage, the complete V1 and V12
continuous postimages, and the complete successor left by the bounded footer
width stage.  Each successor is migrated by reversing its separately pinned
patch with zero fuzz before the current patch is replayed.  An unknown or
mixed tree is still rejected.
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
PATCH_SHA256 = "545740e56dee8f97fc6af07a5ee508127184d39df608925617e962327ec078d2"
LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v1.patch"
)
LEGACY_PATCH_SHA256 = (
    "5009157ad157694b8ae717e852701c059937b31d0e5f9e898fe49f0cec53fc7f"
)
V12_LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v12.patch"
)
V12_LEGACY_PATCH_SHA256 = (
    "5020314cd4fff6e83e153ecc83b78215abfce302278f3248bd30384430f7eebd"
)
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
        "after": "1e88f736c9475db845d135765970a297192d9e552d402fce53bab8ecda3364f5",
    },
    Path("packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt"): {
        # The compact-QS stage runs before this stage.  Its heightIn modifier
        # is part of this exact composed preimage; the corner hunk preserves
        # that adaptive height policy while adding the shared shape.
        "before": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
        "after": "e829368f490dfc1adaa5271f90b5cbaf1274b0b5b6c9f5bbcd806d50946a4c8d",
    },
    Path("packages/SystemUI/src/com/android/systemui/statusbar/notification/row/ExpandableOutlineView.java"): {
        "before": "3e555626e4d053495bbcfd7e1314899ad54052785551da3d8b6276e5b584dbe5",
        "after": "b08a9e3d955107b88c978e817ab5af98abbda2a8d6eb37cf81480f4a153ec8c2",
    },
    Path("packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationBackgroundView.java"): {
        "before": "d90b726bae84b73fb9f11cce7abc736d7c8ef321439d8b8d755cefc916b4cc4b",
        "after": "f1117417a4fa4f848edfd06a4e6cb834e428c50f7573c50ad87b63faf9bde360",
    },
    Path("packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/NotificationStackScrollLayout.java"): {
        "before": "2d639edb9b8639238c27da11e204647329b8d89df0f00c2d9b81fdc020812cda",
        "after": "b1e324b417f9a7caf35c3d02f225cb1713d84324553bf549e0d910d6a88125f8",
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

# The bounded footer-width correction is applied after continuous-corners. A
# repeat build therefore needs two additional complete states: the footer
# successor of the continuous postimage and the same successor after the
# continuous patch is reversed.  The maps inherit every other file from the
# named current state and override only FooterActions.kt with its exact
# successor hash; no per-file or wildcard fallback is permitted.
FOOTER_SOURCE_RELATIVE = Path(
    "packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/"
    "FooterActions.kt"
)
FOOTER_SUCCESSOR_POSTIMAGE_STATE = "footer_successor_postimage_v1"
FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE = "footer_successor_composed_preimage_v1"
FOOTER_SUCCESSOR_POSTIMAGE_SHA256 = (
    "9791c80d2e745a630e3a3429d0beb332987d977a8608e400df92353a9dcbe2e5"
)
FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SHA256 = (
    "0b9f9a64891d926a4ef593556a6838449e937c231c71db00992e9fb58488b802"
)

# The continuous-corner stage is applied after the reviewed volume-panel and
# compact-notification stages.  A repeat build may therefore encounter either
# an untouched r4 tree or the exact legacy composition left by the previous
# corner helper before those earlier helpers run again.  Each accepted restore
# state is a complete hash map.  There is no per-file fallback: a source tree
# with any other combination is unknown and rejected.
COMPOSED_PREIMAGE_SOURCE_SHA256 = {
    relative: expected["before"] for relative, expected in SOURCE_FILES.items()
}

FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256 = dict(
    COMPOSED_PREIMAGE_SOURCE_SHA256
)
FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256[FOOTER_SOURCE_RELATIVE] = (
    FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SHA256
)

UPSTREAM_BASE_SOURCE_SHA256 = dict(COMPOSED_PREIMAGE_SOURCE_SHA256)
UPSTREAM_BASE_SOURCE_SHA256.update({
    Path(
        "packages/SystemUI/compose/features/src/com/android/systemui/volume/"
        "panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
    ): "ada1a9f3d09cecaf9334e39f70075fcba3cec184e9beccba058e03260e05cc8d",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
        "NotificationStackScrollLayout.java"
    ): "a214a9c99ddcaf19d89933b145225cc57f843eeed4139455563eee6f25268970",
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/"
        "Tile.kt"
    ): "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
})

LEGACY_COMPOSED_PREIMAGE_STATE = "legacy_composed_preimage_v1"
LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256 = dict(COMPOSED_PREIMAGE_SOURCE_SHA256)
LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256.update({
    Path(
        "packages/SystemUI/compose/features/src/com/android/systemui/volume/"
        "panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
    ): "d7d1717940b5e11265458187bc7aa904483f71bfc996fa745906f3f692a1bd51",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
        "NotificationStackScrollLayout.java"
    ): "2d639edb9b8639238c27da11e204647329b8d89df0f00c2d9b81fdc020812cda",
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/"
        "Tile.kt"
    ): "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
})

# A build interrupted after the upstream helpers but before compact-QS leaves
# the footer successor intact and Tile.kt at pristine r4. Accept only this
# complete observed tuple as a no-op; the normal QS stage must still run.
INTERRUPTED_PRECOMPACT_QS_STATE = "footer_successor_precompact_qs_v1"
INTERRUPTED_PRECOMPACT_QS_SOURCE_SHA256 = dict(LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256)
INTERRUPTED_PRECOMPACT_QS_SOURCE_SHA256[FOOTER_SOURCE_RELATIVE] = (
    FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SHA256
)

# V1 used the same ten corner consumers and staged geometry as the current
# patch, but its NotificationBackgroundView postimage predates the animation
# boundary sanitizer.  This is a complete, pinned 11-file state.  Keeping the
# old patch as a reviewed artifact makes the migration auditable and lets the
# helper reverse the exact old postimage without weakening the all-files gate.
LEGACY_CONTINUOUS_POSTIMAGE_STATE = "legacy_continuous_postimage_v1"
LEGACY_CONTINUOUS_POSTIMAGE_SOURCE_SHA256 = {
    relative: expected["after"] for relative, expected in SOURCE_FILES.items()
}
# The V1 patch predates the animated-radii boundary guards.  Keep its exact
# postimage tuple pinned separately so migration never treats the current
# sanitized postimage as an already-applied legacy tree.
LEGACY_CONTINUOUS_POSTIMAGE_SOURCE_SHA256.update({
    Path(
        "packages/SystemUI/src/com/android/systemui/meomeo/ui/"
        "MeoMeoContinuousCornerShape.kt"
    ): "dacd9040b751e05fb4c71cda900a605189766e531165d703e56d7e72c6b04797",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
        "ExpandableOutlineView.java"
    ): "9b3ae0da937113e904137aeabc79372ead3377d8f89c2cc6b4de39b90362b003",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
        "NotificationStackScrollLayout.java"
    ): "27165a841ec4138f7a9bb0fe2f6e1fda79329f4303f744375c81716d299eeb9b",
})
LEGACY_CONTINUOUS_POSTIMAGE_SOURCE_SHA256[
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
        "NotificationBackgroundView.java"
    )
] = "bdb312a2003d908081356f7bd25e821a93af9f2d668ec62832b4b3e312a0ec82"

# V12 is the frozen Azure migration source state.  It intentionally has its
# own complete tuple even where most files match V1: the NotificationBackground
# postimage differs, so a per-file fallback could silently migrate the wrong
# historical patch.  Keep the exact 11-file state named and independently
# reviewable.
LEGACY_CONTINUOUS_POSTIMAGE_V12_STATE = "legacy_continuous_postimage_v12"
LEGACY_CONTINUOUS_POSTIMAGE_V12_SOURCE_SHA256 = {
    relative: expected["after"] for relative, expected in SOURCE_FILES.items()
}
LEGACY_CONTINUOUS_POSTIMAGE_V12_SOURCE_SHA256.update({
    Path(
        "packages/SystemUI/src/com/android/systemui/meomeo/ui/"
        "MeoMeoContinuousCornerShape.kt"
    ): "dacd9040b751e05fb4c71cda900a605189766e531165d703e56d7e72c6b04797",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
        "ExpandableOutlineView.java"
    ): "9b3ae0da937113e904137aeabc79372ead3377d8f89c2cc6b4de39b90362b003",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/row/"
        "NotificationBackgroundView.java"
    ): "107ab7dae1b17cfea33ed0e91156353c78f85e53d09287eac9adbdcffa9dd448",
    Path(
        "packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/"
        "NotificationStackScrollLayout.java"
    ): "27165a841ec4138f7a9bb0fe2f6e1fda79329f4303f744375c81716d299eeb9b",
})

FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256 = {
    relative: expected["after"] for relative, expected in SOURCE_FILES.items()
}
FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256[FOOTER_SOURCE_RELATIVE] = (
    FOOTER_SUCCESSOR_POSTIMAGE_SHA256
)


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
    supplied_legacy_patch_path: Path | None = None,
) -> dict[str, object]:
    """Reverse only an exact continuous-corners postimage.

    The build pipeline runs volume and compact-notification helpers before the
    continuous-corners helper.  A previous build can leave the latter's
    postimage in the checkout, so those earlier helpers would otherwise see an
    unknown source hash on restart.  This operation restores exactly the
    reviewed composed preimage with a zero-fuzz reverse patch.  It accepts the
    clean r4 baseline and the named legacy composed preimage as known no-op
    states so the build can call it before the upstream helpers on both fresh
    and repeated checkouts.  A complete V1 or V12 continuous-corners
    postimage is migrated by reversing its separately pinned patch; no
    per-file fallback is allowed.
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

    composed_preimages = {
        relative: expected["before"] for relative, expected in SOURCE_FILES.items()
    }
    postimages = {
        relative: expected["after"] for relative, expected in SOURCE_FILES.items()
    }
    legacy_postimages = {
        LEGACY_CONTINUOUS_POSTIMAGE_STATE: LEGACY_CONTINUOUS_POSTIMAGE_SOURCE_SHA256,
        LEGACY_CONTINUOUS_POSTIMAGE_V12_STATE: LEGACY_CONTINUOUS_POSTIMAGE_V12_SOURCE_SHA256,
    }
    # Match one complete named state before deciding whether to mutate.  In
    # particular, do not classify each file independently: the legacy tuple
    # deliberately combines two already-applied upstream files with pristine
    # Tile bytes, and no other partial combination is reviewed.
    if matches_exact_source_state(root, FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256):
        state = FOOTER_SUCCESSOR_POSTIMAGE_STATE
    elif matches_exact_source_state(root, postimages):
        state = "patched"
    else:
        state = next(
            (
                legacy_state
                for legacy_state, legacy_hashes in legacy_postimages.items()
                if matches_exact_source_state(root, legacy_hashes)
            ),
            None,
        )
        if state is None:
            if matches_exact_source_state(root, FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256):
                state = FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE
            elif matches_exact_source_state(root, composed_preimages):
                state = "base"
            elif matches_exact_source_state(root, UPSTREAM_BASE_SOURCE_SHA256):
                state = "upstream_base"
            elif matches_exact_source_state(root, LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256):
                state = LEGACY_COMPOSED_PREIMAGE_STATE
            elif matches_exact_source_state(root, INTERRUPTED_PRECOMPACT_QS_SOURCE_SHA256):
                state = INTERRUPTED_PRECOMPACT_QS_STATE
            else:
                raise PatchError(
                    "continuous-corners restore found an unknown or mixed source state; "
                    "only the exact continuous postimage, footer successor postimage, "
                    "footer successor composed preimage, V1/V12 continuous postimage, "
                    "composed preimage, pristine r4 preimage, or named legacy composed "
                    "preimage, or the exact interrupted pre-compact-QS tuple is accepted"
                )

    migration: dict[str, object] | None = None
    restore_target = composed_preimages
    if state in {"patched", FOOTER_SUCCESSOR_POSTIMAGE_STATE}:
        if state == FOOTER_SUCCESSOR_POSTIMAGE_STATE:
            restore_target = FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256
        apply_patch_command(root, patch, dry_run=dry_run, reverse=True)
        status = "would_restore" if dry_run else "restored"
        if not dry_run and not matches_exact_source_state(root, restore_target):
            raise PatchError(
                "continuous-corners reverse application did not restore the expected composed preimage"
            )
    elif state in legacy_postimages:
        if state == LEGACY_CONTINUOUS_POSTIMAGE_V12_STATE:
            legacy_patch_relative = V12_LEGACY_PATCH_RELATIVE
            legacy_patch_sha256 = V12_LEGACY_PATCH_SHA256
        else:
            legacy_patch_relative = LEGACY_PATCH_RELATIVE
            legacy_patch_sha256 = LEGACY_PATCH_SHA256
        legacy_patch = (
            supplied_legacy_patch_path.expanduser().resolve()
            if supplied_legacy_patch_path is not None
            else Path(__file__).resolve().parent
            / legacy_patch_relative.relative_to("GuestOS/systemui")
        )
        require_regular(legacy_patch, "legacy continuous-corners patch")
        actual_legacy_patch_sha = sha256_bytes(legacy_patch.read_bytes())
        if actual_legacy_patch_sha != legacy_patch_sha256:
            raise PatchError(
                "legacy continuous-corners patch hash mismatch: "
                f"{actual_legacy_patch_sha}"
            )
        apply_patch_command(root, legacy_patch, dry_run=dry_run, reverse=True)
        status = "would_migrate" if dry_run else "migrated"
        if not dry_run and not matches_exact_source_state(root, composed_preimages):
            raise PatchError(
                "legacy continuous-corners reverse application did not restore "
                "the composed preimage"
            )
        migration = {
            "from_state": state,
            "from_patch": {
                "path": str(legacy_patch_relative),
                "sha256": actual_legacy_patch_sha,
                "reverse_fuzz": 0,
            },
            "to_state": "composed_preimage",
            "next_patch": {
                "path": str(PATCH_RELATIVE),
                "sha256": actual_patch_sha,
            },
        }
    elif state in {"base", FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE}:
        status = "already_preimage"
    elif state == "upstream_base":
        status = "not_applied"
    elif state == LEGACY_COMPOSED_PREIMAGE_STATE:
        status = "not_applied"
    elif state == INTERRUPTED_PRECOMPACT_QS_STATE:
        status = "not_applied"
        restore_target = INTERRUPTED_PRECOMPACT_QS_SOURCE_SHA256
    else:
        raise PatchError(f"unsupported continuous-corners restore state: {state}")

    source_state_hashes = {
        "patched": postimages,
        FOOTER_SUCCESSOR_POSTIMAGE_STATE: FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256,
        **legacy_postimages,
        "base": composed_preimages,
        FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE: FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256,
        "upstream_base": UPSTREAM_BASE_SOURCE_SHA256,
        LEGACY_COMPOSED_PREIMAGE_STATE: LEGACY_COMPOSED_PREIMAGE_SOURCE_SHA256,
        INTERRUPTED_PRECOMPACT_QS_STATE: INTERRUPTED_PRECOMPACT_QS_SOURCE_SHA256,
    }
    payload = {
        "schema": REPORT_SCHEMA,
        "operation": "restore_composed_preimage",
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "patch": {"path": str(PATCH_RELATIVE), "sha256": actual_patch_sha},
        "restore": {
            "reverse": state == "patched" or state == FOOTER_SUCCESSOR_POSTIMAGE_STATE or state in legacy_postimages,
            "fuzz": 0,
            "source_state": state,
            "source_state_hashes": [
                {
                    "path": str(SYSTEMUI_PROJECT / relative),
                    "sha256": source_state_hashes[state][relative],
                }
                for relative in SOURCE_FILES
            ],
            "runtime_verified": False,
        },
        "source_files": [
            {
                "path": str(SYSTEMUI_PROJECT / relative),
                "sha256": restore_target[relative],
            }
            for relative, expected in SOURCE_FILES.items()
        ],
        "runtime_verified": False,
    }
    if migration is not None:
        payload["migration"] = migration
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

    if matches_exact_source_state(root, FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_SOURCE_SHA256):
        state = FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE
    else:
        states: dict[Path, str] = {}
        for relative, expected in SOURCE_FILES.items():
            states[relative] = state_for(root / SYSTEMUI_PROJECT / relative, expected)
        distinct_states = set(states.values())
        if len(distinct_states) != 1:
            raise PatchError(f"continuous-corners patch is partially applied: {states}")
        state = next(iter(distinct_states))
    if state in {"base", FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE}:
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
        expected_after = (
            FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256[relative]
            if state == FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE
            else expected["after"]
        )
        if actual != expected_after:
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
                "sha256": (
                    FOOTER_SUCCESSOR_POSTIMAGE_SOURCE_SHA256[relative]
                    if state == FOOTER_SUCCESSOR_COMPOSED_PREIMAGE_STATE
                    else expected["after"]
                ),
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
