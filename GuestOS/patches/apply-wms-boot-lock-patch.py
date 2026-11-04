#!/usr/bin/env python3
"""Apply and attest the Android 16 r4 WindowManager boot-lock split.

``SurfaceControl.bootFinished()`` is a synchronous binder/native call.  The
r4 WindowManager implementation called it while holding ``mGlobalLock``;
SurfaceFlinger initialization could then block unrelated window transactions
for the duration of that call.  This helper applies the narrow WMS change that
keeps the boot preconditions and completion state under ``mGlobalLock``,
releases the lock for the synchronous call, and serializes concurrent callers
with a guarded in-progress gate.

The helper accepts only the pinned Android 16 r4 frameworks/base revision and
one exact source before/after pair.  It applies the unified patch with zero
fuzz, rejects all other source states, writes an atomic receipt, and never
claims a build or runtime result.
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
SOURCE_PROJECT = Path("frameworks/base")
SOURCE_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
SOURCE_FILE = Path("services/core/java/com/android/server/wm/WindowManagerService.java")
SOURCE_BLOB_SHA1 = "686a2208a14ea8c52697a9cc6185d727150aba4b"
SOURCE_BEFORE_SHA256 = "a4f3890b225a6a1d5b6376d659caf353f55c37549185413ab2ce90f9009f1c4e"
SOURCE_AFTER_SHA256 = "0efe9616350e71c57a03efc1ba7db95399bb71c08874a4967f02bf8273a70df1"

PATCH_RELATIVE = Path("GuestOS/patches/new0012-wms-boot-lock.patch")
PATCH_SHA256 = "1a133b7b66f80561efc7b0272e94dde2a8a2bbd16005891a2e4a5152a956dec6"
REPORT_SCHEMA = "meomeoplayer.wms-boot-lock-patch.v1"
PROVENANCE_RELATIVE = Path(
    "GuestOS/patches/new0012-wms-boot-lock.provenance.json"
)

SOURCE_RELATIVE = SOURCE_PROJECT / SOURCE_FILE
REQUIRED_PATCH_MARKERS = (
    b"+    @GuardedBy(\"mGlobalLock\")\n+    private boolean mBootFinishedInProgress;",
    b"+                if (mBootFinishedInProgress) {",
    b"+                            mGlobalLock.wait();",
    b"+                    retryAfterBootFinishedWait = true;",
    b"+            bootFinished = SurfaceControl.bootFinished();",
    b"+                mBootFinishedInProgress = false;",
    b"+                mGlobalLock.notifyAll();",
    b"+        } while (retryAfterBootFinishedWait);",
)
FORBIDDEN_PATCH_MARKERS = (
    b"Thread.sleep(",
    b"SystemClock.sleep(",
    b"wait(30 * 1000",
    b"mGlobalLock.wait(BOOT",
    b"disableInput",
    b"mDisplayEnabled = true;\n+                mBootFinishedInProgress = false;",
)


class PatchError(RuntimeError):
    """Raised when the reviewed source contract cannot be met."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def fail(message: str) -> None:
    raise PatchError(message)


def require_regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} is missing, not a regular file, or is a symlink: {path}")


def require_directory(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} is missing, not a directory, or is a symlink: {path}")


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
        fail(
            f"git {' '.join(arguments)} failed for {project}: "
            f"{output.strip() or error}"
        )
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
        fail(f"could not execute patch: {error}")
    if result.returncode:
        output = result.stdout.decode("utf-8", "replace").strip()
        phase = "dry-run" if dry_run else "application"
        fail(f"WMS boot-lock patch {phase} failed: {output[-4000:]}")


def state_for(source_path: Path) -> str:
    require_regular(source_path, "WindowManagerService source")
    actual = sha256(source_path)
    if actual == SOURCE_BEFORE_SHA256:
        return "base"
    if actual == SOURCE_AFTER_SHA256:
        return "patched"
    fail(
        "WindowManagerService has an unreviewed working-tree hash: "
        f"{actual}; expected {SOURCE_BEFORE_SHA256} or {SOURCE_AFTER_SHA256}"
    )


def validate_patch_shape(patch_path: Path) -> None:
    require_regular(patch_path, "WMS boot-lock patch")
    patch = patch_path.read_bytes()
    if sha256_bytes(patch) != PATCH_SHA256:
        fail("WMS boot-lock patch SHA-256 changed after the shell preflight")
    text = patch.decode("utf-8")
    if text.count("--- a/") != 1 or text.count("+++ b/") != 1:
        fail("WMS boot-lock patch must contain exactly one source file")
    if "--- a/" + str(SOURCE_RELATIVE) not in text:
        fail("WMS boot-lock patch targets an unexpected source path")
    if "+++ b/" + str(SOURCE_RELATIVE) not in text:
        fail("WMS boot-lock patch targets an unexpected destination path")
    for marker in REQUIRED_PATCH_MARKERS:
        if marker not in patch:
            fail(f"WMS boot-lock patch is missing required marker: {marker!r}")
    for marker in FORBIDDEN_PATCH_MARKERS:
        if marker in patch:
            fail(f"WMS boot-lock patch contains forbidden marker: {marker!r}")
    if patch.count(b"+            bootFinished = SurfaceControl.bootFinished();") != 1:
        fail("WMS boot-lock patch must add exactly one unlocked bootFinished call")
    if patch.count(b"mBootFinishedInProgress = true;") != 1:
        fail("WMS boot-lock patch must have exactly one gate acquisition")
    if patch.count(b"mGlobalLock.notifyAll();") != 2:
        fail("WMS boot-lock patch must notify both failure paths")


def validate_source_contract(source_path: Path) -> None:
    require_regular(source_path, "WindowManagerService source")
    source = source_path.read_text(encoding="utf-8")
    if "private boolean mBootFinishedInProgress;" not in source:
        fail("patched WMS source is missing the in-progress gate")
    if "final boolean bootFinished;" not in source:
        fail("patched WMS source is missing the two-phase result")
    if "bootFinished = SurfaceControl.bootFinished();" not in source:
        fail("patched WMS source does not call bootFinished in the unlocked phase")
    call_index = source.index("bootFinished = SurfaceControl.bootFinished();")
    before_call = source[source.rfind("private void performEnableScreen()", 0, call_index):call_index]
    if before_call.count("synchronized (mGlobalLock)") != 1:
        fail("bootFinished call is not separated from the initial lock phase")
    if "mGlobalLock.wait();" not in before_call:
        fail("concurrent boot callers do not wait on the guarded gate")
    if "retryAfterBootFinishedWait = true;" not in before_call:
        fail("a waiter does not re-evaluate boot preconditions after a failed attempt")
    if "} while (retryAfterBootFinishedWait);" not in before_call:
        fail("failed-attempt waiter retry is not bounded by the lock-phase loop")
    after_call = source[call_index:source.index("private boolean checkBootAnimationCompleteLocked()", call_index)]
    if after_call.count("mGlobalLock.notifyAll();") != 2:
        fail("patched WMS source does not clear and notify on both outcomes")
    if "catch (RuntimeException | Error e)" not in after_call:
        fail("SurfaceFlinger exceptions do not enter the gate cleanup path")
    if after_call.count("mBootFinishedInProgress = false;") != 2:
        fail("both the exception and result paths must clear the gate")
    completion_start = source.rfind(
        "synchronized (mGlobalLock) {",
        call_index,
        source.index("if (!bootFinished)", call_index),
    )
    if completion_start < 0:
        fail("patched WMS source is missing the locked completion phase")
    completion = source[completion_start:source.index(
        "private boolean checkBootAnimationCompleteLocked()", call_index
    )]
    for marker in (
        "EventLogTags.writeWmBootAnimationDone",
        "Trace.asyncTraceEnd",
        "mDisplayEnabled = true;",
        "mInputManagerCallback.setEventDispatchingLw",
    ):
        if marker not in completion:
            fail(f"patched WMS source lost completion marker: {marker}")
    ordered = (
        "bootFinished = SurfaceControl.bootFinished();",
        "EventLogTags.writeWmBootAnimationDone",
        "Trace.asyncTraceEnd",
        "mDisplayEnabled = true;",
        "mInputManagerCallback.setEventDispatchingLw",
    )
    positions = [source.index(marker, call_index) for marker in ordered]
    if positions != sorted(positions):
        fail("WMS boot completion order changed around the unlocked call")
    input_index = source.index("mInputManagerCallback.setEventDispatchingLw", call_index)
    gate_clear_index = source.index("mBootFinishedInProgress = false;", input_index)
    if input_index > gate_clear_index:
        fail("WMS gate is cleared before input dispatch is published")
    if "catch (InterruptedException e)" not in before_call:
        fail("interrupted gate wait is not handled")
    interrupted = before_call[before_call.index("catch (InterruptedException e)"):]
    if "Thread.currentThread().interrupt();" not in interrupted:
        fail("interrupted gate wait does not restore the interrupt status")
    if "return;" not in interrupted:
        fail("interrupted gate wait could retry in a busy loop")


def validate_existing_report(report_path: Path, expected_status: str) -> None:
    """Reject a stale or unrelated receipt instead of overwriting evidence."""
    if not report_path.exists():
        return
    require_regular(report_path, "existing WMS boot-lock receipt")
    try:
        value = json.loads(report_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        fail(f"existing WMS boot-lock receipt is invalid JSON: {error}")
    if not isinstance(value, dict):
        fail("existing WMS boot-lock receipt must be a JSON object")
    accepted_statuses = (
        {"applied"}
        if expected_status == "applied"
        else {"applied", "already_applied"}
    )
    observed_status = value.get("status")
    if observed_status not in accepted_statuses:
        fail(
            "existing WMS boot-lock receipt has an invalid status for the source state: "
            f"{observed_status!r}; expected one of {sorted(accepted_statuses)}"
        )
    expected = {
        "schema": REPORT_SCHEMA,
        "status": observed_status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SOURCE_PROJECT),
        "source_project_revision": SOURCE_PROJECT_REVISION,
        "source_file": str(SOURCE_RELATIVE),
        "source_blob_sha1": SOURCE_BLOB_SHA1,
        "source_before_sha256": SOURCE_BEFORE_SHA256,
        "source_after_sha256": SOURCE_AFTER_SHA256,
        "patch": {"path": str(PATCH_RELATIVE), "sha256": PATCH_SHA256},
        "runtime_verified": False,
    }
    for key, expected_value in expected.items():
        if value.get(key) != expected_value:
            fail(
                "existing WMS boot-lock receipt is not the reviewed receipt: "
                f"{key}={value.get(key)!r}; expected {expected_value!r}"
            )


def write_receipt(path: Path, record: dict[str, object]) -> None:
    if path.is_symlink():
        fail(f"refusing a symlink at receipt path: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", dir=path.parent, delete=False
    ) as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def make_record(status: str, patch_path: Path, source_path: Path) -> dict[str, object]:
    return {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SOURCE_PROJECT),
        "source_project_revision": SOURCE_PROJECT_REVISION,
        "source_file": str(SOURCE_RELATIVE),
        "source_blob_sha1": SOURCE_BLOB_SHA1,
        "source_before_sha256": SOURCE_BEFORE_SHA256,
        "source_after_sha256": SOURCE_AFTER_SHA256,
        "patch": {"path": str(PATCH_RELATIVE), "sha256": PATCH_SHA256},
        "runtime_verified": False,
        "observed_source_sha256": sha256(source_path),
        "patch_input": str(patch_path),
        "design": {
            "global_lock_held_during_surface_flinger_wait": False,
            "concurrent_callers": "guarded in-progress gate with wait/notify",
            "interrupted_wait": "restore interrupt and return without retrying",
            "failed_attempt_waiters": "re-enter the full locked precondition phase without recursion",
            "completion_order": [
                "bootFinished",
                "wm_boot_animation_done_event",
                "stop_bootanim_trace_end",
                "display_enabled",
                "input_dispatch_enabled",
                "activity_manager_boot_animation_complete",
                "policy_enable_screen_after_boot",
                "rotation_update",
                "transition_display_ready",
            ],
            "runtime_verified": False,
        },
    }


def expected_provenance(repo_root: Path) -> dict[str, object]:
    repo_root = repo_root.resolve()
    helper_path = Path(__file__).resolve()
    return {
        "schema": "meomeoplayer.wms-boot-lock-provenance.v1",
        "aosp_tag": AOSP_TAG,
        "source": {
            "project": str(SOURCE_PROJECT),
            "revision": SOURCE_PROJECT_REVISION,
            "file": str(SOURCE_RELATIVE),
            "blob_sha1": SOURCE_BLOB_SHA1,
            "before_sha256": SOURCE_BEFORE_SHA256,
            "after_sha256": SOURCE_AFTER_SHA256,
        },
        "artifact": {
            "patch": str(PATCH_RELATIVE),
            "patch_sha256": PATCH_SHA256,
            "helper": str(helper_path.relative_to(repo_root)),
            "helper_sha256": sha256(helper_path),
        },
        "design": {
            "two_phase_surface_flinger_call": True,
            "global_lock_held_during_surface_flinger_wait": False,
            "exactly_one_in_flight_boot_finished_call": True,
            "interrupted_wait_returns_and_restores_status": True,
            "failed_attempt_waiters_re_evaluate": True,
            "failure_clears_gate_and_notifies_waiters": True,
            "caller_outer_global_lock_required": False,
            "runtime_verified": False,
        },
        "receipt_contract": {
            "schema": REPORT_SCHEMA,
            "statuses": ["applied", "already_applied"],
            "runtime_verified": False,
            "source_states": {"applied": "patched", "already_applied": "patched"},
        },
        "verification": {
            "helper_structural_checks": "passed",
            "runtime_verified": False,
            "build_verified": False,
        },
    }


def validate_provenance(repo_root: Path) -> None:
    path = repo_root / PROVENANCE_RELATIVE
    require_regular(path, "WMS boot-lock provenance")
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        fail(f"WMS boot-lock provenance is invalid JSON: {error}")
    if record != expected_provenance(repo_root):
        fail("WMS boot-lock provenance does not match the reviewed helper and patch")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--patch", type=Path)
    parser.add_argument("--report", required=True, type=Path)
    args = parser.parse_args()

    aosp_root = args.aosp_root.expanduser()
    if aosp_root.is_symlink() or not aosp_root.is_dir():
        fail(f"AOSP root is not a directory or is a symlink: {aosp_root}")
    aosp_root = aosp_root.resolve()
    base_project = aosp_root / SOURCE_PROJECT
    require_directory(base_project, "frameworks/base source project")

    patch_path = (args.patch or (Path(__file__).resolve().parents[2] / PATCH_RELATIVE)).expanduser()
    if patch_path.is_symlink() or not patch_path.is_file():
        fail(f"WMS boot-lock patch is missing or symlinked: {patch_path}")
    patch_path = patch_path.resolve()
    report_path = args.report.expanduser()
    if report_path.is_symlink():
        fail(f"refusing a symlink at receipt path: {report_path}")
    report_path = report_path.resolve()

    validate_patch_shape(patch_path)
    revision = run_git(base_project, "rev-parse", "HEAD")
    if revision != SOURCE_PROJECT_REVISION:
        fail(
            f"frameworks/base source revision drifted: observed {revision}, "
            f"expected pinned Android 16 r4 revision {SOURCE_PROJECT_REVISION}"
        )

    source_path = base_project / SOURCE_FILE
    state = state_for(source_path)
    if state == "base":
        if report_path.exists():
            validate_existing_report(report_path, "applied")
        patch_command(base_project.parent.parent, patch_path, dry_run=True)
        patch_command(base_project.parent.parent, patch_path, dry_run=False)
        status = "applied"
    else:
        validate_existing_report(report_path, "already_applied")
        status = "already_applied"

    if state == "base":
        # The patch helper is intentionally checked after application as well;
        # a partially applied or altered source is never receipted.
        state = state_for(source_path)
    if state != "patched":
        fail(f"WMS boot-lock source did not reach the reviewed patched state: {state}")
    validate_source_contract(source_path)
    write_receipt(report_path, make_record(status, patch_path, source_path))
    print(f"status={status}")
    print(f"source_revision={revision}")
    print(f"source_before_sha256={SOURCE_BEFORE_SHA256}")
    print(f"source_after_sha256={SOURCE_AFTER_SHA256}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except PatchError as error:
        raise SystemExit(f"wms-boot-lock: {error}") from error
