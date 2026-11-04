#!/usr/bin/env python3
"""Apply the bounded landscape tablet Recents group-balance source patch.

The patch is deliberately separate from the existing task-card/corner patch.  It
changes the AOSP ``RecentsView`` grid translation path and the small visual
translation seams in ``TaskView`` and ``ClearAllButton``. The helper accepts the
exact reviewed r4 source preimages and postimages, applies a zero-fuzz patch, and
writes a source receipt. It does not build, boot, install, or claim runtime
validation.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
from pathlib import Path
import subprocess
from typing import Iterable, Sequence


AOSP_TAG = "android-16.0.0_r4"
SOURCE_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
)
SOURCE_PREIMAGE_SHA256 = (
    "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07"
)
SOURCE_POSTIMAGE_SHA256 = (
    "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196"
)
TASK_VIEW_SOURCE_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt"
)
TASK_VIEW_SOURCE_PREIMAGE_SHA256 = (
    "015848a01f86a2bcf1279bf0252e870a1f5053a77ae3a5a70fad320015286677"
)
TASK_VIEW_SOURCE_POSTIMAGE_SHA256 = (
    "7d3ffb99905ecb21bdb7eb54b3465033f92096f2b13e3c48174b0ead459de91e"
)
CLEAR_ALL_SOURCE_RELATIVE = Path(
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
)
CLEAR_ALL_SOURCE_PREIMAGE_SHA256 = (
    "cd26c97652b4bcf5cb75afcbf1eb5846c1e9838f4bff1de60741f039c4338e7a"
)
CLEAR_ALL_SOURCE_POSTIMAGE_SHA256 = (
    "56414bd06ee7fe5d0eff232c8a40d76afcbd012babb0b9b3af67a8569790ff3e"
)
PATCH_RELATIVE = Path("GuestOS/navigation/quickstep-landscape-recents-balance.patch")
PATCH_SHA256 = (
    "5841f7fbabacc896d2a6694ed61db787a43c578c6639f7af8d4f1138ceeb7791"
)
LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/navigation/quickstep-landscape-recents-balance-v2.patch"
)
LEGACY_PATCH_SHA256 = (
    "1a5c60a27e828223dcedf906a66af76bde018fab2e5ac2c23ba6b561837c45f8"
)
LEGACY_REPORT_SCHEMA = "meomeoplayer.quickstep-landscape-recents-balance.v2"
LEGACY_SOURCE_POSTIMAGE_SHA256 = (
    "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90"
)
LEGACY_TASK_VIEW_SOURCE_POSTIMAGE_SHA256 = (
    "7d3ffb99905ecb21bdb7eb54b3465033f92096f2b13e3c48174b0ead459de91e"
)
LEGACY_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256 = (
    "56414bd06ee7fe5d0eff232c8a40d76afcbd012babb0b9b3af67a8569790ff3e"
)
REPORT_NAME = ".meomeoplayer-quickstep-landscape-recents-balance.json"
REPORT_SCHEMA = "meomeoplayer.quickstep-landscape-recents-balance.v3"
REENTRY_REPORT_NAME = ".meomeoplayer-quickstep-landscape-recents-balance-modern-prep.json"
REENTRY_REPORT_SCHEMA = "meomeoplayer.quickstep-landscape-recents-balance-modern-prep.v1"
BALANCE_POLICY = {
    "show_as_grid_required": True,
    "grid_only_required": True,
    "tablet_required": True,
    "landscape_required": True,
    "large_task_disables_balance": True,
    "group_must_fit_grid": True,
    "phone_portrait_density_font_scale_unchanged": True,
    "snapped_and_clear_all_reference_edges_shift_together": True,
}


class PatchError(RuntimeError):
    """Raised when the exact three-file Quickstep source contract is not met."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_file(path: Path) -> str:
    return sha256_bytes(path.read_bytes())


def require_regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{label} is missing or symlinked: {path}")


def validate_patch_shape(patch: bytes) -> None:
    """Reject a patch that silently expands into another Quickstep surface."""

    recents_path = b"packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
    task_view_path = b"packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt"
    clear_all_path = b"packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
    if patch.count(b"--- a/" + recents_path) != 1:
        raise PatchError("landscape balance patch must have one RecentsView preimage")
    if patch.count(b"+++ b/" + recents_path) != 1:
        raise PatchError("landscape balance patch must have one RecentsView postimage")
    if patch.count(b"--- a/" + task_view_path) != 1:
        raise PatchError("landscape balance patch must have one TaskView preimage")
    if patch.count(b"+++ b/" + task_view_path) != 1:
        raise PatchError("landscape balance patch must have one TaskView postimage")
    if patch.count(b"--- a/" + clear_all_path) != 1:
        raise PatchError("landscape balance patch must have one ClearAllButton preimage")
    if patch.count(b"+++ b/" + clear_all_path) != 1:
        raise PatchError("landscape balance patch must have one ClearAllButton postimage")
    headers = {
        line[6:].decode("utf-8")
        for line in patch.splitlines()
        if line.startswith((b"--- a/", b"+++ b/"))
    }
    if headers != {
        recents_path.decode("utf-8"),
        task_view_path.decode("utf-8"),
        clear_all_path.decode("utf-8"),
    }:
        raise PatchError(
            "landscape balance patch must remain limited to RecentsView, TaskView, and ClearAllButton"
        )
    forbidden = (
        b"BaseContainerInterface",
        b"res/values",
        b"TaskMenuView",
        b"MeoMeoCorner",
    )
    for marker in forbidden:
        if marker in patch:
            raise PatchError(f"landscape balance patch touches forbidden surface: {marker!r}")
    for marker in (
        b"mLandscapeGridBalanceOffsetX",
        b"calculateLandscapeGridBalanceOffset",
        b"isLandscapeGridBalanceEnabled",
        b"getBalancedGridLeft",
        b"getBalancedGridRight",
        b"landscapeGridBalanceTranslationX",
        b"landscapeGridBalanceTranslationPrimary",
        b"getGridBalanceTrans",
    ):
        if marker not in patch:
            raise PatchError(f"landscape balance patch is missing reviewed marker: {marker!r}")


def source_state(path: Path, *, preimage_sha256: str, postimage_sha256: str, label: str) -> str:
    require_regular(path, label)
    digest = sha256_file(path)
    if digest == preimage_sha256:
        return "preimage"
    if digest == postimage_sha256:
        return "postimage"
    raise PatchError(
        f"{label} has an unknown or mixed hash: {digest}; expected "
        f"{preimage_sha256} or {postimage_sha256}"
    )


def _classify_source_state(aosp_root: Path) -> tuple[str, dict[str, Path], dict[str, str]]:
    """Classify the complete three-file tuple before any source mutation.

    The legacy tuple is accepted only as a complete predecessor image.  Since
    TaskView and ClearAllButton keep the same postimage across this revision,
    RecentsView's predecessor hash alone is insufficient; every file must still
    belong to the same named tuple.
    """

    paths = {name: row[0] for name, row in _source_paths(aosp_root).items()}
    observed = {name: sha256_file(path) for name, path in paths.items()}
    current_pre = {
        "recents_view": SOURCE_PREIMAGE_SHA256,
        "task_view": TASK_VIEW_SOURCE_PREIMAGE_SHA256,
        "clear_all_button": CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
    }
    current_post = {
        "recents_view": SOURCE_POSTIMAGE_SHA256,
        "task_view": TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
        "clear_all_button": CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
    }
    legacy_post = {
        "recents_view": LEGACY_SOURCE_POSTIMAGE_SHA256,
        "task_view": LEGACY_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
        "clear_all_button": LEGACY_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
    }
    if observed == current_pre:
        return "preimage", paths, observed
    if observed == current_post:
        return "postimage", paths, observed
    if observed == legacy_post:
        return "legacy_postimage", paths, observed
    raise PatchError(
        "landscape balance source files are in an unknown or mixed state: "
        f"{observed}; expected complete current or legacy tuples"
    )


def resolve_patch_path(aosp_root: Path, supplied: Path | None) -> Path:
    candidates: list[Path] = []
    if supplied is not None:
        candidates.append(supplied.expanduser().resolve())
    candidates.extend(
        (
            aosp_root / PATCH_RELATIVE,
            Path(__file__).resolve().parents[2] / PATCH_RELATIVE,
        )
    )
    for candidate in candidates:
        if candidate.exists() and not candidate.is_symlink():
            require_regular(candidate, "landscape balance patch")
            return candidate
    raise PatchError("landscape balance patch was not found")


def resolve_legacy_patch_path() -> Path:
    path = Path(__file__).resolve().parents[2] / LEGACY_PATCH_RELATIVE
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"legacy landscape balance patch was not found: {path}")
    if sha256_file(path) != LEGACY_PATCH_SHA256:
        raise PatchError(
            "legacy landscape balance patch hash changed: "
            f"{sha256_file(path)}; expected {LEGACY_PATCH_SHA256}"
        )
    validate_patch_shape(path.read_bytes())
    return path


def patch_command(
    root: Path,
    patch_path: Path,
    *,
    dry_run: bool,
    reverse: bool = False,
    label: str = "landscape balance",
) -> None:
    command = [
        "patch",
        "--batch",
        "--reverse" if reverse else "--forward",
        "--fuzz=0",
        "--no-backup-if-mismatch",
        "-p1",
        "-d",
        str(root),
    ]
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


def _finite(value: float) -> bool:
    return math.isfinite(float(value))


def compute_landscape_grid_balance_offset(
    grid_left: float,
    grid_right: float,
    task_bounds: Sequence[tuple[float, float]],
    *,
    show_as_grid: bool,
    grid_only: bool,
    tablet: bool,
    landscape: bool,
    rtl: bool = False,
    has_large_task: bool = False,
) -> float:
    """Mirror the Java bounds calculation for focused source tests.

    The Java implementation receives absolute parent-space bounds, so RTL only
    changes how AOSP computes each task translation before this helper runs.  A
    common signed correction is therefore correct for both layout directions.
    ``rtl`` remains an explicit argument so tests cover that contract rather than
    accidentally testing only LTR inputs.
    """

    del rtl
    if not (show_as_grid and grid_only and tablet and landscape) or has_large_task:
        return 0.0
    if len(task_bounds) == 0:
        return 0.0
    if not (_finite(grid_left) and _finite(grid_right) and grid_right > grid_left):
        return 0.0

    left = math.inf
    right = -math.inf
    for task_start, task_end in task_bounds:
        if not (_finite(task_start) and _finite(task_end) and task_end > task_start):
            return 0.0
        left = min(left, float(task_start))
        right = max(right, float(task_end))
    if not (_finite(left) and _finite(right) and right > left):
        return 0.0

    available = float(grid_right) - float(grid_left)
    group_width = right - left
    if group_width > available:
        return 0.0

    desired = ((float(grid_left) + float(grid_right)) / 2.0) - ((left + right) / 2.0)
    minimum = float(grid_left) - left
    maximum = float(grid_right) - right
    return max(minimum, min(maximum, desired))


def predict_landscape_grid_task_bounds(
    grid_task_left: float,
    grid_task_width: float,
    page_spacing: float,
    pending_grid_translations: Sequence[float],
    snapped_task_index: int,
    *,
    rtl: bool = False,
    visible: Sequence[bool] | None = None,
) -> list[tuple[float, float]]:
    """Predict the parent-space task bounds used before PagedView page scrolls exist.

    This mirrors the narrow Java path: ordinals are assigned only to visible TaskViews,
    the snapped ordinal is required, and each pending normalized translation is added
    before the group bounds are measured.
    """

    if not (_finite(grid_task_left) and _finite(grid_task_width) and grid_task_width > 0):
        return []
    if not _finite(page_spacing) or not pending_grid_translations:
        return []
    if visible is not None and len(visible) != len(pending_grid_translations):
        return []
    if snapped_task_index < 0 or snapped_task_index >= len(pending_grid_translations):
        return []
    is_visible = (
        list(visible)
        if visible is not None
        else [True] * len(pending_grid_translations)
    )
    if not is_visible[snapped_task_index]:
        return []
    snapped_ordinal = sum(1 for i in range(snapped_task_index) if is_visible[i])
    stride = float(grid_task_width) + float(page_spacing)
    if not _finite(stride) or stride <= 0:
        return []
    bounds: list[tuple[float, float]] = []
    ordinal = 0
    direction = -1.0 if rtl else 1.0
    for index, pending in enumerate(pending_grid_translations):
        if not is_visible[index] or not _finite(pending):
            continue
        origin = float(grid_task_left) + direction * (ordinal - snapped_ordinal) * stride
        left = origin + float(pending)
        bounds.append((left, left + float(grid_task_width)))
        ordinal += 1
    return bounds

def _source_paths(aosp_root: Path) -> dict[str, tuple[Path, str, str, str]]:
    return {
        "recents_view": (
            aosp_root / SOURCE_RELATIVE,
            SOURCE_PREIMAGE_SHA256,
            SOURCE_POSTIMAGE_SHA256,
            str(SOURCE_RELATIVE),
        ),
        "task_view": (
            aosp_root / TASK_VIEW_SOURCE_RELATIVE,
            TASK_VIEW_SOURCE_PREIMAGE_SHA256,
            TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
            str(TASK_VIEW_SOURCE_RELATIVE),
        ),
        "clear_all_button": (
            aosp_root / CLEAR_ALL_SOURCE_RELATIVE,
            CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
            CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
            str(CLEAR_ALL_SOURCE_RELATIVE),
        ),
    }


def _validate_balance_receipt(
    receipt_path: Path,
    *,
    legacy: bool,
) -> dict[str, object]:
    """Validate the prior applied balance receipt before any reverse migration."""

    require_regular(receipt_path, "prior landscape balance receipt")
    try:
        value = json.loads(receipt_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise PatchError(f"prior landscape balance receipt is malformed: {error}") from error
    expected_keys = {
        "aosp_tag",
        "build_claim",
        "patch_relative",
        "patch_sha256",
        "policy",
        "runtime_claim",
        "schema",
        "source_after_sha256",
        "source_before_sha256",
        "source_files",
        "source_postimage_sha256",
        "source_preimage_sha256",
        "source_relative",
        "status",
    }
    if not legacy:
        expected_keys.add("lineage")
    if not isinstance(value, dict) or set(value) != expected_keys:
        raise PatchError("prior landscape balance receipt has unexpected fields")
    expected_schema = LEGACY_REPORT_SCHEMA if legacy else REPORT_SCHEMA
    if value.get("schema") != expected_schema:
        raise PatchError("prior landscape balance receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        raise PatchError("prior landscape balance receipt is not an applied source receipt")
    if value.get("aosp_tag") != AOSP_TAG:
        raise PatchError("prior landscape balance receipt has an unexpected AOSP tag")
    # Historical receipts record the original helper patch path.  The archived
    # V2 file is the immutable reversal payload selected below, not the path
    # that the old helper wrote into its receipt.
    expected_patch_relative = PATCH_RELATIVE
    expected_patch_sha256 = LEGACY_PATCH_SHA256 if legacy else PATCH_SHA256
    if value.get("patch_relative") != str(expected_patch_relative):
        raise PatchError("prior landscape balance receipt patch path changed")
    if value.get("patch_sha256") != expected_patch_sha256:
        raise PatchError("prior landscape balance receipt patch hash does not match the pinned patch")
    if value.get("policy") != BALANCE_POLICY:
        raise PatchError("prior landscape balance receipt policy changed")
    if value.get("source_relative") != str(SOURCE_RELATIVE):
        raise PatchError("prior landscape balance receipt Recents source path changed")
    source_postimage = LEGACY_SOURCE_POSTIMAGE_SHA256 if legacy else SOURCE_POSTIMAGE_SHA256
    if value.get("source_preimage_sha256") != SOURCE_PREIMAGE_SHA256:
        raise PatchError("prior landscape balance receipt Recents preimage changed")
    if value.get("source_postimage_sha256") != source_postimage:
        raise PatchError("prior landscape balance receipt Recents postimage changed")
    if value.get("source_after_sha256") != source_postimage:
        raise PatchError("prior landscape balance receipt Recents source is not the reviewed postimage")
    if value.get("source_before_sha256") not in {SOURCE_PREIMAGE_SHA256, source_postimage}:
        raise PatchError("prior landscape balance receipt Recents preimage state is unknown")
    if value.get("runtime_claim") is not False or value.get("build_claim") is not False:
        raise PatchError("prior landscape balance receipt cannot claim build or runtime verification")
    if not legacy:
        expected_lineage = {
            "migration_required": True,
            "predecessor_patch_relative": str(LEGACY_PATCH_RELATIVE),
            "predecessor_patch_sha256": LEGACY_PATCH_SHA256,
            "predecessor_source_postimage_sha256": LEGACY_SOURCE_POSTIMAGE_SHA256,
        }
        if value.get("lineage") != expected_lineage:
            raise PatchError("prior landscape balance receipt lineage changed")

    source_files = value.get("source_files")
    if not isinstance(source_files, dict) or set(source_files) != {
        "recents_view", "task_view", "clear_all_button"
    }:
        raise PatchError("prior landscape balance receipt source file set changed")
    expected_files = {
        "recents_view": {
            "relative": str(SOURCE_RELATIVE),
            "preimage_sha256": SOURCE_PREIMAGE_SHA256,
            "postimage_sha256": source_postimage,
        },
        "task_view": {
            "relative": str(TASK_VIEW_SOURCE_RELATIVE),
            "preimage_sha256": TASK_VIEW_SOURCE_PREIMAGE_SHA256,
            "postimage_sha256": (
                LEGACY_TASK_VIEW_SOURCE_POSTIMAGE_SHA256
                if legacy else TASK_VIEW_SOURCE_POSTIMAGE_SHA256
            ),
        },
        "clear_all_button": {
            "relative": str(CLEAR_ALL_SOURCE_RELATIVE),
            "preimage_sha256": CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
            "postimage_sha256": (
                LEGACY_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
                if legacy else CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
            ),
        },
    }
    for name, expected in expected_files.items():
        row = source_files.get(name)
        if not isinstance(row, dict) or set(row) != {
            "after_sha256", "before_sha256", "postimage_sha256", "preimage_sha256", "relative"
        }:
            raise PatchError(f"prior landscape balance receipt {name} source row changed")
        for key, expected_value in expected.items():
            if row.get(key) != expected_value:
                raise PatchError(f"prior landscape balance receipt {name} source contract changed")
        if row.get("after_sha256") != expected["postimage_sha256"]:
            raise PatchError(f"prior landscape balance receipt {name} is not a postimage")
        if row.get("before_sha256") not in {
            expected["preimage_sha256"], expected["postimage_sha256"]
        }:
            raise PatchError(f"prior landscape balance receipt {name} preimage state is unknown")
    if source_files["recents_view"]["before_sha256"] != value["source_before_sha256"]:
        raise PatchError("prior landscape balance receipt Recents source state is inconsistent")
    if source_files["recents_view"]["after_sha256"] != value["source_after_sha256"]:
        raise PatchError("prior landscape balance receipt Recents postimage is inconsistent")
    return value


def prepare_for_modern(
    aosp_root: Path,
    patch_path: Path,
    *,
    existing_report: Path | None,
    report: Path | None,
    dry_run: bool,
) -> dict[str, object]:
    """Expose the exact balance postimage to the modern Recents helper.

    A repeated guest build can begin with this helper's three-file postimage. The
    modern helper owns the earlier source layer, so reverse only this exact
    patch after validating the prior receipt, let the modern helper run, and
    reapply the balance patch at the normal later build step. A preimage source
    is left untouched and does not require a prior receipt.
    """

    patch_bytes = patch_path.read_bytes()
    validate_patch_shape(patch_bytes)
    observed_patch_sha256 = sha256_bytes(patch_bytes)
    if observed_patch_sha256 != PATCH_SHA256:
        raise PatchError(
            f"landscape balance patch hash changed: {observed_patch_sha256}; expected {PATCH_SHA256}"
        )
    state, source_paths_only, source_before = _classify_source_state(aosp_root)
    source_paths = _source_paths(aosp_root)
    prior_receipt_sha256: str | None = None
    if state in {"postimage", "legacy_postimage"}:
        if existing_report is None:
            raise PatchError(
                "landscape balance postimage requires the prior applied receipt before modern reentry"
            )
        legacy = state == "legacy_postimage"
        prior_receipt = _validate_balance_receipt(existing_report, legacy=legacy)
        prior_receipt_sha256 = sha256_file(existing_report)
        if prior_receipt.get("source_after_sha256") != source_before["recents_view"]:
            raise PatchError("prior landscape balance receipt does not match the current Recents postimage")
        reverse_patch = resolve_legacy_patch_path() if legacy else patch_path
        patch_command(
            aosp_root,
            reverse_patch,
            dry_run=True,
            reverse=True,
            label=(
                "legacy landscape balance reverse migration"
                if legacy else "landscape balance reverse preparation"
            ),
        )
        if not dry_run:
            patch_command(
                aosp_root,
                reverse_patch,
                dry_run=False,
                reverse=True,
                label=(
                    "legacy landscape balance reverse migration"
                    if legacy else "landscape balance reverse preparation"
                ),
            )
        status = "ready" if dry_run else "reversed_for_modern"
    else:
        status = "not_needed"
    source_after = {
        name: sha256_file(path) for name, (path, _pre, _post, _relative) in source_paths.items()
    }
    if state in {"postimage", "legacy_postimage"} and dry_run:
        source_after = {
            name: preimage_sha256
            for name, (_path, preimage_sha256, _post, _relative) in source_paths.items()
        }
    if source_after != {
        name: preimage_sha256
        for name, (_path, preimage_sha256, _post, _relative) in source_paths.items()
    }:
        raise PatchError(f"landscape balance modern preparation did not restore exact preimages: {source_after}")
    record: dict[str, object] = {
        "schema": REENTRY_REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "patch_relative": str(PATCH_RELATIVE),
        "patch_sha256": observed_patch_sha256,
        "source_before_sha256": source_before["recents_view"],
        "source_after_sha256": source_after["recents_view"],
        "source_preimage_sha256": SOURCE_PREIMAGE_SHA256,
        "source_postimage_sha256": SOURCE_POSTIMAGE_SHA256,
        "source_files": {
            name: {
                "relative": relative,
                "before_sha256": source_before[name],
                "after_sha256": source_after[name],
                "preimage_sha256": preimage_sha256,
                "postimage_sha256": postimage_sha256,
            }
            for name, (_path, preimage_sha256, postimage_sha256, relative) in source_paths.items()
        },
        "prior_receipt_sha256": prior_receipt_sha256,
        "lineage": {
            "state": "legacy_v2" if state == "legacy_postimage" else "current_v3",
            "predecessor_patch_relative": str(LEGACY_PATCH_RELATIVE),
            "predecessor_patch_sha256": LEGACY_PATCH_SHA256,
            "predecessor_source_postimage_sha256": LEGACY_SOURCE_POSTIMAGE_SHA256,
        },
        "runtime_claim": False,
        "build_claim": False,
    }
    if report is not None:
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return record


def apply(aosp_root: Path, patch_path: Path, *, dry_run: bool, report: Path | None) -> dict[str, object]:
    patch_bytes = patch_path.read_bytes()
    validate_patch_shape(patch_bytes)
    observed_patch_sha256 = sha256_bytes(patch_bytes)
    if observed_patch_sha256 != PATCH_SHA256:
        raise PatchError(
            f"landscape balance patch hash changed: {observed_patch_sha256}; expected {PATCH_SHA256}"
        )

    state, _source_paths_only, _observed = _classify_source_state(aosp_root)
    if state == "legacy_postimage":
        raise PatchError(
            "legacy landscape balance postimage requires --prepare-for-modern with its "
            "verified V2 receipt before applying the current patch"
        )
    source_paths = _source_paths(aosp_root)
    source_before = {
        name: sha256_file(path) for name, (path, _pre, _post, _relative) in source_paths.items()
    }
    if state == "preimage":
        patch_command(aosp_root, patch_path, dry_run=True)
        if not dry_run:
            patch_command(aosp_root, patch_path, dry_run=False)
        status = "ready" if dry_run else "applied"
        source_after = {
            name: (
                preimage_sha256
                if dry_run
                else sha256_file(path)
            )
            for name, (path, preimage_sha256, _postimage_sha256, _relative) in source_paths.items()
        }
    else:
        status = "already_applied"
        source_after = dict(source_before)

    if not dry_run:
        expected_after = {
            "recents_view": SOURCE_POSTIMAGE_SHA256,
            "task_view": TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
            "clear_all_button": CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
        }
        if source_after != expected_after:
            raise PatchError(
                "landscape balance postimage hash mismatch: "
                f"{source_after}; expected {expected_after}"
            )

    receipt: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_relative": str(SOURCE_RELATIVE),
        "source_before_sha256": source_before["recents_view"],
        "source_after_sha256": source_after["recents_view"],
        "source_preimage_sha256": SOURCE_PREIMAGE_SHA256,
        "source_postimage_sha256": SOURCE_POSTIMAGE_SHA256,
        "source_files": {
            name: {
                "relative": relative,
                "before_sha256": source_before[name],
                "after_sha256": source_after[name],
                "preimage_sha256": preimage_sha256,
                "postimage_sha256": postimage_sha256,
            }
            for name, (
                _path,
                preimage_sha256,
                postimage_sha256,
                relative,
            ) in source_paths.items()
        },
        "patch_relative": str(PATCH_RELATIVE),
        "patch_sha256": observed_patch_sha256,
        "policy": dict(BALANCE_POLICY),
        "lineage": {
            "migration_required": True,
            "predecessor_patch_relative": str(LEGACY_PATCH_RELATIVE),
            "predecessor_patch_sha256": LEGACY_PATCH_SHA256,
            "predecessor_source_postimage_sha256": LEGACY_SOURCE_POSTIMAGE_SHA256,
        },
        "runtime_claim": False,
        "build_claim": False,
    }
    if report is not None:
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return receipt


def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", type=Path, required=True)
    parser.add_argument("--patch", type=Path, default=None)
    parser.add_argument("--report", type=Path, default=None)
    parser.add_argument(
        "--prepare-for-modern",
        action="store_true",
        help="reverse only the exact applied balance postimage before the modern Recents helper",
    )
    parser.add_argument(
        "--existing-report",
        type=Path,
        default=None,
        help="prior applied balance receipt required when preparing a postimage for reentry",
    )
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(list(argv) if argv is not None else None)
    try:
        aosp_root = args.aosp_root.expanduser().resolve()
        patch_path = resolve_patch_path(aosp_root, args.patch)
        if args.prepare_for_modern:
            report = args.report or (aosp_root / REENTRY_REPORT_NAME)
            receipt = prepare_for_modern(
                aosp_root,
                patch_path,
                existing_report=args.existing_report,
                report=report,
                dry_run=args.dry_run,
            )
        else:
            report = args.report or (aosp_root / REPORT_NAME)
            receipt = apply(aosp_root, patch_path, dry_run=args.dry_run, report=report)
    except PatchError as error:
        raise SystemExit(f"quickstep-landscape-recents-balance: error: {error}") from error
    print(json.dumps(receipt, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
