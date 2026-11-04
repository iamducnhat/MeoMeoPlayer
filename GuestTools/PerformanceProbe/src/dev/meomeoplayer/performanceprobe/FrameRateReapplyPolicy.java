// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.performanceprobe;

/**
 * Bounded, lifecycle-fenced scheduling policy for display-driven frame-rate
 * reapplication. This class deliberately has no Android dependency so its
 * coalescing, retry budget, and late-callback behavior can be tested without a
 * device. It schedules work; it never claims that a display actually scanned
 * out at the requested rate.
 */
final class FrameRateReapplyPolicy {
    static final int MIN_TARGET_FPS = 30;
    static final int MAX_TARGET_FPS = 240;
    static final int DEFAULT_DISPLAY_REAPPLY_BUDGET = 4;
    static final long DEFAULT_COALESCE_WINDOW_NANOS = 16_000_000L;
    static final int DEFAULT_EARLY_CALLBACK_RETRY_BUDGET = 4;

    enum DecisionKind {
        DISABLED,
        SURFACE_READY,
        SURFACE_RECREATED,
        SURFACE_DESTROYED,
        SCHEDULED,
        COALESCED,
        BUDGET_EXHAUSTED,
        EXECUTE,
        TOO_EARLY,
        EARLY_RETRY_EXHAUSTED,
        STALE_CALLBACK,
        CLOSED,
        CANCELLED
    }

    static final class Decision {
        final DecisionKind kind;
        final long generation;
        final long dueNano;
        final int displayReapplyCount;

        Decision(DecisionKind kind, long generation, long dueNano, int displayReapplyCount) {
            this.kind = kind;
            this.generation = generation;
            this.dueNano = dueNano;
            this.displayReapplyCount = displayReapplyCount;
        }

        boolean schedulesCallback() {
            return kind == DecisionKind.SCHEDULED;
        }

        boolean executesRequest() {
            return kind == DecisionKind.EXECUTE;
        }
    }

    private final int targetFps;
    private final int displayReapplyBudget;
    private final long coalesceWindowNanos;
    private final boolean enabled;
    private long generation = 1L;
    private boolean surfaceReady;
    private boolean closed;
    private boolean pending;
    private long pendingGeneration;
    private long pendingDueNano;
    private int displayReapplyCount;
    private int earlyCallbackRetryCount;

    FrameRateReapplyPolicy(int targetFps) {
        this(targetFps, DEFAULT_DISPLAY_REAPPLY_BUDGET, DEFAULT_COALESCE_WINDOW_NANOS);
    }

    FrameRateReapplyPolicy(int targetFps, int displayReapplyBudget,
            long coalesceWindowNanos) {
        this.targetFps = targetFps;
        this.displayReapplyBudget = Math.max(0, displayReapplyBudget);
        this.coalesceWindowNanos = Math.max(0L, coalesceWindowNanos);
        this.enabled = targetFps >= MIN_TARGET_FPS && targetFps <= MAX_TARGET_FPS
                && this.displayReapplyBudget > 0;
    }

    synchronized Decision onSurfaceCreated() {
        if (closed) return decision(DecisionKind.CLOSED, 0L);
        if (surfaceReady) return decision(DecisionKind.SURFACE_READY, 0L);
        generation++;
        pending = false;
        pendingGeneration = 0L;
        pendingDueNano = 0L;
        displayReapplyCount = 0;
        earlyCallbackRetryCount = 0;
        surfaceReady = true;
        return decision(DecisionKind.SURFACE_RECREATED, 0L);
    }

    synchronized Decision onSurfaceReady() {
        if (closed) return decision(DecisionKind.CLOSED, 0L);
        surfaceReady = true;
        return decision(DecisionKind.SURFACE_READY, 0L);
    }

    synchronized Decision onSurfaceDestroyed() {
        generation++;
        pending = false;
        pendingGeneration = 0L;
        pendingDueNano = 0L;
        earlyCallbackRetryCount = 0;
        surfaceReady = false;
        return decision(closed ? DecisionKind.CLOSED : DecisionKind.SURFACE_DESTROYED, 0L);
    }

    synchronized Decision onDisplayChanged(long nowNano) {
        if (!enabled) return decision(DecisionKind.DISABLED, 0L);
        if (closed || !surfaceReady) return decision(DecisionKind.CLOSED, 0L);
        if (pending) return decision(DecisionKind.COALESCED, 0L);
        if (displayReapplyCount >= displayReapplyBudget) {
            return decision(DecisionKind.BUDGET_EXHAUSTED, 0L);
        }
        pending = true;
        pendingGeneration = generation;
        pendingDueNano = nowNano + coalesceWindowNanos;
        earlyCallbackRetryCount = 0;
        return decision(DecisionKind.SCHEDULED, pendingGeneration, pendingDueNano);
    }

    synchronized Decision onScheduledCallback(long callbackGeneration, long nowNano) {
        if (closed) return decision(DecisionKind.CLOSED, callbackGeneration);
        if (!pending || callbackGeneration != generation
                || callbackGeneration != pendingGeneration) {
            return decision(DecisionKind.STALE_CALLBACK, callbackGeneration);
        }
        if (nowNano < pendingDueNano) {
            if (earlyCallbackRetryCount >= DEFAULT_EARLY_CALLBACK_RETRY_BUDGET) {
                pending = false;
                pendingGeneration = 0L;
                pendingDueNano = 0L;
                earlyCallbackRetryCount = 0;
                return decision(DecisionKind.EARLY_RETRY_EXHAUSTED, callbackGeneration);
            }
            earlyCallbackRetryCount++;
            return decision(DecisionKind.TOO_EARLY, callbackGeneration, pendingDueNano);
        }
        pending = false;
        pendingGeneration = 0L;
        pendingDueNano = 0L;
        earlyCallbackRetryCount = 0;
        displayReapplyCount++;
        return decision(DecisionKind.EXECUTE, callbackGeneration);
    }

    synchronized Decision cancelScheduledCallback(long callbackGeneration) {
        if (closed) return decision(DecisionKind.CLOSED, callbackGeneration);
        if (!pending || callbackGeneration != generation
                || callbackGeneration != pendingGeneration) {
            return decision(DecisionKind.STALE_CALLBACK, callbackGeneration);
        }
        pending = false;
        pendingGeneration = 0L;
        pendingDueNano = 0L;
        earlyCallbackRetryCount = 0;
        return decision(DecisionKind.CANCELLED, callbackGeneration);
    }

    synchronized Decision close() {
        closed = true;
        generation++;
        pending = false;
        pendingGeneration = 0L;
        pendingDueNano = 0L;
        earlyCallbackRetryCount = 0;
        surfaceReady = false;
        return decision(DecisionKind.CLOSED, 0L);
    }

    /**
     * Converts a monotonic deadline into a positive Handler delay. The minimum
     * delay prevents an early callback from becoming a same-loop busy retry;
     * the policy separately bounds the number of early callback retries.
     */
    static long delayMillisUntil(long dueNano, long nowNano) {
        if (dueNano <= nowNano) return 1L;
        long remainingNano = dueNano - nowNano;
        long delayMillis = remainingNano / 1_000_000L;
        if (remainingNano % 1_000_000L != 0L && delayMillis < Long.MAX_VALUE) {
            delayMillis++;
        }
        return Math.max(1L, delayMillis);
    }

    synchronized boolean isSurfaceReady() {
        return surfaceReady && !closed;
    }

    synchronized int targetFps() {
        return targetFps;
    }

    synchronized int displayReapplyBudget() {
        return displayReapplyBudget;
    }

    synchronized int displayReapplyCount() {
        return displayReapplyCount;
    }

    synchronized long generation() {
        return generation;
    }

    private Decision decision(DecisionKind kind, long callbackGeneration) {
        return decision(kind, callbackGeneration, 0L);
    }

    private Decision decision(DecisionKind kind, long callbackGeneration, long dueNano) {
        return new Decision(kind, callbackGeneration == 0L ? generation : callbackGeneration,
                dueNano, displayReapplyCount);
    }
}
