#!/usr/bin/env python3
"""Apply the pinned Quickstep configuration-preload/readiness source contract.

The Android 16 r4 Quickstep path can have a stopped RecentsActivity whose
unhandled density or font-scale configuration is being recreated. A keyboard
Overview command arriving in that window must let the normal native
RecentsAnimation foreground transition drive the framework lifecycle, then wait
for the replacement activity before releasing the command.

This helper applies the narrow v8 source change that:

* gives the existing TouchInteractionService configuration path a dedicated
  preload call which preserves all normal initialization, restore, setup, and
  executor guards while bypassing only the first-boot home/overview gate;
* tracks the old RecentsActivity and expected configuration through the
  existing ContextTracker/ContextInitListener path;
* lets a real Overview command issue the established TaskAnimationManager /
  SystemUiProxy foreground request when readiness is pending; and
* completes that same command only after a new container with matching
  density/font-scale configuration exists, using the existing command timeout
  and cancellation path.

The previous v6 source postimages remain pinned in the legacy receipt so a
resumed checkout can migrate in place without a clean-source reset.

The hidden-navigation patch is an explicit prerequisite because the TIS file
is patched compositionally.  This is a source contract helper: it validates
the peeled Android 16 r4 Launcher3 revision, exact baseline blobs, the hidden
patch composition, patch/provenance hashes, and exact before/after source
hashes.  It does not claim that an image was built, booted, or runtime
validated.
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
# The Android 16 r4 Launcher3 tag is annotated; this is its peeled commit.
LAUNCHER_PROJECT_TAG_OBJECT = "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e"
LAUNCHER_PROJECT_REVISION = "bbd0e27be08cf2f957b62f5af95669b3203b92a0"

SOURCE_FILES = (
    {
        "path": Path(
            "quickstep/src/com/android/quickstep/util/ActivityPreloadUtil.kt"
        ),
        "blob_sha1": "8110f27da613cb8e2715fe75a589b44bb3321850",
        "before_sha256": (
            "7a277481790455ec61bac38b01da0f2b0d733010d277e9bb23a88d84bde7991a"
        ),
        "after_sha256": (
            "b043614d4bcbcc47345ddcbd2cb9dafe44a396fc69875362960124a89e171122"
        ),
    },
    {
        "path": Path(
            "quickstep/src/com/android/quickstep/OverviewCommandHelper.kt"
        ),
        "blob_sha1": "d32e1226ef3988f4b6329542f9445ff8cfcaf0a9",
        "before_sha256": (
            "a470ee93f6a780c6b425c5c0a7a048663cea1710be946696ffcfdd70a7191169"
        ),
        "after_sha256": (
            "46655537353915d506114f5ccfa573fd95ec70410e6de5790f793a4bd62685c9"
        ),
    },
    {
        "path": Path(
            "quickstep/src/com/android/quickstep/TouchInteractionService.java"
        ),
        "blob_sha1": "1cebd811f9dbc34bfacaf694232b3b6d40a709b8",
        # V8 remains based on the hidden-navigation postimage.
        "before_sha256": (
            "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
        ),
        "after_sha256": (
            "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
        ),
    },
    {
        "path": Path(
            "quickstep/src/com/android/quickstep/AbsSwipeUpHandler.java"
        ),
        "blob_sha1": "cac4a95ded0bf599c855f45a09e8015be00a4d52",
        "before_sha256": (
            "353ae952f6d1e90413cffc48cb4a1fe1794a593e8fd82891f8b1694ed5bfb44c"
        ),
        "after_sha256": (
            "34fe9ee871460feb46f941b420666a464d7554956e5b31d1b8336dd24b6a7187"
        ),
    },
)

# The build may already contain the reviewed V4 or historical V5 postimage.
# V7 migrates either exact state in place; it never resets a checkout or accepts
# an unknown hash.
V4_SOURCE_AFTER_SHA256 = (
    "0dd14a5de54ff46d9006d8d000f1ac5d79cf6d89ab442fb42962569412897a89",
    "a580e5331463018f26ea77be996f6698ff77ab2c21503446b9a8dbe1799ee456",
    "61efe3e8054d455bfbdba571d9b29eb418bcb6f822710874ba054d08b2bb9113",
)

V5_SOURCE_AFTER_SHA256 = (
    "0dd14a5de54ff46d9006d8d000f1ac5d79cf6d89ab442fb42962569412897a89",
    "05fcef1a9014c35253b9c185623e9a38e5da1a5662543c3952e2e80b0d729126",
    "ae2e269e39d109ee12b0d9ad74d9b22a4d5dc6607aa2bcea8bb8abc45e476f0a",
)

# The v6 postimage was applied to the V13 source capture and is retained as
# the only accepted incremental predecessor for this lifecycle correction.
V6_LEGACY_SOURCE_AFTER_SHA256 = (
    "b043614d4bcbcc47345ddcbd2cb9dafe44a396fc69875362960124a89e171122",
    "8cc51a20e883c9e43ae4bc4b8a46967b8ed126450f98d0ab6f537d8bc14e216b",
    "fe2e96b338c4b574c5e5457c5c3eaa8dcab166c5138c7ec5b70fdb619579dfb4",
)
ABS_SWIPE_UP_HANDLER_BASE_SHA256 = (
    "353ae952f6d1e90413cffc48cb4a1fe1794a593e8fd82891f8b1694ed5bfb44c"
)
# The V7 postimage is an accepted incremental predecessor for V8. The
# unmodified AbsSwipeUpHandler is included so the predecessor is four-file
# uniform and cannot hide an unrelated local edit.
V7_SOURCE_AFTER_SHA256 = (
    "b043614d4bcbcc47345ddcbd2cb9dafe44a396fc69875362960124a89e171122",
    "46655537353915d506114f5ccfa573fd95ec70410e6de5790f793a4bd62685c9",
    "3aa94d94990c4a968869ea9e88324a2db293cd30a473af7fc44ce6bf9a3fd67a",
    ABS_SWIPE_UP_HANDLER_BASE_SHA256,
)
V6_LEGACY_PATCH_SHA256 = (
    "694b4da0e20f7a56ca60ae5267bc8c2b8b0794174f004d1d52601374909c0494"
)
V6_LEGACY_PROVENANCE_SHA256 = (
    "e76ca32b52a87039248f95f7827318ee9b3763b1e47ab5fe019cad561ac753c6"
)
V6_LEGACY_HELPER_SHA256 = (
    "9e7c1a5be70673effad1b9d26cc3c902aad425a7a178606d905d05505cd8aadb"
)
V6_LEGACY_RECORD_RELATIVE = Path(
    "GuestOS/navigation/quickstep-config-preload-readiness-v6-legacy.json"
)
V6_LEGACY_RECORD_SCHEMA = "meomeoplayer.quickstep-config-preload-readiness-legacy.v6"
V6_LEGACY_RECORD_SHA256 = (
    "60641ba081a78c12bea3e028f01b33635513a1a881efd66b05b45a9730a3f44c"
)

# Keep the TIS as the compositional/source receipt while AbsSwipeUpHandler
# is an additional lifecycle file in the same checked-in patch.
SOURCE_RELATIVE = SOURCE_FILES[2]["path"]
SOURCE_BLOB_SHA1 = SOURCE_FILES[2]["blob_sha1"]
SOURCE_BEFORE_SHA256 = SOURCE_FILES[2]["before_sha256"]
SOURCE_AFTER_SHA256 = SOURCE_FILES[2]["after_sha256"]

PATCH_RELATIVE = Path(
    "GuestOS/navigation/quickstep-config-preload-readiness.patch"
)
PATCH_SHA256 = (
    "1a31600b8746e22d984a1dd47ecba5886f00fb6f7419d8ae0a9f5a2b4b6ad16e"
)
PROVENANCE_RELATIVE = Path(
    "GuestOS/navigation/quickstep-config-preload-readiness.provenance.json"
)
# Pinned after the canonical provenance JSON is written.
PROVENANCE_SHA256 = "42b7767113b7ca0bfe876acf3488e08febe9fd47f8402233e8eac981b907ed14"

HIDDEN_NAVIGATION_HELPER_RELATIVE = Path(
    "GuestOS/navigation/apply-quickstep-hidden-navigation.py"
)
HIDDEN_NAVIGATION_HELPER_SHA256 = (
    "0fcae636eb9cb53c0b66b8359f771517bbc67bdd0b54ea4e0890888d3f55a41d"
)
HIDDEN_NAVIGATION_PATCH_RELATIVE = Path(
    "GuestOS/navigation/quickstep-hidden-navigation.patch"
)
HIDDEN_NAVIGATION_PATCH_SHA256 = (
    "bc1d3e7cef950566150cc84de250329450afb67816ff052a5c4231513c6129e5"
)
HIDDEN_NAVIGATION_TIS_BEFORE_SHA256 = (
    "326eb47a64d92b5c394e03962220b41545026c9bf04a8eb0a4946f0190102a1b"
)
HIDDEN_NAVIGATION_TIS_AFTER_SHA256 = (
    "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
)

REPORT_SCHEMA = "meomeoplayer.quickstep-config-preload-readiness-patch.v8"
PROVENANCE_SCHEMA = "meomeoplayer.quickstep-config-preload-readiness-provenance.v8"
HIDDEN_NAVIGATION_RECEIPT_SCHEMA = "meomeoplayer.quickstep-hidden-navigation-patch.v1"
HIDDEN_NAVIGATION_RECEIPT_KEYS = (
    "aosp_tag",
    "patch",
    "runtime_verified",
    "schema",
    "source_after_sha256",
    "source_before_sha256",
    "source_blob_sha1",
    "source_file",
    "source_project",
    "source_project_revision",
    "source_project_tag_object",
    "status",
)

EXISTING_LIFECYCLE_PATH = (
    Path("src/com/android/launcher3/BaseActivity.java"),
    Path("src/com/android/launcher3/util/ContextTracker.java"),
    Path("quickstep/src/com/android/quickstep/BaseContainerInterface.java"),
    Path("quickstep/src/com/android/quickstep/FallbackActivityInterface.java"),
    Path("quickstep/src/com/android/quickstep/RecentsActivity.java"),
    Path("quickstep/src/com/android/quickstep/views/RecentsViewContainer.java"),
    Path("quickstep/src/com/android/quickstep/OverviewComponentObserver.java"),
    Path("quickstep/src/com/android/quickstep/TouchInteractionService.java"),
    Path("quickstep/src/com/android/quickstep/util/ContextInitListener.java"),
    Path("quickstep/src/com/android/quickstep/util/ActivityPreloadUtil.kt"),
    Path("quickstep/src/com/android/quickstep/OverviewCommandHelper.kt"),
)

EXPECTED_PATCH_CHANGED_COUNTS = (54, 135, 280, 9)
REQUIRED_PATCH_MARKERS = (
    b"preloadOverviewForTISConfigChange",
    b"forConfigChange",
    b"RECENTS_RECREATE_CONFIG_BITS",
    b"runWhenRecentsConfigurationReady",
    b"removeConfigurationReadyCallback",
    b"refreshRecentsConfigurationReadiness",
    b"mRecentsConfigurationReadinessGeneration",
    b"desiredConfiguration",
    b"currentConfiguration",
    b"listenerRegistered",
    b"callbackCount",
    b"configurationForegroundRequested",
    b"handleRecentsAnimationStart",
    b"currentContainer.isStarted()",
    b"BaseActivity.EVENT_STARTED",
    b"startedCallbackRegistered",
    b"changingConfigurations",
    b"handlerPreserved",
    b"TaskAnimationManager has requested the RecentsActivity foreground transition",
    b"ActivityPreloadUtil deliberately does not force a visible/top-running target.",
)
FORBIDDEN_PATCH_MARKERS = (
    b"AndroidManifest.xml",
    b"android:configChanges",
    b"|density",
    b"|fontScale",
    b"OverviewActionsView",
    b"IconAppChipView",
    b"RecentsView.java",
)


class PatchError(RuntimeError):
    """Raised when the pinned Quickstep source contract cannot be met."""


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


def patch_command(root: Path, patch_path: Path, *, dry_run: bool) -> None:
    command = [
        "patch",
        "--batch",
        "--forward",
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
        raise PatchError(
            f"Quickstep config-preload/readiness patch {phase} failed: {output[-4000:]}"
        )


def state_for(path: Path, expected: Mapping[str, str]) -> str:
    """Return the only accepted source state: ``base`` or ``patched``."""
    require_regular(path, "Quickstep source")
    actual = sha256_bytes(path.read_bytes())
    if actual == expected["before"]:
        return "base"
    if actual == expected["after"]:
        return "patched"
    raise PatchError(
        f"Quickstep source has an unknown working-tree hash for {path}: {actual}; "
        f"expected {expected['before']} or {expected['after']}"
    )


def source_state(launcher_root: Path) -> str:
    """Require all V8 files to be one uniformly reviewed state."""
    actuals: list[str] = []
    for spec in SOURCE_FILES:
        path = launcher_root / spec["path"]
        require_regular(path, "Quickstep source")
        actuals.append(sha256_bytes(path.read_bytes()))

    before = [spec["before_sha256"] for spec in SOURCE_FILES]
    after = [spec["after_sha256"] for spec in SOURCE_FILES]
    accepted = {
        "base": before,
        "v4": list(V4_SOURCE_AFTER_SHA256) + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v5": list(V5_SOURCE_AFTER_SHA256) + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v6_legacy": list(V6_LEGACY_SOURCE_AFTER_SHA256)
            + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v7": list(V7_SOURCE_AFTER_SHA256),
        "patched": after,
    }
    for state, expected in accepted.items():
        if actuals == expected:
            return state

    historical = {
        "v4": list(V4_SOURCE_AFTER_SHA256) + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v5": list(V5_SOURCE_AFTER_SHA256) + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v6_legacy": list(V6_LEGACY_SOURCE_AFTER_SHA256)
            + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
    }
    expected_by_file = [
        {
            "path": str(spec["path"]),
            "observed": observed,
            "base": spec["before_sha256"],
            "v4": historical["v4"][index],
            "v5": historical["v5"][index],
            "v6_legacy": historical["v6_legacy"][index],
            "v7": V7_SOURCE_AFTER_SHA256[index],
            "v8": spec["after_sha256"],
        }
        for index, (spec, observed) in enumerate(zip(SOURCE_FILES, actuals))
    ]
    raise PatchError(
        "Quickstep source files are not one uniformly reviewed state "
        "(base, V4, V5, V6, V7, or V8): "
        f"{expected_by_file}"
    )


def verify_after_sources(launcher_root: Path) -> None:
    for spec in SOURCE_FILES:
        source_path = launcher_root / spec["path"]
        require_regular(source_path, "patched Quickstep source")
        observed = sha256_bytes(source_path.read_bytes())
        if observed != spec["after_sha256"]:
            raise PatchError(
                f"Quickstep source hash after v8 patch does not match {spec['path']}: "
                f"{observed}; expected {spec['after_sha256']}"
            )


def resolve_patch_path(
    aosp_root: Path, supplied: Path | None, relative: Path, description: str
) -> Path:
    candidates: list[Path] = []
    if supplied is not None:
        candidate = supplied.expanduser()
        if candidate.is_symlink():
            raise PatchError(f"{description} is symlinked: {candidate}")
        candidates.append(candidate.resolve())
    candidates.extend(
        [
            aosp_root / relative,
            Path(__file__).resolve().parents[2] / relative,
        ]
    )
    for candidate in candidates:
        if candidate.is_symlink():
            continue
        if candidate.exists():
            require_regular(candidate, description)
            return candidate
    raise PatchError(f"{description} was not found")


def git_blob_bytes(project: Path, revision: str, relative: Path) -> bytes:
    try:
        result = subprocess.run(
            ["git", "-C", str(project), "show", f"{revision}:{relative}"],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        output = getattr(error, "stderr", b"") or b""
        raise PatchError(
            f"git show failed for {relative}: {output.decode('utf-8', 'replace').strip() or error}"
        ) from error
    return result.stdout


def build_migration_patch(
    launcher_root: Path,
    patch_path: Path,
    predecessor_state: str,
) -> Path:
    """Build a deterministic V4/V5/V6/V7->V8 delta from pinned git preimages.

    The checked-in patch remains the full base->V8 contract. When an AOSP
    checkout already contains an exact reviewed V4 or historical V5 postimage,
    derive the migration delta in a temporary tree and apply it with the same
    zero-fuzz policy.
    """
    expected_predecessor = {
        "v4": list(V4_SOURCE_AFTER_SHA256) + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v5": list(V5_SOURCE_AFTER_SHA256) + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v6_legacy": list(V6_LEGACY_SOURCE_AFTER_SHA256)
            + [ABS_SWIPE_UP_HANDLER_BASE_SHA256],
        "v7": list(V7_SOURCE_AFTER_SHA256),
    }.get(predecessor_state)
    if expected_predecessor is None:
        raise PatchError(f"unsupported Quickstep migration predecessor: {predecessor_state}")
    for index, spec in enumerate(SOURCE_FILES):
        source_path = launcher_root / spec["path"]
        require_regular(source_path, f"Quickstep {predecessor_state.upper()} migration source")
        observed = sha256_bytes(source_path.read_bytes())
        if observed != expected_predecessor[index]:
            raise PatchError(
                f"Quickstep {predecessor_state.upper()} migration source is not the uniform "
                f"reviewed postimage for {spec['path']}: {observed}; expected "
                f"{expected_predecessor[index]}"
            )

    product_root = Path(__file__).resolve().parents[2]
    hidden_patch = product_root / HIDDEN_NAVIGATION_PATCH_RELATIVE
    require_regular(hidden_patch, "required hidden-navigation source patch")
    observed_hidden_patch = sha256_bytes(hidden_patch.read_bytes())
    if observed_hidden_patch != HIDDEN_NAVIGATION_PATCH_SHA256:
        raise PatchError(
            "required hidden-navigation source patch hash changed: "
            f"{observed_hidden_patch}; expected {HIDDEN_NAVIGATION_PATCH_SHA256}"
        )

    with tempfile.TemporaryDirectory(prefix="quickstep-v8-migration-") as directory:
        root = Path(directory)
        for spec in SOURCE_FILES:
            relative = spec["path"]
            destination = root / LAUNCHER_PROJECT / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(git_blob_bytes(launcher_root, "HEAD", relative))

        # The V8 patch is based on the hidden-navigation postimage. A real
        # checkout's git TIS blob is normally that patch's preimage, so compose
        # the prerequisite before applying V8. Every other hash is rejected.
        tis_path = root / LAUNCHER_PROJECT / SOURCE_RELATIVE
        tis_head_hash = sha256_bytes(tis_path.read_bytes())
        if tis_head_hash == HIDDEN_NAVIGATION_TIS_BEFORE_SHA256:
            patch_command(root, hidden_patch, dry_run=True)
            patch_command(root, hidden_patch, dry_run=False)
        elif tis_head_hash != HIDDEN_NAVIGATION_TIS_AFTER_SHA256:
            raise PatchError(
                "Quickstep migration git TIS blob is not the reviewed hidden-navigation "
                f"preimage/postimage: {tis_head_hash}; expected "
                f"{HIDDEN_NAVIGATION_TIS_BEFORE_SHA256} or {HIDDEN_NAVIGATION_TIS_AFTER_SHA256}"
            )

        # Verify the complete compositional preimage before applying V8. This
        # prevents permissive hunks from silently dropping the hidden guard.
        for spec in SOURCE_FILES:
            source_path = root / LAUNCHER_PROJECT / spec["path"]
            observed = sha256_bytes(source_path.read_bytes())
            if observed != spec["before_sha256"]:
                raise PatchError(
                    "Quickstep migration composition preimage changed for "
                    f"{spec['path']}: {observed}; expected {spec['before_sha256']}"
                )

        patch_command(root, patch_path, dry_run=True)
        patch_command(root, patch_path, dry_run=False)

        for spec in SOURCE_FILES:
            source_path = root / LAUNCHER_PROJECT / spec["path"]
            observed = sha256_bytes(source_path.read_bytes())
            if observed != spec["after_sha256"]:
                raise PatchError(
                    "Quickstep migration composition V8 postimage changed for "
                    f"{spec['path']}: {observed}; expected {spec['after_sha256']}"
                )

        # Generate the migration with Git's real unified-diff machinery from
        # the exact predecessor/postimage files. This preserves the source
        # paths and hunk context used by the checked-in patch and avoids a
        # hand-assembled or permissive migration delta.
        diff_root = root / "migration-git-source"
        diff_root.mkdir()
        for spec in SOURCE_FILES:
            relative = spec["path"]
            destination = diff_root / LAUNCHER_PROJECT / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes((launcher_root / relative).read_bytes())
        subprocess.run(
            ["git", "-C", str(diff_root), "init", "-q"],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        for key, value in (("user.email", "quickstep@example.invalid"), ("user.name", "Quickstep migration")):
            subprocess.run(
                ["git", "-C", str(diff_root), "config", key, value],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
        subprocess.run(
            ["git", "-C", str(diff_root), "add", str(LAUNCHER_PROJECT)],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        subprocess.run(
            ["git", "-C", str(diff_root), "commit", "-qm", "reviewed predecessor"],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        for spec in SOURCE_FILES:
            relative = spec["path"]
            source_path = diff_root / LAUNCHER_PROJECT / relative
            target_path = root / LAUNCHER_PROJECT / relative
            source_path.write_bytes(target_path.read_bytes())

        fd, raw_path = tempfile.mkstemp(
            prefix="quickstep-v8-migration-", suffix=".patch"
        )
        migration = Path(raw_path)
        try:
            with os.fdopen(fd, "wb") as stream:
                for spec in SOURCE_FILES:
                    result = subprocess.run(
                        [
                            "git",
                            "-C",
                            str(diff_root),
                            "diff",
                            "--no-ext-diff",
                            "--no-color",
                            "--binary",
                            "--",
                            str(LAUNCHER_PROJECT / spec["path"]),
                        ],
                        check=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                    )
                    stream.write(result.stdout)
        except Exception:
            migration.unlink(missing_ok=True)
            raise
        return migration


def validate_previous_receipt(previous_report: Path) -> dict[str, object]:
    """Validate the hidden-navigation receipt that owns the TIS preimage.

    V8 is compositional: its TouchInteractionService hunk is based on the
    hidden-navigation postimage. Requiring the actual preceding helper receipt
    makes that composition explicit and prevents a clean-source reset from
    silently producing a source state that only looks complete. The receipt
    intentionally contains no V8 hash, so the two receipt roles do not
    form a circular digest dependency.
    """
    report = previous_report.expanduser()
    require_regular(report, "required hidden-navigation patch receipt")
    try:
        value = json.loads(report.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PatchError(
            f"required hidden-navigation patch receipt is invalid JSON: {report}: {error}"
        ) from error
    if not isinstance(value, dict):
        raise PatchError("required hidden-navigation patch receipt must be a JSON object")
    if set(value) != set(HIDDEN_NAVIGATION_RECEIPT_KEYS):
        raise PatchError(
            "required hidden-navigation patch receipt has unexpected fields: "
            f"{sorted(value)}"
        )

    expected = {
        "schema": HIDDEN_NAVIGATION_RECEIPT_SCHEMA,
        "aosp_tag": AOSP_TAG,
        "source_project": str(LAUNCHER_PROJECT),
        "source_project_revision": LAUNCHER_PROJECT_REVISION,
        "source_project_tag_object": LAUNCHER_PROJECT_TAG_OBJECT,
        "source_file": str(LAUNCHER_PROJECT / SOURCE_RELATIVE),
        "source_blob_sha1": SOURCE_BLOB_SHA1,
        "source_before_sha256": HIDDEN_NAVIGATION_TIS_BEFORE_SHA256,
        "source_after_sha256": HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
        "patch": {
            "path": str(HIDDEN_NAVIGATION_PATCH_RELATIVE),
            "sha256": HIDDEN_NAVIGATION_PATCH_SHA256,
        },
        "runtime_verified": False,
    }
    status = value.get("status")
    if status not in {"applied", "already_applied"}:
        raise PatchError(
            "required hidden-navigation patch receipt status is not applied: "
            f"{status!r}"
        )
    expected["status"] = status
    for key, expected_value in expected.items():
        if value.get(key) != expected_value:
            raise PatchError(
                "required hidden-navigation patch receipt field changed: "
                f"{key}={value.get(key)!r}; expected {expected_value!r}"
            )
    return value


def validate_legacy_v6_record(product_root: Path) -> dict[str, object]:
    """Require the exact superseded v6 postimages before incremental migration."""
    path = product_root / V6_LEGACY_RECORD_RELATIVE
    require_regular(path, "Quickstep v6 legacy migration record")
    observed = sha256_bytes(path.read_bytes())
    if observed != V6_LEGACY_RECORD_SHA256:
        raise PatchError(
            "Quickstep v6 legacy migration record hash changed: "
            f"{observed}; expected {V6_LEGACY_RECORD_SHA256}"
        )
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PatchError(
            f"Quickstep v6 legacy migration record is invalid JSON: {path}: {error}"
        ) from error
    expected = {
        "schema": V6_LEGACY_RECORD_SCHEMA,
        "status": "superseded",
        "source_contract": "v6-postimage-retained-only-for-migration",
        "source_project": str(LAUNCHER_PROJECT),
        "source_project_revision": LAUNCHER_PROJECT_REVISION,
        "source_project_tag_object": LAUNCHER_PROJECT_TAG_OBJECT,
        "source_files": [
            {
                "path": str(LAUNCHER_PROJECT / spec["path"]),
                "before_sha256": spec["before_sha256"],
                "after_sha256": V6_LEGACY_SOURCE_AFTER_SHA256[index],
            }
            for index, spec in enumerate(SOURCE_FILES[:-1])
        ],
        "patch": {
            "path": str(PATCH_RELATIVE),
            "sha256": V6_LEGACY_PATCH_SHA256,
        },
        "helper": {
            "path": str(Path("GuestOS/navigation/apply-quickstep-config-preload-readiness.py")),
            "sha256": V6_LEGACY_HELPER_SHA256,
        },
        "provenance": {
            "path": str(PROVENANCE_RELATIVE),
            "sha256": V6_LEGACY_PROVENANCE_SHA256,
        },
        "lifecycle_boundary": "RecentsActivity.recreate",
        "runtime_verified": False,
    }
    if record != expected:
        raise PatchError("Quickstep v6 legacy migration record fields changed")
    return record


def validate_hidden_navigation_composition(
    product_root: Path, launcher_root: Path, previous_report: Path
) -> dict[str, object]:
    previous_receipt = validate_previous_receipt(previous_report)
    hidden_helper = product_root / HIDDEN_NAVIGATION_HELPER_RELATIVE
    require_regular(hidden_helper, "required hidden-navigation source helper")
    observed_helper = sha256_bytes(hidden_helper.read_bytes())
    if observed_helper != HIDDEN_NAVIGATION_HELPER_SHA256:
        raise PatchError(
            "required hidden-navigation helper hash changed: "
            f"{observed_helper}; expected {HIDDEN_NAVIGATION_HELPER_SHA256}"
        )

    hidden_patch = product_root / HIDDEN_NAVIGATION_PATCH_RELATIVE
    require_regular(hidden_patch, "required hidden-navigation source patch")
    observed_patch = sha256_bytes(hidden_patch.read_bytes())
    if observed_patch != HIDDEN_NAVIGATION_PATCH_SHA256:
        raise PatchError(
            "required hidden-navigation patch hash changed: "
            f"{observed_patch}; expected {HIDDEN_NAVIGATION_PATCH_SHA256}"
        )

    tis_path = launcher_root / SOURCE_RELATIVE
    observed_tis = sha256_bytes(tis_path.read_bytes())
    # A resumed V4/V5 checkout has the reviewed hidden-navigation guard plus
    # an exact readiness postimage. Its hash is accepted here only because the
    # receipt above has already bound the hidden prerequisite; an arbitrary
    # local hash remains rejected.
    if observed_tis not in (
        HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
        V4_SOURCE_AFTER_SHA256[-1],
        V5_SOURCE_AFTER_SHA256[-1],
        V6_LEGACY_SOURCE_AFTER_SHA256[-1],
        V7_SOURCE_AFTER_SHA256[2],
        SOURCE_AFTER_SHA256,
    ):
        raise PatchError(
            "TouchInteractionService is not at the required hidden-navigation "
            "composition state: "
            f"{observed_tis}; expected hidden-only {HIDDEN_NAVIGATION_TIS_AFTER_SHA256} "
            f", reviewed v4 {V4_SOURCE_AFTER_SHA256[-1]}, reviewed v5 "
            f"{V5_SOURCE_AFTER_SHA256[-1]}, legacy v6 {V6_LEGACY_SOURCE_AFTER_SHA256[-1]}, "
            f"reviewed v7 {V7_SOURCE_AFTER_SHA256[2]}, or v8 combined {SOURCE_AFTER_SHA256}"
        )
    return previous_receipt


def validate_patch_shape(patch_bytes: bytes) -> None:
    """Reject a patch that changes files or policy outside the reviewed v8 scope."""
    try:
        text = patch_bytes.decode("utf-8")
    except UnicodeDecodeError as error:
        raise PatchError(f"Quickstep v8 source patch is not UTF-8: {error}") from error

    for marker in REQUIRED_PATCH_MARKERS:
        if marker not in patch_bytes:
            raise PatchError(f"Quickstep v8 source patch is missing marker {marker!r}")
    for marker in FORBIDDEN_PATCH_MARKERS:
        if marker in patch_bytes:
            raise PatchError(
                f"Quickstep v8 source patch contains retired or out-of-scope marker {marker!r}"
            )

    paths: list[str] = []
    for line in text.splitlines():
        if line.startswith("--- ") or line.startswith("+++ "):
            paths.append(line[4:].split("\t", 1)[0])
    expected_paths: list[str] = []
    for spec in SOURCE_FILES:
        relative = f"packages/apps/Launcher3/{spec['path']}"
        expected_paths.extend((f"a/{relative}", f"b/{relative}"))
    if paths != expected_paths:
        raise PatchError(
            "Quickstep v8 source patch must contain exactly the four reviewed files: "
            f"expected {expected_paths}, observed {paths}"
        )

    changed_counts: list[int] = []
    in_file = False
    count = 0
    for line in text.splitlines():
        if line.startswith("--- "):
            if in_file:
                changed_counts.append(count)
            in_file = True
            count = 0
        elif in_file and (
            (line.startswith("-") and not line.startswith("---"))
            or (line.startswith("+") and not line.startswith("+++"))
        ):
            count += 1
    if in_file:
        changed_counts.append(count)
    if tuple(changed_counts) != EXPECTED_PATCH_CHANGED_COUNTS:
        raise PatchError(
            "Quickstep v8 changed-line counts drifted: "
            f"expected {EXPECTED_PATCH_CHANGED_COUNTS}, observed {tuple(changed_counts)}"
        )


def expected_provenance() -> dict[str, object]:
    source_files = [
        {
            "path": str(LAUNCHER_PROJECT / spec["path"]),
            "blob_sha1": spec["blob_sha1"],
            "before_sha256": spec["before_sha256"],
            "after_sha256": spec["after_sha256"],
        }
        for spec in SOURCE_FILES
    ]
    return {
        "schema": PROVENANCE_SCHEMA,
        "aosp_tag": AOSP_TAG,
        "source_project": str(LAUNCHER_PROJECT),
        "source_project_revision": LAUNCHER_PROJECT_REVISION,
        "source_project_tag_object": LAUNCHER_PROJECT_TAG_OBJECT,
        "source_file": str(LAUNCHER_PROJECT / SOURCE_RELATIVE),
        "source_blob_sha1": SOURCE_BLOB_SHA1,
        "source_before_sha256": SOURCE_BEFORE_SHA256,
        "source_after_sha256": SOURCE_AFTER_SHA256,
        "source_files": source_files,
        "patch": {"path": str(PATCH_RELATIVE), "sha256": PATCH_SHA256},
        "composition": {
            "required_previous_helper": {
                "path": str(HIDDEN_NAVIGATION_HELPER_RELATIVE),
                "sha256": HIDDEN_NAVIGATION_HELPER_SHA256,
            },
            "required_previous_patch": {
                "path": str(HIDDEN_NAVIGATION_PATCH_RELATIVE),
                "sha256": HIDDEN_NAVIGATION_PATCH_SHA256,
            },
            "required_previous_source": {
                "path": str(LAUNCHER_PROJECT / SOURCE_RELATIVE),
                "sha256": HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
            },
            "required_previous_receipt": {
                "schema": HIDDEN_NAVIGATION_RECEIPT_SCHEMA,
                "keys": list(HIDDEN_NAVIGATION_RECEIPT_KEYS),
                "status": ["applied", "already_applied"],
                "source_after_sha256": HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
                "runtime_verified": False,
                "explicit_argument": "--previous-report",
                "dynamic_report_hash_not_pinned": True,
            },
            "combined_source_after_sha256": SOURCE_AFTER_SHA256,
            "build_sequence": [
                "apply-quickstep-hidden-navigation.py",
                "apply-quickstep-config-preload-readiness.py",
            ],
            "clean_source_reset_forbidden": True,
        },
        "legacy_v6": {
            "source_after_sha256": list(V6_LEGACY_SOURCE_AFTER_SHA256),
            "patch_sha256": V6_LEGACY_PATCH_SHA256,
            "provenance_sha256": V6_LEGACY_PROVENANCE_SHA256,
            "helper_sha256": V6_LEGACY_HELPER_SHA256,
            "record": str(V6_LEGACY_RECORD_RELATIVE),
        },
        "config_change_preload": {
            "activity": "com.android.quickstep.RecentsActivity",
            "configuration_bits_hex": {
                "density": "0x1000",
                "fontScale": "0x40000000",
            },
            "preload_entrypoint": "ActivityPreloadUtil.preloadOverviewForTISConfigChange",
            "trigger": "RecentsActivity with unhandled CONFIG_DENSITY or CONFIG_FONT_SCALE",
            "existing_preload_guards_preserved": [
                "user_unlocked",
                "device_state_user_unlocked",
                "restore_pending",
                "setup_in_progress",
                "UI_HELPER_EXECUTOR",
            ],
            "first_boot_home_overview_gate": {
                "bypass": "only dedicated unhandled density/font-scale TIS path",
                "initialization_and_suw_paths_preserved": True,
            },
            "old_container_ignored": False,
            "new_container_required": True,
            "replacement_container_started_required": True,
            "same_container_is_never_ready": True,
            "matching_configuration_required": True,
            "direct_state_recheck": True,
            "configuration_recreation_preserves_animation_handler": True,
            "ordinary_destroy_invalidates_animation_handler": True,
            "destroy_classification_log": (
                "AbsSwipeUpHandler changingConfigurations/handlerPreserved"
            ),
            "rapid_configuration_updates_retarget_pending": True,
            "framework_cached_process_skip_masked": False,
            "replacement_started_event": (
                "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)"
            ),
            "started_recents_lifecycle_boundary": (
                "TaskAnimationManager.startRecentsAnimation"
                " -> SystemUiProxy.startRecentsTransition"
            ),
            "stopped_recents_lifecycle_boundary": (
                "ActivityPreloadUtil.preloadOverviewForTISConfigChange"
                " -> ActivityManagerWrapper.preloadRecentsActivity"
            ),
            "user_overview_foreground_request": (
                "OverviewCommandHelper.startRecentsTransitionWithEndTarget"
                " -> TaskAnimationManager.startRecentsAnimation"
                " -> SystemUiProxy.startRecentsTransition"
            ),
            "preload_acknowledgement": "none; native API is a void binder call",
        },
        "readiness_gate": {
            "activity_creation_source": "ContextTracker via ContextInitListener",
            "replacement_started_event": (
                "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)"
            ),
            "pending_command_source": "OverviewCommandHelper.executeWhenRecentsIsNotVisible",
            "old_container_identity_ignored": False,
            "new_container_identity_required": True,
            "replacement_container_started_required": True,
            "same_container_is_never_ready": True,
            "expected_density_font_scale_required": True,
            "direct_state_recheck": True,
            "configuration_recreation_preserves_animation_handler": True,
            "ordinary_destroy_invalidates_animation_handler": True,
            "rapid_configuration_updates_retarget_pending": True,
            "generation_diagnostics": True,
            "existing_command_timeout_ms": 5000,
            "existing_command_cancellation_removes_callback": True,
            "arbitrary_delay_poll_retry": False,
            "runtime_process_cache_skip_requires_runtime_diagnosis": True,
            "pending_overview_command_uses_native_foreground_request": True,
            "native_foreground_request_waits_for_latest_generation": True,
            "blind_recents_activity_recreate": False,
        },
        "existing_lifecycle_path": [str(path) for path in EXISTING_LIFECYCLE_PATH],
        "runtime_verified": False,
    }


def validate_provenance(product_root: Path) -> None:
    path = product_root / PROVENANCE_RELATIVE
    require_regular(path, "Quickstep v8 provenance")
    observed_hash = sha256_bytes(path.read_bytes())
    if observed_hash != PROVENANCE_SHA256:
        raise PatchError(
            f"Quickstep v8 provenance hash changed: {observed_hash}; "
            f"expected {PROVENANCE_SHA256}"
        )
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise PatchError(f"Quickstep v8 provenance is invalid JSON: {error}") from error
    if record != expected_provenance():
        raise PatchError("Quickstep v8 provenance fields do not match the pinned source contract")


def write_report(report_path: Path, record: dict[str, object]) -> None:
    if report_path.is_symlink() or (report_path.exists() and not report_path.is_file()):
        raise PatchError(f"refusing non-regular Quickstep v8 report: {report_path}")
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


def make_record(
    status: str,
    revision: str,
    previous_report: Path | None = None,
    previous_receipt: Mapping[str, object] | None = None,
) -> dict[str, object]:
    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(LAUNCHER_PROJECT),
        "source_project_revision": revision,
        "source_project_tag_object": LAUNCHER_PROJECT_TAG_OBJECT,
        "source_file": str(LAUNCHER_PROJECT / SOURCE_RELATIVE),
        "source_blob_sha1": SOURCE_BLOB_SHA1,
        "source_before_sha256": SOURCE_BEFORE_SHA256,
        "source_after_sha256": SOURCE_AFTER_SHA256,
        "source_files": [
            {
                "path": str(LAUNCHER_PROJECT / spec["path"]),
                "blob_sha1": spec["blob_sha1"],
                "before_sha256": spec["before_sha256"],
                "after_sha256": spec["after_sha256"],
            }
            for spec in SOURCE_FILES
        ],
        "patch": {"path": str(PATCH_RELATIVE), "sha256": PATCH_SHA256},
        "provenance": {
            "path": str(PROVENANCE_RELATIVE),
            "sha256": PROVENANCE_SHA256,
        },
        "composition": {
            "required_previous_helper": {
                "path": str(HIDDEN_NAVIGATION_HELPER_RELATIVE),
                "sha256": HIDDEN_NAVIGATION_HELPER_SHA256,
            },
            "required_previous_patch": {
                "path": str(HIDDEN_NAVIGATION_PATCH_RELATIVE),
                "sha256": HIDDEN_NAVIGATION_PATCH_SHA256,
            },
            "required_previous_source_sha256": HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
            "required_previous_receipt": {
                "schema": HIDDEN_NAVIGATION_RECEIPT_SCHEMA,
                "keys": list(HIDDEN_NAVIGATION_RECEIPT_KEYS),
                "status": ["applied", "already_applied"],
                "source_after_sha256": HIDDEN_NAVIGATION_TIS_AFTER_SHA256,
                "runtime_verified": False,
                "explicit_argument": "--previous-report",
                "dynamic_report_hash_not_pinned": True,
            },
            "combined_source_after_sha256": SOURCE_AFTER_SHA256,
        },
        "scope": {
            "dedicated_config_preload_path": "only unhandled density/font-scale RecentsActivity path",
            "boot_home_overview_gate_preserved_outside_config_path": True,
            "readiness_callback": "ContextTracker reports a different RecentsActivity container with matching density/fontScale",
            "replacement_started_event": (
                "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)"
            ),
            "replacement_container_started_required": True,
            "same_container_is_never_ready": True,
            "direct_state_recheck": True,
            "configuration_recreation_preserves_animation_handler": True,
            "ordinary_destroy_invalidates_animation_handler": True,
            "destroy_classification_log": (
                "AbsSwipeUpHandler changingConfigurations/handlerPreserved"
            ),
            "rapid_configuration_updates_retarget_pending": True,
            "generation_diagnostics": True,
            "existing_command_timeout_ms": 5000,
            "arbitrary_delay_poll_retry": False,
            "runtime_cached_process_behavior_masked": False,
            "runtime_mutation_or_tested": False,
            "pending_overview_command_uses_native_foreground_request": True,
            "native_foreground_request_waits_for_latest_generation": True,
            "blind_recents_activity_recreate": False,
            "existing_lifecycle_path": [str(path) for path in EXISTING_LIFECYCLE_PATH],
        },
        "runtime_verified": False,
    }
    if previous_report is not None and previous_receipt is not None:
        report = previous_report.expanduser().resolve()
        record["previous_receipt"] = {
            "schema": previous_receipt["schema"],
            "status": previous_receipt["status"],
            "source_after_sha256": previous_receipt["source_after_sha256"],
            "sha256": sha256_bytes(report.read_bytes()),
        }
    return record


def apply_patch(
    aosp_root: Path,
    report_path: Path,
    *,
    dry_run: bool = False,
    supplied_patch_path: Path | None = None,
    previous_report: Path | None = None,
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
    for spec in SOURCE_FILES:
        relative = spec["path"]
        observed_blob = run_git(launcher_root, "rev-parse", f"HEAD:{relative}")
        if observed_blob != spec["blob_sha1"]:
            raise PatchError(
                f"Quickstep baseline blob drifted for {relative}: {observed_blob}; "
                f"expected {spec['blob_sha1']}"
            )
    for relative in EXISTING_LIFECYCLE_PATH:
        run_git(launcher_root, "cat-file", "-e", f"HEAD:{relative}")

    product_root = Path(__file__).resolve().parents[2]
    validate_legacy_v6_record(product_root)
    if previous_report is None:
        raise PatchError("--previous-report is required for compositional V8 application")
    previous_receipt = validate_hidden_navigation_composition(
        product_root, launcher_root, previous_report
    )
    patch_path = resolve_patch_path(
        root, supplied_patch_path, PATCH_RELATIVE, "Quickstep v8 source patch"
    )
    patch_bytes = patch_path.read_bytes()
    observed_patch_sha256 = sha256_bytes(patch_bytes)
    if observed_patch_sha256 != PATCH_SHA256:
        raise PatchError(
            f"Quickstep v8 source patch hash changed: {observed_patch_sha256}; "
            f"expected {PATCH_SHA256}"
        )
    validate_patch_shape(patch_bytes)
    validate_provenance(product_root)
    state = source_state(launcher_root)
    if state in {"base", "v4", "v5", "v6_legacy", "v7"}:
        if state == "base":
            selected_patch = patch_path
        else:
            selected_patch = build_migration_patch(launcher_root, patch_path, state)
        try:
            patch_command(root, selected_patch, dry_run=True)
            if dry_run:
                record = make_record(
                    "dry_run", revision, previous_report, previous_receipt
                )
                write_report(report_path, record)
                return record
            patch_command(root, selected_patch, dry_run=False)
        finally:
            if state in {"v4", "v5", "v6_legacy", "v7"}:
                selected_patch.unlink(missing_ok=True)
    elif dry_run:
        record = make_record(
            "already_applied", revision, previous_report, previous_receipt
        )
        write_report(report_path, record)
        return record

    verify_after_sources(launcher_root)
    record = make_record(
        "already_applied" if state == "patched" else "applied",
        revision,
        previous_report,
        previous_receipt,
    )
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--patch", type=Path)
    parser.add_argument(
        "--previous-report",
        required=True,
        type=Path,
        help="receipt from apply-quickstep-hidden-navigation.py",
    )
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    try:
        record = apply_patch(
            args.aosp_root.resolve(),
            args.report,
            dry_run=args.dry_run,
            supplied_patch_path=args.patch,
            previous_report=args.previous_report,
        )
    except (PatchError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"quickstep-config-preload-readiness: error: {error}") from error
    print(json.dumps(record, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
