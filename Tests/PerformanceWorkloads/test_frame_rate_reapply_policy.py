#!/usr/bin/env python3
"""Offline tests for the bounded PerformanceProbe display-rate policy."""
from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
POLICY_SOURCE = (
    ROOT
    / "GuestTools/PerformanceProbe/src/dev/meomeoplayer/performanceprobe/"
    / "FrameRateReapplyPolicy.java"
)


class FrameRateReapplyPolicyTests(unittest.TestCase):
    def test_event_reapply_policy_is_bounded_and_lifecycle_fenced(self) -> None:
        javac = shutil.which("javac")
        java = shutil.which("java")
        if javac is None or java is None:
            self.skipTest("JDK is required for the pure PerformanceProbe policy test")

        harness = """
package dev.meomeoplayer.performanceprobe;

public final class FrameRateReapplyPolicyHarness {
    private static void expect(String name, Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError(name + ": expected " + expected + " but got " + actual);
        }
    }

    private static void expectTrue(String name, boolean value) {
        if (!value) throw new AssertionError(name + ": expected true");
    }

    public static void main(String[] args) {
        FrameRateReapplyPolicy policy = new FrameRateReapplyPolicy(240, 2, 100L);
        long now = 1_000L;
        policy.onSurfaceCreated();

        FrameRateReapplyPolicy.Decision first = policy.onDisplayChanged(now);
        expect("first schedule", FrameRateReapplyPolicy.DecisionKind.SCHEDULED, first.kind);
        FrameRateReapplyPolicy.Decision coalesced = policy.onDisplayChanged(now + 1L);
        expect("same-window coalescing", FrameRateReapplyPolicy.DecisionKind.COALESCED,
                coalesced.kind);
        FrameRateReapplyPolicy.Decision early = policy.onScheduledCallback(
                first.generation, now + 99L);
        expect("early callback remains pending", FrameRateReapplyPolicy.DecisionKind.TOO_EARLY,
                early.kind);
        FrameRateReapplyPolicy.Decision execute = policy.onScheduledCallback(
                first.generation, now + 100L);
        expect("first execution", FrameRateReapplyPolicy.DecisionKind.EXECUTE, execute.kind);
        FrameRateReapplyPolicy.Decision second = policy.onDisplayChanged(now + 200L);
        expect("second schedule", FrameRateReapplyPolicy.DecisionKind.SCHEDULED, second.kind);
        expect("second execution", FrameRateReapplyPolicy.DecisionKind.EXECUTE,
                policy.onScheduledCallback(second.generation, now + 300L).kind);
        expect("budget exhaustion", FrameRateReapplyPolicy.DecisionKind.BUDGET_EXHAUSTED,
                policy.onDisplayChanged(now + 400L).kind);
        expect("budget count", 2, policy.displayReapplyCount());

        FrameRateReapplyPolicy.Decision staleGeneration = policy.onDisplayChanged(now + 500L);
        expect("budget still exhausted", FrameRateReapplyPolicy.DecisionKind.BUDGET_EXHAUSTED,
                staleGeneration.kind);

        FrameRateReapplyPolicy recreated = new FrameRateReapplyPolicy(240, 2, 0L);
        recreated.onSurfaceCreated();
        FrameRateReapplyPolicy.Decision old = recreated.onDisplayChanged(10L);
        recreated.onSurfaceDestroyed();
        expect("callback after surface destroy",
                FrameRateReapplyPolicy.DecisionKind.STALE_CALLBACK,
                recreated.onScheduledCallback(old.generation, 10L).kind);
        recreated.onSurfaceCreated();
        FrameRateReapplyPolicy.Decision fresh = recreated.onDisplayChanged(20L);
        expectTrue("surface generation changed", fresh.generation != old.generation);
        expect("old callback cannot clear new pending",
                FrameRateReapplyPolicy.DecisionKind.STALE_CALLBACK,
                recreated.onScheduledCallback(old.generation, 20L).kind);
        expect("new surface callback executes",
                FrameRateReapplyPolicy.DecisionKind.EXECUTE,
                recreated.onScheduledCallback(fresh.generation, 20L).kind);

        FrameRateReapplyPolicy earlyDispatch = new FrameRateReapplyPolicy(240, 2, 100L);
        earlyDispatch.onSurfaceCreated();
        FrameRateReapplyPolicy.Decision earlyRequest = earlyDispatch.onDisplayChanged(1_000L);
        expect("early-dispatch retry is still pending",
                FrameRateReapplyPolicy.DecisionKind.TOO_EARLY,
                earlyDispatch.onScheduledCallback(earlyRequest.generation, 1_099L).kind);
        expect("early-dispatch retry delay is positive", 1L,
                FrameRateReapplyPolicy.delayMillisUntil(1_100L, 1_099L));
        expect("early-dispatch retry progresses to request",
                FrameRateReapplyPolicy.DecisionKind.EXECUTE,
                earlyDispatch.onScheduledCallback(earlyRequest.generation, 1_100L).kind);

        FrameRateReapplyPolicy boundedEarly = new FrameRateReapplyPolicy(240, 2, 100L);
        boundedEarly.onSurfaceCreated();
        FrameRateReapplyPolicy.Decision boundedRequest = boundedEarly.onDisplayChanged(2_000L);
        for (int retry = 0;
                retry < FrameRateReapplyPolicy.DEFAULT_EARLY_CALLBACK_RETRY_BUDGET;
                retry++) {
            expect("bounded early retry remains explicit",
                    FrameRateReapplyPolicy.DecisionKind.TOO_EARLY,
                    boundedEarly.onScheduledCallback(boundedRequest.generation, 1_999L).kind);
        }
        expect("early retry budget closes pending callback",
                FrameRateReapplyPolicy.DecisionKind.EARLY_RETRY_EXHAUSTED,
                boundedEarly.onScheduledCallback(boundedRequest.generation, 1_999L).kind);
        expect("new display change can recover after bounded retry failure",
                FrameRateReapplyPolicy.DecisionKind.SCHEDULED,
                boundedEarly.onDisplayChanged(2_100L).kind);

        FrameRateReapplyPolicy sixty = new FrameRateReapplyPolicy(60, 1, 0L);
        sixty.onSurfaceCreated();
        FrameRateReapplyPolicy.Decision sixtyRequest = sixty.onDisplayChanged(30L);
        expect("60Hz target is enabled", FrameRateReapplyPolicy.DecisionKind.SCHEDULED,
                sixtyRequest.kind);
        expect("60Hz target executes", FrameRateReapplyPolicy.DecisionKind.EXECUTE,
                sixty.onScheduledCallback(sixtyRequest.generation, 30L).kind);
        sixty.close();
        expect("late callback after close", FrameRateReapplyPolicy.DecisionKind.CLOSED,
                sixty.onScheduledCallback(sixtyRequest.generation, 31L).kind);

        FrameRateReapplyPolicy invalid = new FrameRateReapplyPolicy(29, 4, 0L);
        invalid.onSurfaceCreated();
        expect("invalid target disabled", FrameRateReapplyPolicy.DecisionKind.DISABLED,
                invalid.onDisplayChanged(1L).kind);
        System.out.println("FrameRateReapplyPolicyHarness passed");
    }
}
"""

        with tempfile.TemporaryDirectory(prefix="meomeo-frame-rate-policy-") as temp:
            temp_path = Path(temp)
            harness_path = temp_path / "FrameRateReapplyPolicyHarness.java"
            harness_path.write_text(harness, encoding="utf-8")
            classes = temp_path / "classes"
            classes.mkdir()
            compile_result = subprocess.run(
                [
                    javac,
                    "-source",
                    "8",
                    "-target",
                    "8",
                    "-d",
                    str(classes),
                    str(POLICY_SOURCE),
                    str(harness_path),
                ],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            run_result = subprocess.run(
                [
                    java,
                    "-cp",
                    str(classes),
                    "dev.meomeoplayer.performanceprobe.FrameRateReapplyPolicyHarness",
                ],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(run_result.returncode, 0, run_result.stderr)


if __name__ == "__main__":
    unittest.main()
