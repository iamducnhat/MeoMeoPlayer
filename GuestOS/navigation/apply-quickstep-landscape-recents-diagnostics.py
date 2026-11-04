#!/usr/bin/env python3
"""Apply the on-demand Quickstep Recents geometry diagnostics source patch.

The diagnostic method is reached through the existing
``TouchInteractionService.dump`` entry point. This helper is source-only: it
applies a zero-fuzz two-file patch, validates exact preimages/postimages, and
writes a receipt. It does not build, boot, install, emit Logcat output, or claim
runtime verification.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
from typing import Iterable


AOSP_TAG = "android-16.0.0_r4"
SOURCE_CONTRACT = {
    "recents_view": {
        "relative": Path(
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
        ),
        "preimage_sha256": (
            "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196"
        ),
        "postimage_sha256": (
            "5fa57954b14955659b2a08678ea08170dd63b6f18d5894eca9d85ec9c1144029"
        ),
    },
    "touch_interaction_service": {
        "relative": Path(
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/TouchInteractionService.java"
        ),
        "preimage_sha256": (
            "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
        ),
        "postimage_sha256": (
            "0fbdeb8b96547dd1a8f5408ba48e8e03911b81c98c8a18f0b658b3504ec164cc"
        ),
    },
}
LEGACY_SOURCE_CONTRACT = {
    "recents_view": {
        "relative": SOURCE_CONTRACT["recents_view"]["relative"],
        "preimage_sha256": (
            "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90"
        ),
        "postimage_sha256": (
            "bfd05bf462bc2eb0502cc03263e44c804404d796ac42a04c33ef254f3bdbd223"
        ),
    },
    "touch_interaction_service": {
        "relative": SOURCE_CONTRACT["touch_interaction_service"]["relative"],
        "preimage_sha256": SOURCE_CONTRACT["touch_interaction_service"]["preimage_sha256"],
        "postimage_sha256": SOURCE_CONTRACT["touch_interaction_service"]["postimage_sha256"],
    },
}
PATCH_RELATIVE = Path("GuestOS/navigation/quickstep-landscape-recents-diagnostics.patch")
PATCH_SHA256 = "d30fedb2c5a178ff968abaef25b60a8db0f68254889ff5cb74c7bf29068bff82"
LEGACY_PATCH_RELATIVE = Path("GuestOS/navigation/quickstep-landscape-recents-diagnostics-v1.patch")
LEGACY_PATCH_SHA256 = "146d58f34a569e84801d8c818f7478852897b6af2938e2c821acd620c1fc01f7"
REPORT_NAME = ".meomeoplayer-quickstep-landscape-recents-diagnostics.json"
REPORT_SCHEMA = "meomeoplayer.quickstep-landscape-recents-diagnostics.v1"
REENTRY_REPORT_NAME = ".meomeoplayer-quickstep-landscape-recents-diagnostics-reentry.json"
REENTRY_REPORT_SCHEMA = "meomeoplayer.quickstep-landscape-recents-diagnostics-reentry.v2"
DIAGNOSTIC_POLICY = {
    "entrypoint": "TouchInteractionService.dump(FileDescriptor, PrintWriter, String[])",
    "on_demand_only": True,
    "continuous_logging": False,
    "layout_mutation": False,
    "runtime_claim": False,
    "build_claim": False,
}
# A first build has not created either diagnostic postimage yet.  The build
# wrapper may call the reentry preflight before the earlier Quickstep helpers;
# only these reviewed states are allowed to pass through as not_needed.  A
# diagnostic postimage on one file without the other still fails closed.
REENTRY_ABSENT_HASHES = {
    "recents_view": frozenset({
        "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07",
        SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
        LEGACY_SOURCE_CONTRACT["recents_view"]["preimage_sha256"],
    }),
    "touch_interaction_service": frozenset({
        "326eb47a64d92b5c394e03962220b41545026c9bf04a8eb0a4946f0190102a1b",
        "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea",
        "61efe3e8054d455bfbdba571d9b29eb418bcb6f822710874ba054d08b2bb9113",
        "ae2e269e39d109ee12b0d9ad74d9b22a4d5dc6607aa2bcea8bb8abc45e476f0a",
        "fe2e96b338c4b574c5e5457c5c3eaa8dcab166c5138c7ec5b70fdb619579dfb4",
        "3aa94d94990c4a968869ea9e88324a2db293cd30a473af7fc44ce6bf9a3fd67a",
        SOURCE_CONTRACT["touch_interaction_service"]["preimage_sha256"],
    }),
}


class PatchError(RuntimeError):
    """Raised when the exact two-file diagnostic source contract is not met."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_file(path: Path) -> str:
    return sha256_bytes(path.read_bytes())


def require_regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{label} is missing or symlinked: {path}")


def validate_patch_shape(patch: bytes) -> None:
    """Reject a patch that expands beyond the two reviewed diagnostic files."""

    paths = {str(row["relative"]).encode("utf-8") for row in SOURCE_CONTRACT.values()}
    headers = {
        line[6:]
        for line in patch.splitlines()
        if line.startswith((b"--- a/", b"+++ b/"))
    }
    expected_headers = paths
    if headers != expected_headers:
        raise PatchError(
            "landscape diagnostics patch must be limited to RecentsView and "
            "TouchInteractionService"
        )
    for relative in paths:
        if patch.count(b"--- a/" + relative) != 1 or patch.count(b"+++ b/" + relative) != 1:
            raise PatchError(f"diagnostics patch must contain one exact header pair: {relative!r}")

    required_markers = (
        b"dumpLandscapeGridBalance",
        b"Recents landscape grid balance:",
        b"getOverviewPanel()",
        b"balanceEnabled=",
        b"task[",
        b"clearAll.visualOffsetAdjustment=",
    )
    for marker in required_markers:
        if marker not in patch:
            raise PatchError(f"diagnostics patch is missing reviewed marker: {marker!r}")
    forbidden_markers = (
        b"Log.d(",
        b"Log.i(",
        b"Log.w(",
        b"Log.e(",
        b"System.out",
        b"Timer",
        b"Handler.postDelayed",
        b"res/values",
        b"TaskMenuView",
    )
    for marker in forbidden_markers:
        if marker in patch:
            raise PatchError(f"diagnostics patch adds an unbounded or unrelated surface: {marker!r}")


def source_paths(
    aosp_root: Path,
    contract: dict[str, dict[str, object]] = SOURCE_CONTRACT,
) -> dict[str, tuple[Path, dict[str, object]]]:
    return {
        name: (aosp_root / row["relative"], row)
        for name, row in contract.items()
    }

def source_state(path: Path, row: dict[str, object], label: str) -> str:
    require_regular(path, label)
    digest = sha256_file(path)
    if digest == row["preimage_sha256"]:
        return "preimage"
    if digest == row["postimage_sha256"]:
        return "postimage"
    raise PatchError(
        f"{label} has an unknown hash: {digest}; expected {row['preimage_sha256']} "
        f"or {row['postimage_sha256']}"
    )


def resolve_patch_path(aosp_root: Path, supplied: Path | None) -> Path:
    candidates = []
    if supplied is not None:
        candidate = supplied.expanduser()
        if candidate.is_symlink():
            raise PatchError(f"landscape diagnostics patch is symlinked: {candidate}")
        candidates.append(candidate)
    candidates.extend((aosp_root / PATCH_RELATIVE, Path(__file__).resolve().parents[2] / PATCH_RELATIVE))
    for candidate in candidates:
        if candidate.is_symlink():
            raise PatchError(f"landscape diagnostics patch is symlinked: {candidate}")
        if candidate.exists() and not candidate.is_symlink():
            require_regular(candidate, "landscape diagnostics patch")
            return candidate
    raise PatchError("landscape diagnostics patch was not found")


def resolve_legacy_patch_path() -> Path:
    path = Path(__file__).resolve().parents[2] / LEGACY_PATCH_RELATIVE
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"legacy landscape diagnostics patch was not found: {path}")
    if sha256_file(path) != LEGACY_PATCH_SHA256:
        raise PatchError(
            "legacy landscape diagnostics patch hash changed: "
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
    label: str = "landscape diagnostics",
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


def _validate_patch(path: Path) -> str:
    require_regular(path, "landscape diagnostics patch")
    patch = path.read_bytes()
    validate_patch_shape(patch)
    observed = sha256_bytes(patch)
    if observed != PATCH_SHA256:
        raise PatchError(f"landscape diagnostics patch hash changed: {observed}; expected {PATCH_SHA256}")
    return observed


def _read_receipt(path: Path) -> dict[str, object]:
    require_regular(path, "prior landscape diagnostics receipt")
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise PatchError(f"prior landscape diagnostics receipt is malformed: {error}") from error
    if not isinstance(value, dict):
        raise PatchError("prior landscape diagnostics receipt must be an object")
    return value


def _validate_prior_receipt(
    path: Path,
    observed_patch_sha256: str,
    *,
    contract: dict[str, dict[str, object]] = SOURCE_CONTRACT,
    legacy: bool = False,
) -> dict[str, object]:
    value = _read_receipt(path)
    expected_keys = {
        "aosp_tag", "build_claim", "diagnostic_only", "patch_relative", "patch_sha256",
        "policy", "runtime_claim", "schema", "source_after_sha256", "source_before_sha256",
        "source_files", "status",
    }
    if set(value) != expected_keys:
        raise PatchError("prior landscape diagnostics receipt has unexpected fields")
    if value["schema"] != REPORT_SCHEMA:
        raise PatchError("prior landscape diagnostics receipt has an unsupported schema")
    if value["status"] not in {"applied", "already_applied"}:
        raise PatchError("prior landscape diagnostics receipt is not an applied source receipt")
    if value["aosp_tag"] != AOSP_TAG:
        raise PatchError("prior landscape diagnostics receipt has an unexpected AOSP tag")
    # Historical receipts record the original helper patch path.  The archived
    # V1 file is the immutable reversal payload selected below, not the path
    # that the old helper wrote into its receipt.
    expected_patch_relative = PATCH_RELATIVE
    expected_patch_sha256 = LEGACY_PATCH_SHA256 if legacy else observed_patch_sha256
    if value["patch_relative"] != str(expected_patch_relative) or value["patch_sha256"] != expected_patch_sha256:
        raise PatchError("prior landscape diagnostics receipt patch identity changed")
    if value["policy"] != DIAGNOSTIC_POLICY:
        raise PatchError("prior landscape diagnostics receipt policy changed")
    if value["diagnostic_only"] is not True or value["runtime_claim"] is not False or value["build_claim"] is not False:
        raise PatchError("prior landscape diagnostics receipt cannot claim build or runtime verification")
    expected_files = {
        name: {
            "relative": str(row["relative"]),
            "preimage_sha256": row["preimage_sha256"],
            "postimage_sha256": row["postimage_sha256"],
        }
        for name, row in contract.items()
    }
    files = value["source_files"]
    if not isinstance(files, dict) or set(files) != set(expected_files):
        raise PatchError("prior landscape diagnostics receipt source file set changed")
    for name, expected in expected_files.items():
        actual = files[name]
        if not isinstance(actual, dict):
            raise PatchError(f"prior landscape diagnostics receipt row is malformed: {name}")
        required = set(expected) | {"before_sha256", "after_sha256"}
        if set(actual) != required:
            raise PatchError(f"prior landscape diagnostics receipt row changed: {name}")
        for key, expected_value in expected.items():
            if actual[key] != expected_value:
                raise PatchError(f"prior landscape diagnostics receipt contract changed: {name}.{key}")
        if actual["after_sha256"] != expected["postimage_sha256"]:
            raise PatchError(f"prior landscape diagnostics receipt is not a postimage: {name}")
        if actual["before_sha256"] not in {expected["preimage_sha256"], expected["postimage_sha256"]}:
            raise PatchError(f"prior landscape diagnostics receipt preimage state is unknown: {name}")
    return value

def _states(
    aosp_root: Path,
    contract: dict[str, dict[str, object]] = SOURCE_CONTRACT,
) -> tuple[dict[str, str], dict[str, str]]:
    paths = source_paths(aosp_root, contract)
    states = {
        name: source_state(path, row, f"{name.replace('_', ' ').title()} source")
        for name, (path, row) in paths.items()
    }
    if len(set(states.values())) != 1:
        raise PatchError(f"landscape diagnostics source files are in mixed states: {states}")
    before = {name: sha256_file(path) for name, (path, _row) in paths.items()}
    return states, before


def _source_files_record(
    before: dict[str, str],
    after: dict[str, str],
    contract: dict[str, dict[str, object]] = SOURCE_CONTRACT,
) -> dict[str, dict[str, str]]:
    return {
        name: {
            "relative": str(row["relative"]),
            "before_sha256": before[name],
            "after_sha256": after[name],
            "preimage_sha256": str(row["preimage_sha256"]),
            "postimage_sha256": str(row["postimage_sha256"]),
        }
        for name, row in contract.items()
    }


def _classify_reentry_postimage(
    before: dict[str, str],
) -> tuple[str, dict[str, dict[str, object]]]:
    current_post = {
        name: str(row["postimage_sha256"]) for name, row in SOURCE_CONTRACT.items()
    }
    legacy_post = {
        name: str(row["postimage_sha256"]) for name, row in LEGACY_SOURCE_CONTRACT.items()
    }
    if before == current_post:
        return "current_postimage", SOURCE_CONTRACT
    if before == legacy_post:
        return "legacy_postimage", LEGACY_SOURCE_CONTRACT
    post_hashes = {
        str(row["postimage_sha256"])
        for contract in (SOURCE_CONTRACT, LEGACY_SOURCE_CONTRACT)
        for row in contract.values()
    }
    if any(digest in post_hashes for digest in before.values()):
        raise PatchError(f"landscape diagnostics source files are in mixed states: {before}")
    return "absent", SOURCE_CONTRACT

def apply(
    aosp_root: Path,
    patch_path: Path,
    *,
    dry_run: bool,
    report: Path | None,
) -> dict[str, object]:
    observed_patch = _validate_patch(patch_path)
    states, before = _states(aosp_root)
    state = next(iter(states.values()))
    if state == "preimage":
        patch_command(aosp_root, patch_path, dry_run=True)
        if not dry_run:
            patch_command(aosp_root, patch_path, dry_run=False)
        status = "ready" if dry_run else "applied"
        after = {
            name: str(row["preimage_sha256"] if dry_run else sha256_file(path))
            for name, (path, row) in source_paths(aosp_root).items()
        }
    else:
        status = "already_applied"
        after = dict(before)
    expected_after = {
        name: str(row["postimage_sha256"]) for name, row in SOURCE_CONTRACT.items()
    }
    if not dry_run and after != expected_after:
        raise PatchError(f"landscape diagnostics postimage hash mismatch: {after}; expected {expected_after}")
    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_before_sha256": before["recents_view"],
        "source_after_sha256": after["recents_view"],
        "source_files": _source_files_record(before, after),
        "patch_relative": str(PATCH_RELATIVE),
        "patch_sha256": observed_patch,
        "policy": dict(DIAGNOSTIC_POLICY),
        "diagnostic_only": True,
        "runtime_claim": False,
        "build_claim": False,
    }
    if report is not None:
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return record


def prepare_for_reentry(
    aosp_root: Path,
    patch_path: Path,
    *,
    existing_report: Path | None,
    report: Path | None,
    dry_run: bool,
    allow_absent: bool,
) -> dict[str, object]:
    """Reverse the exact current or legacy diagnostic postimage before reentry.

    Legacy V1 diagnostics are accepted only as the complete old Recents/TIS pair.
    The resulting source rows retain the legacy contract, allowing the balance
    helper to reverse its own legacy postimage next without relabelling it.
    """

    observed_patch = _validate_patch(patch_path)
    current_paths = source_paths(aosp_root, SOURCE_CONTRACT)
    for name, (path, _row) in current_paths.items():
        require_regular(path, f"{name.replace('_', ' ').title()} source")
    before = {name: sha256_file(path) for name, (path, _row) in current_paths.items()}
    state, active_contract = _classify_reentry_postimage(before)
    legacy = state == "legacy_postimage"
    active_paths = source_paths(aosp_root, active_contract)
    prior_receipt_sha256: str | None = None
    if state in {"current_postimage", "legacy_postimage"}:
        if existing_report is None:
            raise PatchError("diagnostic postimage requires its applied receipt before reentry")
        prior = _validate_prior_receipt(
            existing_report, observed_patch, contract=active_contract, legacy=legacy
        )
        prior_receipt_sha256 = sha256_file(existing_report)
        if prior["source_after_sha256"] != before["recents_view"]:
            raise PatchError("prior diagnostics receipt does not match current Recents postimage")
        reverse_patch = resolve_legacy_patch_path() if legacy else patch_path
        patch_command(
            aosp_root, reverse_patch, dry_run=True, reverse=True,
            label=("legacy landscape diagnostics reentry" if legacy else "landscape diagnostics reentry"),
        )
        if not dry_run:
            patch_command(
                aosp_root, reverse_patch, dry_run=False, reverse=True,
                label=("legacy landscape diagnostics reentry" if legacy else "landscape diagnostics reentry"),
            )
        status = "ready" if dry_run else "reversed_for_reentry"
    else:
        if not allow_absent:
            expected_pre = {
                name: str(row["preimage_sha256"]) for name, row in SOURCE_CONTRACT.items()
            }
            if before != expected_pre:
                raise PatchError(
                    "landscape diagnostics reentry requires the exact postimage or "
                    f"preimage pair: {before}"
                )
        if any(digest not in REENTRY_ABSENT_HASHES[name] for name, digest in before.items()):
            raise PatchError(
                "landscape diagnostics reentry encountered an unknown absent state: "
                f"{before}"
            )
        status = "not_needed"
    if state in {"current_postimage", "legacy_postimage"} and dry_run:
        after = {name: str(row["preimage_sha256"]) for name, row in active_contract.items()}
    elif state in {"current_postimage", "legacy_postimage"}:
        after = {name: sha256_file(path) for name, (path, _row) in active_paths.items()}
    else:
        after = dict(before)
    if state in {"current_postimage", "legacy_postimage"}:
        expected_pre = {name: str(row["preimage_sha256"]) for name, row in active_contract.items()}
        if after != expected_pre:
            raise PatchError(f"landscape diagnostics reentry did not restore exact preimages: {after}")
    record: dict[str, object] = {
        "schema": REENTRY_REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "patch_relative": str(PATCH_RELATIVE),
        "patch_sha256": observed_patch,
        "source_before_sha256": before["recents_view"],
        "source_after_sha256": after["recents_view"],
        "source_files": _source_files_record(before, after, active_contract),
        "prior_receipt_sha256": prior_receipt_sha256,
        "lineage": {
            "migration_required": legacy,
            "predecessor_patch_sha256": LEGACY_PATCH_SHA256 if legacy else None,
            "predecessor_recents_postimage_sha256": (
                LEGACY_SOURCE_CONTRACT["recents_view"]["postimage_sha256"] if legacy else None
            ),
        },
        "diagnostic_only": True,
        "runtime_claim": False,
        "build_claim": False,
    }
    if report is not None:
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return record

def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", type=Path, required=True)
    parser.add_argument("--patch", type=Path, default=None)
    parser.add_argument("--report", type=Path, default=None)
    parser.add_argument("--existing-report", type=Path, default=None)
    parser.add_argument("--prepare-for-reentry", action="store_true")
    parser.add_argument(
        "--allow-absent",
        action="store_true",
        help="accept only the reviewed clean/helper source states when the diagnostic layer is absent",
    )
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    root = args.aosp_root.expanduser().resolve()
    patch_path = resolve_patch_path(root, args.patch)
    report = args.report or root / (REENTRY_REPORT_NAME if args.prepare_for_reentry else REPORT_NAME)
    if args.prepare_for_reentry:
        record = prepare_for_reentry(
            root,
            patch_path,
            existing_report=args.existing_report,
            report=report,
            dry_run=args.dry_run,
            allow_absent=args.allow_absent,
        )
    else:
        record = apply(root, patch_path, dry_run=args.dry_run, report=report)
    print(json.dumps(record, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except PatchError as error:
        raise SystemExit(f"error: {error}")
