#!/usr/bin/env python3
"""Offline contract tests for the Android 16 r4 WMS boot-lock patch.

The tests use a small source excerpt for the zero-fuzz application check. They
never access ADB, a guest, Gradle/Ninja, or a remote AOSP checkout.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


HERE = Path(__file__).resolve().parents[2]
HELPER_PATH = HERE / "GuestOS/patches/apply-wms-boot-lock-patch.py"
PATCH_PATH = HERE / "GuestOS/patches/new0012-wms-boot-lock.patch"
PROVENANCE_PATH = HERE / "GuestOS/patches/new0012-wms-boot-lock.provenance.json"

spec = importlib.util.spec_from_file_location("wms_boot_lock", HELPER_PATH)
if spec is None or spec.loader is None:  # pragma: no cover - import guard
    raise RuntimeError(f"could not import helper: {HELPER_PATH}")
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


# The fixture contains the exact r4 field and method context for both
# reviewed hunks, while remaining independent of a checkout at test time.
SYNTHETIC_BEFORE = """class WindowManagerService {
    boolean mDisplayReady;
    boolean mSafeMode;
    boolean mDisplayEnabled = false;
    boolean mSystemBooted = false;
    boolean mForceDisplayEnabled = false;
    boolean mShowingBootMessages = false;
    boolean mSystemReady = false;
    boolean mBootAnimationStopped = false;
    long mBootWaitForWindowsStartTime = -1;

    private void performEnableScreen() {
        synchronized (mGlobalLock) {
            ProtoLog.i(WM_DEBUG_BOOT, "performEnableScreen: mDisplayEnabled=%b"
                            + " mForceDisplayEnabled=%b" + " mShowingBootMessages=%b"
                            + " mSystemBooted=%b", mDisplayEnabled, mForceDisplayEnabled,
                    mShowingBootMessages, mSystemBooted);
            if (mDisplayEnabled) {
                return;
            }
            if (!mSystemBooted && !mShowingBootMessages) {
                return;
            }

            if (!mShowingBootMessages && !mPolicy.canDismissBootAnimation()) {
                return;
            }

            // Don't enable the screen until all existing windows have been drawn.
            if (!mForceDisplayEnabled) {
                if (mBootWaitForWindowsStartTime < 0) {
                    // First time we will start waiting for all windows to be drawn.
                    mBootWaitForWindowsStartTime = SystemClock.elapsedRealtime();
                }
                for (int i = mRoot.getChildCount() - 1; i >= 0; i--) {
                    if (mRoot.getChildAt(i).shouldWaitForSystemDecorWindowsOnBoot()) {
                        return;
                    }
                }
                long waitTime = SystemClock.elapsedRealtime() - mBootWaitForWindowsStartTime;
                mBootWaitForWindowsStartTime = -1;
                if (waitTime > 10) {
                    ProtoLog.i(WM_DEBUG_BOOT,
                            "performEnableScreen: Waited %dms for all windows to be drawn",
                            waitTime);
                }
            }

            if (!mBootAnimationStopped) {
                Trace.asyncTraceBegin(TRACE_TAG_WINDOW_MANAGER, "Stop bootanim", 0);
                // stop boot animation
                // formerly we would just kill the process, but we now ask it to exit so it
                // can choose where to stop the animation.
                SystemProperties.set("service.bootanim.exit", "1");
                mBootAnimationStopped = true;
            }

            if (!mForceDisplayEnabled && !checkBootAnimationCompleteLocked()) {
                ProtoLog.i(WM_DEBUG_BOOT, "performEnableScreen: Waiting for anim complete");
                return;
            }

            if (!SurfaceControl.bootFinished()) {
                ProtoLog.w(WM_ERROR, "performEnableScreen: bootFinished() failed.");
                return;
            }

            EventLogTags.writeWmBootAnimationDone(SystemClock.uptimeMillis());
            Trace.asyncTraceEnd(TRACE_TAG_WINDOW_MANAGER, "Stop bootanim", 0);
            mDisplayEnabled = true;
            ProtoLog.i(WM_DEBUG_SCREEN_ON, "******************** ENABLING SCREEN!");

            // Enable input dispatch.
            mInputManagerCallback.setEventDispatchingLw(mEventDispatchingEnabled);
        }

        try {
            mActivityManager.bootAnimationComplete();
        } catch (RemoteException e) {
        }

        mPolicy.enableScreenAfterBoot();

        // Make sure the last requested orientation has been applied.
        updateRotationUnchecked(false, false);

        synchronized (mGlobalLock) {
            mAtmService.getTransitionController().mIsWaitingForDisplayEnabled = false;
            ProtoLog.v(WmProtoLogGroups.WM_DEBUG_WINDOW_TRANSITIONS,
                    "Notified TransitionController that the display is ready.");
        }
    }

    private boolean checkBootAnimationCompleteLocked() {
        return true;
    }
}
""".encode()

# Keep the unified-diff line anchors and the three-line method pre-context
# realistic without checking in a 480 KiB AOSP source file.
SYNTHETIC_SOURCE = b"\n" * 702 + SYNTHETIC_BEFORE.replace(
    b"\n    private void performEnableScreen()",
    b"\n" + b"\n" * 3448 + b"    }\n\n    private void performEnableScreen()",
    1,
)


class WMSBootLockPatchTests(unittest.TestCase):
    def test_patch_shape_and_pinned_hashes(self) -> None:
        patch = PATCH_PATH.read_bytes()
        self.assertEqual(hashlib.sha256(patch).hexdigest(), helper.PATCH_SHA256)
        helper.validate_patch_shape(PATCH_PATH)
        self.assertEqual(helper.SOURCE_PROJECT_REVISION, "45034f0663f960d9ee5fb0a101a4732b71f6e2f4")
        self.assertEqual(len(helper.SOURCE_BEFORE_SHA256), 64)
        self.assertEqual(len(helper.SOURCE_AFTER_SHA256), 64)
        self.assertNotEqual(helper.SOURCE_BEFORE_SHA256, helper.SOURCE_AFTER_SHA256)

    def test_provenance_binds_helper_patch_source_and_false_runtime(self) -> None:
        helper.validate_provenance(HERE)
        record = json.loads(PROVENANCE_PATH.read_text(encoding="utf-8"))
        self.assertEqual(record, helper.expected_provenance(HERE))
        self.assertFalse(record["design"]["runtime_verified"])
        self.assertFalse(record["verification"]["runtime_verified"])
        self.assertEqual(
            record["source"]["revision"],
            "45034f0663f960d9ee5fb0a101a4732b71f6e2f4",
        )

    def test_zero_fuzz_application_and_repeat_rejection(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wms-boot-lock-") as raw:
            root = Path(raw)
            source = root / helper.SOURCE_RELATIVE
            source.parent.mkdir(parents=True)
            source.write_bytes(SYNTHETIC_SOURCE)

            before = source.read_bytes()
            helper.patch_command(root, PATCH_PATH, dry_run=True)
            self.assertEqual(source.read_bytes(), before)
            helper.patch_command(root, PATCH_PATH, dry_run=False)
            patched = source.read_bytes()
            self.assertNotEqual(patched, before)
            self.assertNotEqual(hashlib.sha256(patched).hexdigest(), helper.SOURCE_BEFORE_SHA256)
            helper.validate_source_contract(source)
            self.assertIn(b"mBootFinishedInProgress", source.read_bytes())

            with self.assertRaises(helper.PatchError):
                helper.patch_command(root, PATCH_PATH, dry_run=False)

    def test_interrupted_wait_returns_instead_of_retrying(self) -> None:
        source = PATCH_PATH.read_text(encoding="utf-8")
        self.assertIn("while (mBootFinishedInProgress)", source)
        self.assertIn("mGlobalLock.wait();", source)
        self.assertIn("catch (InterruptedException e)", source)
        self.assertIn("Thread.currentThread().interrupt();", source)
        self.assertIn("busy loop", source)
        self.assertNotIn("Thread.sleep(", source)
        self.assertNotIn("SystemClock.sleep(", source)
        self.assertIn("retryAfterBootFinishedWait = true;", source)
        self.assertIn("} while (retryAfterBootFinishedWait);", source)
        # The catch restores the flag and returns from performEnableScreen;
        # it does not loop with the interrupt status set.
        interrupted = source[source.index("catch (InterruptedException e)"):]
        self.assertLess(
            interrupted.index("Thread.currentThread().interrupt();"),
            interrupted.index("return;"),
        )

    def test_existing_receipt_is_fail_closed_when_stale(self) -> None:
        expected = {
            "schema": helper.REPORT_SCHEMA,
            "status": "already_applied",
            "aosp_tag": helper.AOSP_TAG,
            "source_project": str(helper.SOURCE_PROJECT),
            "source_project_revision": helper.SOURCE_PROJECT_REVISION,
            "source_file": str(helper.SOURCE_RELATIVE),
            "source_blob_sha1": helper.SOURCE_BLOB_SHA1,
            "source_before_sha256": helper.SOURCE_BEFORE_SHA256,
            "source_after_sha256": helper.SOURCE_AFTER_SHA256,
            "patch": {"path": str(helper.PATCH_RELATIVE), "sha256": helper.PATCH_SHA256},
            "runtime_verified": False,
        }
        with tempfile.TemporaryDirectory(prefix="wms-boot-receipt-") as raw:
            report = Path(raw) / "receipt.json"
            report.write_text(json.dumps(expected), encoding="utf-8")
            helper.validate_existing_report(report, "already_applied")
            expected["source_after_sha256"] = "0" * 64
            report.write_text(json.dumps(expected), encoding="utf-8")
            with self.assertRaises(helper.PatchError):
                helper.validate_existing_report(report, "already_applied")


if __name__ == "__main__":
    unittest.main()
