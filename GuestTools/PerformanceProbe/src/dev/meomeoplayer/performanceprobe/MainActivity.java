// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.performanceprobe;

import android.app.Activity;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Typeface;
import android.hardware.display.DisplayManager;
import android.opengl.GLES30;
import android.opengl.GLSurfaceView;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.graphics.Rect;
import android.util.Log;
import android.view.Choreographer;
import android.view.Display;
import android.view.FrameMetrics;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.widget.BaseAdapter;
import android.widget.ListView;
import android.widget.TextView;

import java.io.BufferedWriter;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStreamWriter;
import java.io.Writer;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.TimeZone;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

import javax.microedition.khronos.egl.EGL10;
import javax.microedition.khronos.egl.EGLConfig;
import javax.microedition.khronos.egl.EGLContext;
import javax.microedition.khronos.opengles.GL10;

/**
 * A small, permission-free Android workload used to measure the guest display
 * path. It intentionally uses only platform Java and GLES APIs so the APK can
 * be built offline with the repository's SDK 36 tools.
 */
public final class MainActivity extends Activity {
    private static final String TAG = "MeoPerf";
    private static final int ROW_COUNT = 10_000;
    private static final int GPU_WIDTH = 1_600;
    private static final int GPU_HEIGHT = 900;
    private static final int PREFERRED_EGL_DEPTH_SIZE = 24;
    private static final int REQUIRED_EGL_STENCIL_SIZE = 0;
    private static final int REQUIRED_EGL_SAMPLE_BUFFERS = 0;
    private static final int REQUIRED_EGL_SAMPLES = 0;
    private static final long DEFAULT_WARMUP_MS = 5_000L;
    private static final long DEFAULT_DURATION_MS = 30_000L;
    private static final long MAX_RUN_MS = 180_000L;
    private static final int MIN_TARGET_FPS = 30;
    private static final int MAX_TARGET_FPS = 240;
    private static final String TARGET_FPS_STRATEGY_INITIAL = "initial";
    private static final String TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP =
            "reapply-after-first-swap";
    private static final int DISPLAY_RATE_REAPPLY_BUDGET =
            FrameRateReapplyPolicy.DEFAULT_DISPLAY_REAPPLY_BUDGET;
    private static final long DISPLAY_RATE_REAPPLY_COALESCE_NANOS =
            FrameRateReapplyPolicy.DEFAULT_COALESCE_WINDOW_NANOS;

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService writer = Executors.newSingleThreadExecutor();
    private final AtomicBoolean finishing = new AtomicBoolean(false);

    private MetricsCollector metrics;
    private Mode mode;
    private long warmupMs;
    private long durationMs;
    private int iterations;
    private boolean finishEachFrame;
    private boolean targetFpsProvided;
    private int targetFps;
    private String targetFpsStrategy = TARGET_FPS_STRATEGY_INITIAL;
    private boolean targetFpsStrategyProvided;
    private String targetFpsStrategyError = "";
    private String runId;
    private boolean runStarted;
    private Choreographer.FrameCallback frameCallback;
    private Window.OnFrameMetricsAvailableListener frameMetricsListener;
    private DisplayManager displayManager;
    private DisplayManager.DisplayListener displayListener;
    private int observedDisplayId = Display.DEFAULT_DISPLAY;
    private FrameRateReapplyPolicy displayRateReapplyPolicy;
    private boolean gpuSurfaceAvailable;
    private ListView listView;
    private GpuProbeView gpuView;

    private enum Mode {
        SCROLL("scroll"), GPU("gpu");

        final String wireName;

        Mode(String wireName) {
            this.wireName = wireName;
        }

        static Mode from(String value) {
            if ("gpu".equalsIgnoreCase(value)) return GPU;
            return SCROLL;
        }
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().setFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN,
                WindowManager.LayoutParams.FLAG_FULLSCREEN);
        configureFullscreenProbeWindow();
        parseConfiguration(getIntent());
        ResultProvider.authorizeRun(runId);
        finishEachFrame = getBooleanExtra(getIntent(), "finish_each_frame", true);
        metrics = new MetricsCollector(runId, mode.wireName, iterations, warmupMs, durationMs,
                finishEachFrame, targetFpsProvided, targetFps, targetFpsStrategy,
                targetFpsStrategyProvided, targetFpsStrategyError);
        displayRateReapplyPolicy = new FrameRateReapplyPolicy(targetFps,
                DISPLAY_RATE_REAPPLY_BUDGET, DISPLAY_RATE_REAPPLY_COALESCE_NANOS);
        metrics.captureDisplayModes(currentDisplay(), "initial");
        installFrameMetricsListener();
        installDisplayListener();

        if (mode == Mode.GPU) {
            gpuView = new GpuProbeView(this, metrics, iterations, finishEachFrame);
            setContentView(gpuView);
            // The renderer arms the run from onSurfaceChanged, after the fixed
            // 1600x900 backing surface exists.
        } else {
            listView = new ListView(this);
            listView.setDivider(null);
            listView.setDividerHeight(0);
            listView.setOverScrollMode(View.OVER_SCROLL_NEVER);
            listView.setBackgroundColor(Color.rgb(18, 21, 28));
            listView.setAdapter(new ProbeAdapter(this, ROW_COUNT));
            setContentView(listView);
            listView.post(this::beginRun);
        }
    }

    private void configureFullscreenProbeWindow() {
        // The probe owns the benchmark composition area. This affects only its
        // Activity window; it does not change emulator or host system bars.
        getWindow().setDecorFitsSystemWindows(false);
        getWindow().getDecorView().setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                        | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY);
        WindowManager.LayoutParams attributes = getWindow().getAttributes();
        attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        getWindow().setAttributes(attributes);
    }

    @Override
    protected void onNewIntent(android.content.Intent intent) {
        // A benchmark invocation is expected to start in a fresh process. Keep
        // a singleTop launch safe by recording the existing run before handing
        // the new intent back to the caller.
        super.onNewIntent(intent);
        setIntent(intent);
        if (runStarted && !finishing.get()) {
            finishRun("replaced_by_new_intent");
        }
    }

    @Override
    protected void onDestroy() {
        if (runStarted && !finishing.get()) {
            finishRun("activity_destroyed");
        }
        if (displayRateReapplyPolicy != null) {
            displayRateReapplyPolicy.close();
        }
        uninstallDisplayListener();
        writer.shutdown();
        super.onDestroy();
    }

    private void parseConfiguration(android.content.Intent intent) {
        String requestedMode = getStringExtra(intent, "mode");
        if (requestedMode == null) requestedMode = getStringExtra(intent, "perf_mode");
        mode = Mode.from(requestedMode == null ? "scroll" : requestedMode.trim());

        warmupMs = clampNonNegative(getLongExtra(intent, "warmup_ms", DEFAULT_WARMUP_MS), 120_000L);
        durationMs = clampNonNegative(getLongExtra(intent, "duration_ms", DEFAULT_DURATION_MS), 120_000L);
        if (durationMs < 1_000L) durationMs = 1_000L;
        if (warmupMs + durationMs > MAX_RUN_MS) {
            durationMs = Math.max(1_000L, MAX_RUN_MS - warmupMs);
            if (warmupMs + durationMs > MAX_RUN_MS) {
                warmupMs = MAX_RUN_MS - 1_000L;
                durationMs = 1_000L;
            }
        }

        int requestedIterations = (int) getLongExtra(intent, "iterations", 128L);
        iterations = normalizeIterations(requestedIterations);
        String requestedRunId = getStringExtra(intent, "run_id");
        runId = safeRunId(requestedRunId, mode.wireName);
        finishEachFrame = getBooleanExtra(intent, "finish_each_frame", true);
        targetFpsProvided = hasExtra(intent, "target_fps");
        targetFpsStrategyError = "";
        long requestedTargetFps = getLongExtra(intent, "target_fps", -1L);
        targetFps = requestedTargetFps >= Integer.MIN_VALUE
                && requestedTargetFps <= Integer.MAX_VALUE ? (int) requestedTargetFps : -1;
        targetFpsStrategyProvided = hasExtra(intent, "target_fps_strategy");
        String requestedStrategy = getStringExtra(intent, "target_fps_strategy");
        if (requestedStrategy == null || requestedStrategy.trim().isEmpty()) {
            targetFpsStrategy = TARGET_FPS_STRATEGY_INITIAL;
        } else if (TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP.equals(
                requestedStrategy.trim().toLowerCase(Locale.US))) {
            targetFpsStrategy = TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP;
        } else if (TARGET_FPS_STRATEGY_INITIAL.equals(
                requestedStrategy.trim().toLowerCase(Locale.US))) {
            targetFpsStrategy = TARGET_FPS_STRATEGY_INITIAL;
        } else {
            targetFpsStrategy = TARGET_FPS_STRATEGY_INITIAL;
            targetFpsStrategyError = "unsupported target_fps_strategy: " + requestedStrategy;
        }
        if (!targetFpsProvided) {
            targetFpsStrategyProvided = false;
            targetFpsStrategy = TARGET_FPS_STRATEGY_INITIAL;
        }
    }

    private static long clampNonNegative(long value, long maximum) {
        if (value < 0L) return 0L;
        return Math.min(value, maximum);
    }

    private static int normalizeIterations(int value) {
        if (value == 0 || value == 32 || value == 128 || value == 512) return value;
        // Keep malformed CLI invocations bounded and visible in the result.
        if (value < 16) return 0;
        if (value < 96) return 32;
        if (value < 320) return 128;
        return 512;
    }

    private static String safeRunId(String requested, String modeName) {
        String value = requested == null ? "" : requested.trim();
        if (value.isEmpty()) {
            SimpleDateFormat format = new SimpleDateFormat("yyyyMMdd-HHmmss-SSS", Locale.US);
            format.setTimeZone(TimeZone.getTimeZone("UTC"));
            value = modeName + "-" + format.format(new Date())
                    + "-" + Long.toHexString(System.nanoTime());
        }
        StringBuilder clean = new StringBuilder();
        for (int i = 0; i < value.length() && clean.length() < 96; i++) {
            char c = value.charAt(i);
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                    || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.') {
                clean.append(c);
            } else {
                clean.append('_');
            }
        }
        return clean.length() == 0 ? modeName + "-run" : clean.toString();
    }

    private static String getStringExtra(android.content.Intent intent, String key) {
        if (intent == null || intent.getExtras() == null) return null;
        Object value = intent.getExtras().get(key);
        return value == null ? null : String.valueOf(value);
    }

    private static long getLongExtra(android.content.Intent intent, String key, long fallback) {
        if (intent == null || intent.getExtras() == null) return fallback;
        Object value = intent.getExtras().get(key);
        if (value instanceof Number) return ((Number) value).longValue();
        try {
            return value == null ? fallback : Long.parseLong(String.valueOf(value));
        } catch (NumberFormatException ignored) {
            return fallback;
        }
    }

    private static boolean getBooleanExtra(android.content.Intent intent, String key, boolean fallback) {
        if (intent == null || intent.getExtras() == null) return fallback;
        Object value = intent.getExtras().get(key);
        if (value instanceof Boolean) return (Boolean) value;
        if (value instanceof Number) return ((Number) value).intValue() != 0;
        if (value != null) {
            String text = String.valueOf(value).trim();
            if ("true".equalsIgnoreCase(text) || "1".equals(text)) return true;
            if ("false".equalsIgnoreCase(text) || "0".equals(text)) return false;
        }
        return fallback;
    }

    private static boolean hasExtra(android.content.Intent intent, String key) {
        return intent != null && intent.getExtras() != null && intent.getExtras().containsKey(key);
    }

    private Display currentDisplay() {
        Display display = getDisplay();
        return display != null ? display : getWindowManager().getDefaultDisplay();
    }

    private void installFrameMetricsListener() {
        frameMetricsListener = (window, frameMetrics, dropCountSinceLastInvocation) -> {
            if (metrics != null) metrics.recordFrameMetrics(frameMetrics, System.nanoTime());
        };
        getWindow().addOnFrameMetricsAvailableListener(frameMetricsListener, mainHandler);
    }

    private void installDisplayListener() {
        if (mode != Mode.GPU || !targetFpsProvided || metrics == null) return;
        displayManager = getSystemService(DisplayManager.class);
        if (displayManager == null) {
            metrics.setDisplayListenerStatus("unavailable");
            return;
        }
        Display display = currentDisplay();
        observedDisplayId = display == null ? Display.DEFAULT_DISPLAY : display.getDisplayId();
        displayListener = new DisplayManager.DisplayListener() {
            @Override
            public void onDisplayAdded(int displayId) {
                // The probe follows only the display hosting its own window.
            }

            @Override
            public void onDisplayRemoved(int displayId) {
                // The probe follows only the display hosting its own window.
            }

            @Override
            public void onDisplayChanged(int displayId) {
                if (displayId != observedDisplayId || displayManager == null) return;
                Display display = displayManager.getDisplay(displayId);
                metrics.recordDisplayChanged(displayId, display);
                scheduleDisplayRateReapply(display);
            }
        };
        try {
            displayManager.registerDisplayListener(displayListener, mainHandler);
            metrics.setDisplayListenerStatus("registered");
        } catch (Throwable error) {
            metrics.setDisplayListenerStatus("registration_failed: "
                    + error.getClass().getSimpleName() + ": " + String.valueOf(error.getMessage()));
            displayListener = null;
        }
    }

    private void uninstallDisplayListener() {
        if (displayManager == null || displayListener == null) return;
        try {
            displayManager.unregisterDisplayListener(displayListener);
        } catch (Throwable error) {
            Log.w(TAG, "display listener unregister failed", error);
        } finally {
            displayListener = null;
            displayManager = null;
        }
    }

    private void scheduleDisplayRateReapply(Display display) {
        if (mode != Mode.GPU || !targetFpsProvided || metrics == null
                || displayRateReapplyPolicy == null || !gpuSurfaceAvailable
                || !TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP.equals(targetFpsStrategy)
                || finishing.get()) {
            return;
        }
        FrameRateReapplyPolicy.Decision decision = displayRateReapplyPolicy
                .onDisplayChanged(System.nanoTime());
        if (decision.kind == FrameRateReapplyPolicy.DecisionKind.COALESCED) {
            metrics.recordDisplayRateReapplyCoalesced(display);
            return;
        }
        if (decision.kind == FrameRateReapplyPolicy.DecisionKind.BUDGET_EXHAUSTED) {
            metrics.recordDisplayRateReapplyBudgetExhausted(display);
            return;
        }
        if (!decision.schedulesCallback()) return;

        long delayMillis = FrameRateReapplyPolicy.delayMillisUntil(
                decision.dueNano, System.nanoTime());
        final long generation = decision.generation;
        boolean posted = mainHandler.postDelayed(
                () -> dispatchDisplayRateReapplyCallback(display, generation), delayMillis);
        if (posted) {
            metrics.recordDisplayRateReapplyPost(display, true);
        } else {
            displayRateReapplyPolicy.cancelScheduledCallback(generation);
            metrics.recordDisplayRateReapplyPost(display, false);
        }
    }

    private void dispatchDisplayRateReapplyCallback(Display display, long generation) {
        if (displayRateReapplyPolicy == null) return;
        FrameRateReapplyPolicy.Decision callback = displayRateReapplyPolicy
                .onScheduledCallback(generation, System.nanoTime());
        metrics.recordDisplayRateReapplyCallback(display, callback.kind);
        if (callback.kind == FrameRateReapplyPolicy.DecisionKind.EXECUTE) {
            if (!finishing.get() && gpuSurfaceAvailable && gpuView != null) {
                metrics.requestFrameRate(gpuView.getHolder().getSurface(), currentDisplay(),
                        targetFpsStrategy, "display-change");
            }
        } else if (callback.kind == FrameRateReapplyPolicy.DecisionKind.TOO_EARLY) {
            if (finishing.get() || !gpuSurfaceAvailable || gpuView == null) {
                displayRateReapplyPolicy.cancelScheduledCallback(generation);
                metrics.recordDisplayRateReapplyEarlyRetryPost(false);
                return;
            }
            long delayMillis = FrameRateReapplyPolicy.delayMillisUntil(
                    callback.dueNano, System.nanoTime());
            boolean posted = mainHandler.postDelayed(
                    () -> dispatchDisplayRateReapplyCallback(display, generation), delayMillis);
            metrics.recordDisplayRateReapplyEarlyRetryPost(posted);
            if (!posted) {
                displayRateReapplyPolicy.cancelScheduledCallback(generation);
            }
        }
    }

    private void beginRun() {
        if (runStarted || finishing.get()) return;
        runStarted = true;
        metrics.start(System.nanoTime());
        frameCallback = this::onChoreographerFrame;
        Choreographer.getInstance().postFrameCallback(frameCallback);
        Log.i(TAG, "RUN_START run_id=" + runId + " mode=" + mode.wireName
                + " warmup_ms=" + warmupMs + " duration_ms=" + durationMs
                + " iterations=" + iterations + " finish_each_frame=" + finishEachFrame
                + " target_fps=" + (targetFpsProvided ? targetFps : "omitted")
                + " target_fps_strategy=" + targetFpsStrategy);
    }

    private void onGpuSurfaceReady() {
        if (mode == Mode.GPU) {
            gpuSurfaceAvailable = true;
            if (displayRateReapplyPolicy != null) {
                displayRateReapplyPolicy.onSurfaceReady();
            }
            if (gpuView != null) {
                Rect frame = gpuView.getHolder().getSurfaceFrame();
                metrics.setViewAndSurfaceFrame(gpuView.getWidth(), gpuView.getHeight(), frame);
                gpuView.requestTargetFrameRate();
            }
            beginRun();
        }
    }

    private void onGpuSurfaceCreated() {
        gpuSurfaceAvailable = true;
        if (displayRateReapplyPolicy != null) {
            displayRateReapplyPolicy.onSurfaceCreated();
        }
    }

    private void onGpuSurfaceDestroyed() {
        gpuSurfaceAvailable = false;
        if (displayRateReapplyPolicy != null) {
            displayRateReapplyPolicy.onSurfaceDestroyed();
        }
    }

    private void onChoreographerFrame(long frameTimeNanos) {
        if (finishing.get() || !runStarted) return;
        metrics.recordChoreographer(frameTimeNanos);
        if (mode == Mode.SCROLL && listView != null) {
            long elapsed = metrics.elapsedSinceStart(frameTimeNanos);
            // A fixed two-second period makes the direction sequence
            // repeatable. scrollListBy keeps row recycling in the hot path.
            int direction = ((elapsed / 2_000_000_000L) & 1L) == 0L ? 1 : -1;
            int delta = Math.max(2, Math.round(getResources().getDisplayMetrics().density * 12.0f));
            listView.scrollListBy(direction * delta);
        }
        if (metrics.shouldFinish(frameTimeNanos)) {
            finishRun("complete");
            return;
        }
        Choreographer.getInstance().postFrameCallback(frameCallback);
    }

    private void finishRun(String reason) {
        if (!finishing.compareAndSet(false, true)) return;
        gpuSurfaceAvailable = false;
        if (displayRateReapplyPolicy != null) {
            displayRateReapplyPolicy.close();
        }
        if (frameCallback != null) {
            Choreographer.getInstance().removeFrameCallback(frameCallback);
        }
        if (frameMetricsListener != null) {
            getWindow().removeOnFrameMetricsAvailableListener(frameMetricsListener);
        }
        long finishNano = System.nanoTime();
        metrics.captureDisplayModes(currentDisplay(), "finish");
        metrics.finish(reason, finishNano);
        if (gpuView != null) gpuView.disableProbe();

        writer.execute(() -> {
            MetricsCollector.WriteResult result = metrics.writeFiles(getFilesDir());
            String summary = result.toLogLine();
            if (result.error != null) {
                Log.e(TAG, "RESULT " + summary, result.error);
            } else {
                Log.i(TAG, "RESULT " + summary);
            }
            runOnUiThread(() -> {
                if (!isFinishing()) finish();
            });
        });
    }

    /** Recycled text rows with deterministic color, image-like and geometry work. */
    private static final class ProbeAdapter extends BaseAdapter {
        private final android.content.Context context;
        private final int count;

        ProbeAdapter(android.content.Context context, int count) {
            this.context = context;
            this.count = count;
        }

        @Override
        public int getCount() { return count; }

        @Override
        public Object getItem(int position) { return position; }

        @Override
        public long getItemId(int position) { return position; }

        @Override
        public View getView(int position, View convertView, android.view.ViewGroup parent) {
            ProbeRowView row = convertView instanceof ProbeRowView
                    ? (ProbeRowView) convertView : new ProbeRowView(context);
            row.bind(position);
            return row;
        }
    }

    private static final class ProbeRowView extends TextView {
        private final Paint backgroundPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint imagePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint geometryPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private int position;
        private int rowColor;
        private float density;

        ProbeRowView(android.content.Context context) {
            super(context);
            density = getResources().getDisplayMetrics().density;
            setTextSize(16.0f);
            setTextColor(Color.rgb(238, 242, 250));
            setTypeface(Typeface.create(Typeface.MONOSPACE, Typeface.NORMAL));
            setGravity(Gravity.CENTER_VERTICAL);
            setPadding(Math.round(94.0f * density), 0, Math.round(18.0f * density), 0);
            setIncludeFontPadding(false);
            setFocusable(false);
            setMinimumHeight(Math.round(72.0f * density));
            backgroundPaint.setStyle(Paint.Style.FILL);
            imagePaint.setStyle(Paint.Style.FILL);
            geometryPaint.setStyle(Paint.Style.STROKE);
            geometryPaint.setStrokeWidth(Math.max(1.0f, density * 2.0f));
        }

        void bind(int position) {
            this.position = position;
            int r = 26 + ((position * 37) & 0x3f);
            int g = 34 + ((position * 19) & 0x4f);
            int b = 49 + ((position * 13) & 0x5f);
            rowColor = Color.rgb(Math.min(r, 128), Math.min(g, 142), Math.min(b, 156));
            setText(String.format(Locale.US, "ROW %05d   color=%02x%02x%02x   recycled TextView",
                    position, r & 0xff, g & 0xff, b & 0xff));
            invalidate();
        }

        @Override
        protected void onDraw(Canvas canvas) {
            int width = getWidth();
            int height = getHeight();
            canvas.drawColor(rowColor);

            // A compact deterministic image-like tile and geometry accents are
            // drawn by each reused TextView, keeping the scroll workload native.
            float left = 18.0f * density;
            float top = (height - 48.0f * density) * 0.5f;
            float right = left + 48.0f * density;
            float bottom = top + 48.0f * density;
            imagePaint.setColor(Color.rgb(70 + ((position * 17) & 0x4f),
                    102 + ((position * 11) & 0x4f), 170 + ((position * 7) & 0x3f)));
            canvas.drawRoundRect(left, top, right, bottom, 8.0f * density,
                    8.0f * density, imagePaint);
            imagePaint.setColor(Color.argb(180, 255, 255, 255));
            canvas.drawCircle(left + 16.0f * density, top + 16.0f * density,
                    6.0f * density, imagePaint);
            imagePaint.setColor(Color.argb(170, 9, 16, 30));
            canvas.drawRect(left + 8.0f * density, top + 29.0f * density,
                    right - 8.0f * density, bottom - 8.0f * density, imagePaint);

            geometryPaint.setColor(Color.argb(190, 255, 212, 92));
            float x = width - 30.0f * density - ((position % 4) * 3.0f * density);
            canvas.drawCircle(x, height * 0.5f, 9.0f * density, geometryPaint);
            canvas.drawLine(x - 14.0f * density, height * 0.5f,
                    x + 14.0f * density, height * 0.5f, geometryPaint);
            super.onDraw(canvas);
        }
    }

    /** GLSurfaceView configured for RGBA8/no-MSAA 1600x900 and recorded depth. */
    private static final class GpuProbeView extends GLSurfaceView {
        private final MainActivity activity;
        private final GpuRenderer renderer;
        private final MetricsCollector metrics;
        private boolean targetFrameRateRequestAttempted;

        GpuProbeView(MainActivity activity, MetricsCollector metrics, int iterations,
                boolean finishEachFrame) {
            super(activity);
            this.activity = activity;
            this.metrics = metrics;
            setEGLContextClientVersion(3);
            // Keep color and sample semantics bounded while allowing the
            // device's native depth attachment choice. The chooser enumerates
            // and records every candidate instead of assuming EGL3 bits are
            // advertised consistently by an ANGLE/vendor bridge.
            setEGLConfigChooser(new AdaptiveEglConfigChooser(metrics));
            getHolder().setFixedSize(GPU_WIDTH, GPU_HEIGHT);
            renderer = new GpuRenderer(activity, metrics, iterations, finishEachFrame);
            setRenderer(renderer);
            setRenderMode(GLSurfaceView.RENDERMODE_CONTINUOUSLY);
            setFocusable(true);
            requestFocus();
        }

        @Override
        protected void onSizeChanged(int width, int height, int oldWidth, int oldHeight) {
            super.onSizeChanged(width, height, oldWidth, oldHeight);
            Rect frame = getHolder().getSurfaceFrame();
            metrics.setViewAndSurfaceFrame(width, height, frame);
        }

        void requestTargetFrameRate() {
            if (targetFrameRateRequestAttempted) return;
            targetFrameRateRequestAttempted = true;
            metrics.requestFrameRate(getHolder().getSurface(), activity.currentDisplay(),
                    activity.targetFpsStrategy, "initial");
        }

        @Override
        public void surfaceCreated(SurfaceHolder holder) {
            targetFrameRateRequestAttempted = false;
            activity.onGpuSurfaceCreated();
            super.surfaceCreated(holder);
        }

        @Override
        public void surfaceDestroyed(SurfaceHolder holder) {
            activity.onGpuSurfaceDestroyed();
            super.surfaceDestroyed(holder);
        }

        @Override
        public boolean onTouchEvent(MotionEvent event) {
            if (event.getActionMasked() == MotionEvent.ACTION_DOWN) {
                long receiptNano = System.nanoTime();
                renderer.recordTouch(receiptNano, event.getEventTimeNanos(), event.getX(), event.getY());
                return true;
            }
            return true;
        }

        void disableProbe() {
            renderer.disable();
            setRenderMode(GLSurfaceView.RENDERMODE_WHEN_DIRTY);
        }
    }

    /** Selects an RGBA8/window/no-MSAA config and records all observed choices. */
    private static final class AdaptiveEglConfigChooser implements GLSurfaceView.EGLConfigChooser {
        private static final int EGL_OPENGL_ES2_BIT = 0x00000004;
        private static final int EGL_OPENGL_ES3_BIT_KHR = 0x00000040;
        private final MetricsCollector metrics;

        AdaptiveEglConfigChooser(MetricsCollector metrics) {
            this.metrics = metrics;
        }

        @Override
        public EGLConfig chooseConfig(javax.microedition.khronos.egl.EGL10 egl,
                javax.microedition.khronos.egl.EGLDisplay display) {
            // Do not put EGL_RENDERABLE_TYPE in the query. Some ANGLE/vendor
            // stacks expose an ES2 bit while still creating the requested
            // GLES3 context; the config is filtered after enumeration.
            int[] attributes = {
                    EGL10.EGL_SURFACE_TYPE, EGL10.EGL_WINDOW_BIT,
                    EGL10.EGL_RED_SIZE, 8,
                    EGL10.EGL_GREEN_SIZE, 8,
                    EGL10.EGL_BLUE_SIZE, 8,
                    EGL10.EGL_ALPHA_SIZE, 8,
                    EGL10.EGL_NONE
            };
            EGLConfig[] configs = new EGLConfig[128];
            int[] count = new int[1];
            if (!egl.eglChooseConfig(display, attributes, configs, configs.length, count)
                    || count[0] == 0) {
                String diagnostic = "EGL chooser returned no RGBA8/window candidates";
                Log.e(TAG, diagnostic);
                if (metrics != null) metrics.setEglChooserDiagnostics(diagnostic);
                throw new IllegalStateException(diagnostic);
            }
            int[] value = new int[1];
            StringBuilder diagnostics = new StringBuilder("total_configs=").append(count[0]);
            EGLConfig best = null;
            int bestDepth = Integer.MAX_VALUE;
            int bestStencil = Integer.MAX_VALUE;
            for (int i = 0; i < count[0]; i++) {
                EGLConfig config = configs[i];
                int red = attribute(egl, display, config, EGL10.EGL_RED_SIZE, value);
                int green = attribute(egl, display, config, EGL10.EGL_GREEN_SIZE, value);
                int blue = attribute(egl, display, config, EGL10.EGL_BLUE_SIZE, value);
                int alpha = attribute(egl, display, config, EGL10.EGL_ALPHA_SIZE, value);
                int depth = attribute(egl, display, config, EGL10.EGL_DEPTH_SIZE, value);
                int stencil = attribute(egl, display, config, EGL10.EGL_STENCIL_SIZE, value);
                int sampleBuffers = attribute(egl, display, config, EGL10.EGL_SAMPLE_BUFFERS, value);
                int samples = attribute(egl, display, config, EGL10.EGL_SAMPLES, value);
                int renderable = attribute(egl, display, config, EGL10.EGL_RENDERABLE_TYPE, value);
                int surface = attribute(egl, display, config, EGL10.EGL_SURFACE_TYPE, value);
                if (i < 128) {
                    diagnostics.append(";#").append(i)
                            .append(" rgba=").append(red).append('/').append(green)
                            .append('/').append(blue).append('/').append(alpha)
                            .append(" depth=").append(depth)
                            .append(" stencil=").append(stencil)
                            .append(" sample_buffers=").append(sampleBuffers)
                            .append(" samples=").append(samples)
                            .append(" renderable=0x").append(Integer.toHexString(renderable))
                            .append(" surface=0x").append(Integer.toHexString(surface));
                }
                boolean rgba8 = red == 8 && green == 8 && blue == 8 && alpha == 8;
                boolean window = (surface & EGL10.EGL_WINDOW_BIT) != 0;
                boolean es2OrEs3 = (renderable & (EGL_OPENGL_ES2_BIT | EGL_OPENGL_ES3_BIT_KHR)) != 0;
                boolean noMsaa = sampleBuffers == REQUIRED_EGL_SAMPLE_BUFFERS
                        && samples == REQUIRED_EGL_SAMPLES;
                if (rgba8 && window && es2OrEs3 && noMsaa
                        && depth >= 0 && stencil >= 0
                        && (best == null || depth < bestDepth
                        || (depth == bestDepth && stencil < bestStencil))) {
                    best = config;
                    bestDepth = depth;
                    bestStencil = stencil;
                }
            }
            if (metrics != null) metrics.setEglChooserDiagnostics(diagnostics.toString());
            if (best != null) return best;
            String failure = "No RGBA8/window/no-MSAA config compatible with GLES2 or GLES3; "
                    + diagnostics;
            Log.e(TAG, failure);
            throw new IllegalStateException(failure);
        }

        private static int attribute(javax.microedition.khronos.egl.EGL10 egl,
                javax.microedition.khronos.egl.EGLDisplay display, EGLConfig config,
                int attribute, int[] value) {
            return egl.eglGetConfigAttrib(display, config, attribute, value) ? value[0] : -1;
        }
    }

    private static final class GpuRenderer implements GLSurfaceView.Renderer {
        private static final String VERTEX_SHADER =
                "#version 300 es\n"
                + "in vec2 aPosition;\n"
                + "void main(){ gl_Position=vec4(aPosition,0.0,1.0); }\n";

        // The ALU body is intentionally kept in the exact workload contract.
        // Marker overrides happen after the ALU so marker validation does not
        // remove the requested arithmetic from the benchmark.
        private static final String FRAGMENT_SHADER =
                "#version 300 es\n"
                + "precision highp float;\n"
                + "precision highp int;\n"
                + "out vec4 outColor;\n"
                + "uniform float phase;\n"
                + "uniform int iterations;\n"
                + "uniform int frameIndex;\n"
                + "uniform int touchToggle;\n"
                + "void main(){\n"
                + " vec2 uv=gl_FragCoord.xy/vec2(1600,900);\n"
                + " vec3 c=vec3(uv,phase);\n"
                + " for(int i=0;i<iterations;i++) c=fract(c*vec3(1.123,1.456,1.789)+c.yzx*vec3(0.123,0.234,0.345)+vec3(0.01,0.02,0.03));\n"
                + " if(gl_FragCoord.y>=868.0 && gl_FragCoord.y<900.0 && gl_FragCoord.x<384.0){\n"
                + "   int bit=23-int(floor(gl_FragCoord.x/16.0));\n"
                + "   int mask=1<<bit;\n"
                + "   outColor=((frameIndex&mask)!=0)?vec4(1.0):vec4(0.0,0.0,0.0,1.0);\n"
                + " } else if(gl_FragCoord.y>=852.0 && gl_FragCoord.y<868.0 && gl_FragCoord.x<384.0){\n"
                + "   outColor=vec4(1.0,0.0,1.0,1.0);\n"
                + " } else if(gl_FragCoord.x>=1536.0 && gl_FragCoord.y>=836.0){\n"
                + "   outColor=touchToggle!=0?vec4(1.0):vec4(0.0,0.0,0.0,1.0);\n"
                + " } else {\n"
                + "   outColor=vec4(c,1.0);\n"
                + " }\n"
                + "}\n";

        private final MainActivity activity;
        private final MetricsCollector metrics;
        private final int iterations;
        private final boolean finishEachFrame;
        private final FloatBuffer triangle;
        private volatile boolean enabled = true;
        private volatile int touchToggle;
        private int program;
        private int positionLocation;
        private int phaseLocation;
        private int iterationsLocation;
        private int frameIndexLocation;
        private int touchToggleLocation;
        private int frameIndex;

        GpuRenderer(MainActivity activity, MetricsCollector metrics, int iterations,
                boolean finishEachFrame) {
            this.activity = activity;
            this.metrics = metrics;
            this.iterations = iterations;
            this.finishEachFrame = finishEachFrame;
            triangle = ByteBuffer.allocateDirect(3 * 2 * 4)
                    .order(ByteOrder.nativeOrder()).asFloatBuffer();
            triangle.put(new float[]{-1.0f, -1.0f, 3.0f, -1.0f, -1.0f, 3.0f}).position(0);
        }

        @Override
        public void onSurfaceCreated(GL10 gl, EGLConfig config) {
            recordConfig(config);
            String renderer = safeGlString(GLES30.GL_RENDERER);
            String version = safeGlString(GLES30.GL_VERSION);
            String vendor = safeGlString(GLES30.GL_VENDOR);
            String extensions = safeGlString(GLES30.GL_EXTENSIONS);
            metrics.setGlInfo(renderer, version, vendor, extensions,
                    extensions.contains("EXT_disjoint_timer_query")
                            || extensions.contains("EXT_disjoint_timer_query_webgl2"));
            try {
                metrics.setGlCapabilities(GlesCapabilitySnapshot.capture(extensions));
            } catch (Throwable error) {
                // Capability reporting is observational. A driver-side query failure must not
                // prevent the existing workload from starting or change its feature path.
                metrics.setGlCapabilities(GlesCapabilitySnapshot.failure(error));
            }
            program = buildProgram();
            if (program != 0) {
                positionLocation = GLES30.glGetAttribLocation(program, "aPosition");
                phaseLocation = GLES30.glGetUniformLocation(program, "phase");
                iterationsLocation = GLES30.glGetUniformLocation(program, "iterations");
                frameIndexLocation = GLES30.glGetUniformLocation(program, "frameIndex");
                touchToggleLocation = GLES30.glGetUniformLocation(program, "touchToggle");
            }
            drainErrors();
        }

        @Override
        public void onSurfaceChanged(GL10 gl, int width, int height) {
            GLES30.glViewport(0, 0, width, height);
            metrics.setSurfaceSize(width, height);
            metrics.recordSurfaceChanged(width, height, activity.currentDisplay());
            recordConfigFromCurrentSurface();
            activity.runOnUiThread(activity::onGpuSurfaceReady);
        }

        @Override
        public void onDrawFrame(GL10 gl) {
            long drawEntryNano = System.nanoTime();
            boolean secondDiagnosticEntry = metrics.recordDrawFrameEntry(
                    drawEntryNano, activity.currentDisplay());
            if (secondDiagnosticEntry && metrics.claimReapplyAfterFirstSwapPost()) {
                final Surface surface = activity.gpuView == null
                        ? null : activity.gpuView.getHolder().getSurface();
                boolean posted = activity.mainHandler.post(() -> metrics.requestFrameRate(
                        surface, activity.currentDisplay(),
                        TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP, "first-swap"));
                metrics.recordReapplyAfterFirstSwapPostResult(posted,
                        activity.currentDisplay());
            }
            if (!enabled || program == 0 || !metrics.isAccepting()) return;
            int currentFrame = frameIndex++ & 0x00ffffff;
            float phase = (currentFrame % 1000) * 0.001f;
            GLES30.glUseProgram(program);
            GLES30.glUniform1f(phaseLocation, phase);
            GLES30.glUniform1i(iterationsLocation, iterations);
            GLES30.glUniform1i(frameIndexLocation, currentFrame);
            GLES30.glUniform1i(touchToggleLocation, touchToggle);
            GLES30.glEnableVertexAttribArray(positionLocation);
            GLES30.glVertexAttribPointer(positionLocation, 2, GLES30.GL_FLOAT, false, 0, triangle);
            // Keep these calls adjacent. With finish_each_frame=true this is the
            // wall-clock draw-completion interval, not a pure GPU timer. With
            // false, the measured interval ends at draw submission and no
            // glFinish is issued on the timed path.
            long drawStartNano = System.nanoTime();
            GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3);
            if (finishEachFrame) GLES30.glFinish();
            long drawEndNano = System.nanoTime();
            if (finishEachFrame) {
                metrics.recordDrawCompletion(currentFrame, phase, drawStartNano, drawEndNano);
            } else {
                metrics.recordDrawSubmission(currentFrame, phase, drawStartNano, drawEndNano);
            }
            drainErrors();
        }

        void recordTouch(long receiptNano, long eventTimeNanos, float x, float y) {
            touchToggle ^= 1;
            metrics.recordTouch(receiptNano, eventTimeNanos, x, y, touchToggle);
        }

        void disable() {
            enabled = false;
        }

        private int buildProgram() {
            int vertex = compileShader(GLES30.GL_VERTEX_SHADER, VERTEX_SHADER);
            int fragment = compileShader(GLES30.GL_FRAGMENT_SHADER, FRAGMENT_SHADER);
            if (vertex == 0 || fragment == 0) return 0;
            int linked = GLES30.glCreateProgram();
            GLES30.glAttachShader(linked, vertex);
            GLES30.glAttachShader(linked, fragment);
            GLES30.glLinkProgram(linked);
            int[] status = new int[1];
            GLES30.glGetProgramiv(linked, GLES30.GL_LINK_STATUS, status, 0);
            if (status[0] == 0) {
                metrics.recordGlError("program_link:" + GLES30.glGetProgramInfoLog(linked));
                GLES30.glDeleteProgram(linked);
                return 0;
            }
            GLES30.glDeleteShader(vertex);
            GLES30.glDeleteShader(fragment);
            return linked;
        }

        private int compileShader(int type, String source) {
            int shader = GLES30.glCreateShader(type);
            GLES30.glShaderSource(shader, source);
            GLES30.glCompileShader(shader);
            int[] status = new int[1];
            GLES30.glGetShaderiv(shader, GLES30.GL_COMPILE_STATUS, status, 0);
            if (status[0] == 0) {
                metrics.recordGlError("shader_compile:" + GLES30.glGetShaderInfoLog(shader));
                GLES30.glDeleteShader(shader);
                return 0;
            }
            return shader;
        }

        private void drainErrors() {
            int count = 0;
            int error;
            while ((error = GLES30.glGetError()) != GLES30.GL_NO_ERROR && count < 32) {
                metrics.incrementGlError(error);
                count++;
            }
        }

        private void recordConfig(EGLConfig config) {
            try {
                EGL10 egl = (EGL10) EGLContext.getEGL();
                javax.microedition.khronos.egl.EGLDisplay display = egl.eglGetCurrentDisplay();
                int[] value = new int[1];
                int red = getConfigAttribute(egl, display, config, EGL10.EGL_RED_SIZE, value);
                int green = getConfigAttribute(egl, display, config, EGL10.EGL_GREEN_SIZE, value);
                int blue = getConfigAttribute(egl, display, config, EGL10.EGL_BLUE_SIZE, value);
                int alpha = getConfigAttribute(egl, display, config, EGL10.EGL_ALPHA_SIZE, value);
                int depth = getConfigAttribute(egl, display, config, EGL10.EGL_DEPTH_SIZE, value);
                int stencil = getConfigAttribute(egl, display, config, EGL10.EGL_STENCIL_SIZE, value);
                int samples = getConfigAttribute(egl, display, config, EGL10.EGL_SAMPLES, value);
                int sampleBuffers = getConfigAttribute(egl, display, config, EGL10.EGL_SAMPLE_BUFFERS, value);
                int renderable = getConfigAttribute(egl, display, config, EGL10.EGL_RENDERABLE_TYPE, value);
                int surface = getConfigAttribute(egl, display, config, EGL10.EGL_SURFACE_TYPE, value);
                metrics.setEglConfig(red, green, blue, alpha, depth, stencil, samples,
                        sampleBuffers, renderable, surface);
            } catch (Throwable ignored) {
                // Keep the result explicit about attributes that could not be read.
            }
        }

        private void recordConfigFromCurrentSurface() {
            // onSurfaceCreated is the reliable point at which EGLConfig is
            // available. The method intentionally exists to document that the
            // measured surface dimensions and selected EGL config are separate.
        }

        private static int getConfigAttribute(EGL10 egl,
                javax.microedition.khronos.egl.EGLDisplay display, EGLConfig config,
                int attribute, int[] value) {
            return egl.eglGetConfigAttrib(display, config, attribute, value) ? value[0] : -1;
        }

        private static String safeGlString(int name) {
            String value = GLES30.glGetString(name);
            return value == null ? "" : value;
        }
    }

    /**
     * Bounded GLES3 capability observations captured while the renderer context is current.
     *
     * A failed or invalid query is represented by null in JSON and an explicit error entry. A
     * zero value is never used as a missing-value sentinel for the positive GLES limits below.
     * This class only observes the existing context; it does not enable extensions or change
     * feature selection.
     */
    private static final class GlesCapabilitySnapshot {
        private static final int MAX_QUERY_ERRORS = 64;
        private static final int MAX_EXTENSION_NAMES = 512;

        final Integer maxTextureSize;
        final Integer maxCubeMapTextureSize;
        final Integer maxRenderbufferSize;
        final Integer maxVertexAttribs;
        final Integer maxCombinedTextureImageUnits;
        final Integer maxVertexUniformComponents;
        final Integer maxFragmentUniformComponents;
        final Integer maxDrawBuffers;
        final Integer maxColorAttachments;
        final Integer maxViewportWidth;
        final Integer maxViewportHeight;
        final Integer numExtensions;
        final List<String> queryErrors;
        final boolean extensionEnumerationAttempted;
        final boolean extensionEnumerationTruncated;
        final List<String> enumeratedExtensions;
        final List<String> extensionEnumerationErrors;

        private GlesCapabilitySnapshot(Integer maxTextureSize, Integer maxCubeMapTextureSize,
                Integer maxRenderbufferSize, Integer maxVertexAttribs,
                Integer maxCombinedTextureImageUnits, Integer maxVertexUniformComponents,
                Integer maxFragmentUniformComponents, Integer maxDrawBuffers,
                Integer maxColorAttachments, Integer maxViewportWidth, Integer maxViewportHeight,
                Integer numExtensions, List<String> queryErrors,
                boolean extensionEnumerationAttempted, boolean extensionEnumerationTruncated,
                List<String> enumeratedExtensions, List<String> extensionEnumerationErrors) {
            this.maxTextureSize = maxTextureSize;
            this.maxCubeMapTextureSize = maxCubeMapTextureSize;
            this.maxRenderbufferSize = maxRenderbufferSize;
            this.maxVertexAttribs = maxVertexAttribs;
            this.maxCombinedTextureImageUnits = maxCombinedTextureImageUnits;
            this.maxVertexUniformComponents = maxVertexUniformComponents;
            this.maxFragmentUniformComponents = maxFragmentUniformComponents;
            this.maxDrawBuffers = maxDrawBuffers;
            this.maxColorAttachments = maxColorAttachments;
            this.maxViewportWidth = maxViewportWidth;
            this.maxViewportHeight = maxViewportHeight;
            this.numExtensions = numExtensions;
            this.queryErrors = Collections.unmodifiableList(new ArrayList<>(queryErrors));
            this.extensionEnumerationAttempted = extensionEnumerationAttempted;
            this.extensionEnumerationTruncated = extensionEnumerationTruncated;
            this.enumeratedExtensions = Collections.unmodifiableList(
                    new ArrayList<>(enumeratedExtensions));
            this.extensionEnumerationErrors = Collections.unmodifiableList(
                    new ArrayList<>(extensionEnumerationErrors));
        }

        static GlesCapabilitySnapshot failure(Throwable error) {
            List<String> errors = new ArrayList<>();
            String detail = error == null ? "unknown capability query failure"
                    : error.getClass().getSimpleName() + ": " + String.valueOf(error.getMessage());
            appendError(errors, "capability_capture: " + detail);
            return new GlesCapabilitySnapshot(null, null, null, null, null, null, null, null,
                    null, null, null, null, errors, false, false,
                    Collections.<String>emptyList(), Collections.<String>emptyList());
        }

        static GlesCapabilitySnapshot capture(String rawExtensions) {
            List<String> queryErrors = new ArrayList<>();
            List<String> extensionErrors = new ArrayList<>();
            drainPendingErrors(queryErrors);

            Integer maxTextureSize = queryPositiveInteger("max_texture_size",
                    GLES30.GL_MAX_TEXTURE_SIZE, queryErrors);
            Integer maxCubeMapTextureSize = queryPositiveInteger("max_cube_map_texture_size",
                    GLES30.GL_MAX_CUBE_MAP_TEXTURE_SIZE, queryErrors);
            Integer maxRenderbufferSize = queryPositiveInteger("max_renderbuffer_size",
                    GLES30.GL_MAX_RENDERBUFFER_SIZE, queryErrors);
            Integer maxVertexAttribs = queryPositiveInteger("max_vertex_attribs",
                    GLES30.GL_MAX_VERTEX_ATTRIBS, queryErrors);
            Integer maxCombinedTextureImageUnits = queryPositiveInteger(
                    "max_combined_texture_image_units", GLES30.GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS,
                    queryErrors);
            Integer maxVertexUniformComponents = queryPositiveInteger(
                    "max_vertex_uniform_components", GLES30.GL_MAX_VERTEX_UNIFORM_COMPONENTS,
                    queryErrors);
            Integer maxFragmentUniformComponents = queryPositiveInteger(
                    "max_fragment_uniform_components", GLES30.GL_MAX_FRAGMENT_UNIFORM_COMPONENTS,
                    queryErrors);
            Integer maxDrawBuffers = queryPositiveInteger("max_draw_buffers",
                    GLES30.GL_MAX_DRAW_BUFFERS, queryErrors);
            Integer maxColorAttachments = queryPositiveInteger("max_color_attachments",
                    GLES30.GL_MAX_COLOR_ATTACHMENTS, queryErrors);
            int[] viewportDims = new int[2];
            Integer maxViewportWidth = queryViewportDimension("max_viewport_dims[0]", viewportDims,
                    0, queryErrors);
            Integer maxViewportHeight = queryViewportDimension("max_viewport_dims[1]", viewportDims,
                    1, queryErrors);
            Integer numExtensions = queryNonNegativeInteger("num_extensions",
                    GLES30.GL_NUM_EXTENSIONS, queryErrors);

            boolean enumerate = extensionStringIsAmbiguous(rawExtensions);
            boolean truncated = false;
            List<String> enumerated = new ArrayList<>();
            if (enumerate) {
                if (numExtensions == null) {
                    appendError(extensionErrors,
                            "glGetStringi: GL_NUM_EXTENSIONS is unavailable");
                } else {
                    truncated = numExtensions > MAX_EXTENSION_NAMES;
                    int count = Math.min(numExtensions, MAX_EXTENSION_NAMES);
                    for (int index = 0; index < count; index++) {
                        String extension = GLES30.glGetStringi(GLES30.GL_EXTENSIONS, index);
                        int error = GLES30.glGetError();
                        if (error != GLES30.GL_NO_ERROR) {
                            appendError(extensionErrors, "glGetStringi[" + index + "]: "
                                    + formatGlError(error));
                            continue;
                        }
                        if (extension == null || extension.isEmpty()) {
                            appendError(extensionErrors, "glGetStringi[" + index
                                    + "]: returned an empty name");
                            continue;
                        }
                        enumerated.add(extension);
                    }
                }
            }

            return new GlesCapabilitySnapshot(
                    maxTextureSize, maxCubeMapTextureSize, maxRenderbufferSize, maxVertexAttribs,
                    maxCombinedTextureImageUnits, maxVertexUniformComponents,
                    maxFragmentUniformComponents, maxDrawBuffers, maxColorAttachments,
                    maxViewportWidth, maxViewportHeight, numExtensions, queryErrors,
                    enumerate, truncated, enumerated, extensionErrors);
        }

        private static boolean extensionStringIsAmbiguous(String extensions) {
            if (extensions == null || extensions.trim().isEmpty()) return true;
            String trimmed = extensions.trim();
            if (!extensions.equals(trimmed)) return true;
            for (int index = 0; index < extensions.length(); index++) {
                char character = extensions.charAt(index);
                if (character == '\n' || character == '\r' || character == '\t') return true;
                if (character == ' ' && index + 1 < extensions.length()
                        && extensions.charAt(index + 1) == ' ') return true;
            }
            return false;
        }

        private static Integer queryPositiveInteger(String name, int pname,
                List<String> errors) {
            Integer value = queryNonNegativeInteger(name, pname, errors);
            if (value != null && value <= 0) {
                appendError(errors, name + ": invalid non-positive value " + value);
                return null;
            }
            return value;
        }

        private static Integer queryNonNegativeInteger(String name, int pname,
                List<String> errors) {
            int[] value = new int[1];
            GLES30.glGetIntegerv(pname, value, 0);
            int error = GLES30.glGetError();
            if (error != GLES30.GL_NO_ERROR) {
                appendError(errors, name + ": " + formatGlError(error));
                return null;
            }
            if (value[0] < 0) {
                appendError(errors, name + ": invalid negative value " + value[0]);
                return null;
            }
            return value[0];
        }

        private static Integer queryViewportDimension(String name, int[] values, int index,
                List<String> errors) {
            if (index == 0) {
                GLES30.glGetIntegerv(GLES30.GL_MAX_VIEWPORT_DIMS, values, 0);
                int error = GLES30.glGetError();
                if (error != GLES30.GL_NO_ERROR) {
                    appendError(errors, "max_viewport_dims: " + formatGlError(error));
                    return null;
                }
                if (values[0] <= 0 || values[1] <= 0) {
                    appendError(errors, "max_viewport_dims: invalid value " + values[0] + "x"
                            + values[1]);
                    return null;
                }
            }
            return values[index] > 0 ? values[index] : null;
        }

        private static void drainPendingErrors(List<String> errors) {
            for (int count = 0; count < 8; count++) {
                int error = GLES30.glGetError();
                if (error == GLES30.GL_NO_ERROR) return;
                appendError(errors, "before_limits: " + formatGlError(error));
            }
            appendError(errors, "before_limits: error drain capped");
        }

        private static void appendError(List<String> errors, String error) {
            // Keep the cap inclusive of the marker entry itself.
            if (errors.size() < MAX_QUERY_ERRORS - 1) {
                errors.add(error);
            } else if (errors.size() == MAX_QUERY_ERRORS - 1) {
                errors.add("error list capped at " + MAX_QUERY_ERRORS + " entries");
            }
        }

        private static String formatGlError(int error) {
            return String.format(Locale.US, "0x%04x", error);
        }

        void appendJson(StringBuilder out) {
            out.append('{');
            fieldNullableInt(out, "max_texture_size", maxTextureSize).append(',');
            fieldNullableInt(out, "max_cube_map_texture_size", maxCubeMapTextureSize).append(',');
            fieldNullableInt(out, "max_renderbuffer_size", maxRenderbufferSize).append(',');
            fieldNullableInt(out, "max_vertex_attribs", maxVertexAttribs).append(',');
            fieldNullableInt(out, "max_combined_texture_image_units",
                    maxCombinedTextureImageUnits).append(',');
            fieldNullableInt(out, "max_vertex_uniform_components",
                    maxVertexUniformComponents).append(',');
            fieldNullableInt(out, "max_fragment_uniform_components",
                    maxFragmentUniformComponents).append(',');
            fieldNullableInt(out, "max_draw_buffers", maxDrawBuffers).append(',');
            fieldNullableInt(out, "max_color_attachments", maxColorAttachments).append(',');
            out.append("\"max_viewport_dims\":");
            if (maxViewportWidth == null || maxViewportHeight == null) {
                out.append("null");
            } else {
                out.append('[').append(maxViewportWidth).append(',').append(maxViewportHeight)
                        .append(']');
            }
            out.append(',');
            fieldNullableInt(out, "num_extensions", numExtensions).append(',');
            out.append("\"query_errors\":[");
            appendStringArray(out, queryErrors);
            out.append(']');
            out.append('}');
        }

        void appendExtensionEnumerationJson(StringBuilder out) {
            out.append('{');
            field(out, "attempted", extensionEnumerationAttempted).append(',');
            field(out, "source", extensionEnumerationAttempted ? "glGetStringi" : "glGetString")
                    .append(',');
            field(out, "truncated", extensionEnumerationTruncated).append(',');
            out.append("\"values\":[");
            appendStringArray(out, enumeratedExtensions);
            out.append("],\"errors\":[");
            appendStringArray(out, extensionEnumerationErrors);
            out.append(']');
            out.append('}');
        }

        private static StringBuilder fieldNullableInt(StringBuilder out, String key, Integer value) {
            out.append(quote(key)).append(':');
            return value == null ? out.append("null") : out.append(value);
        }

        private static StringBuilder field(StringBuilder out, String key, String value) {
            return out.append(quote(key)).append(':').append(quote(value));
        }

        private static StringBuilder field(StringBuilder out, String key, boolean value) {
            return out.append(quote(key)).append(':').append(value);
        }

        private static void appendStringArray(StringBuilder out, List<String> values) {
            for (int index = 0; index < values.size(); index++) {
                if (index > 0) out.append(',');
                out.append(quote(values.get(index)));
            }
        }

        private static String quote(String value) {
            if (value == null) return "null";
            StringBuilder out = new StringBuilder(value.length() + 2).append('"');
            for (int index = 0; index < value.length(); index++) {
                char character = value.charAt(index);
                switch (character) {
                    case '\\': out.append("\\\\"); break;
                    case '"': out.append("\\\""); break;
                    case '\n': out.append("\\n"); break;
                    case '\r': out.append("\\r"); break;
                    case '\t': out.append("\\t"); break;
                    default:
                        if (character < 0x20) {
                            out.append(String.format(Locale.US, "\\u%04x", (int) character));
                        } else {
                            out.append(character);
                        }
                }
            }
            return out.append('"').toString();
        }
    }

    private static final class MetricsCollector {
        private final Object lock = new Object();
        private final String runId;
        private final String mode;
        private final int iterations;
        private final long requestedWarmupMs;
        private final long requestedDurationMs;
        private final boolean finishEachFrame;
        private final List<FrameMetricSample> warmupFrameMetrics = new ArrayList<>();
        private final List<FrameMetricSample> measuredFrameMetrics = new ArrayList<>();
        private final List<IntervalSample> warmupIntervals = new ArrayList<>();
        private final List<IntervalSample> measuredIntervals = new ArrayList<>();
        private final List<DrawSample> warmupDraws = new ArrayList<>();
        private final List<DrawSample> measuredDraws = new ArrayList<>();
        private final List<DrawSample> warmupSubmissions = new ArrayList<>();
        private final List<DrawSample> measuredSubmissions = new ArrayList<>();
        private final List<DrawEntrySample> warmupDrawEntries = new ArrayList<>();
        private final List<DrawEntrySample> measuredDrawEntries = new ArrayList<>();
        private final List<TouchSample> touches = new ArrayList<>();
        private final List<String> glErrorDetails = new ArrayList<>();
        private final List<FrameRateDiagnosticEvent> frameRateDiagnosticEvents = new ArrayList<>();

        private volatile boolean accepting;
        private long startNano;
        private long warmupEndNano;
        private long measuredEndNano;
        private long finishNano;
        private String status = "not_started";
        private long previousChoreographerNano;
        private long previousDrawEntryNano;
        private int previousDrawEntryPhase;
        private long warmupDrawEntryCount;
        private long measuredDrawEntryCount;
        private long warmupDrawEntryDropped;
        private long measuredDrawEntryDropped;
        private long measuredFirstDrawEntryNano = -1L;
        private long measuredLastDrawEntryNano = -1L;
        private int surfaceWidth = -1;
        private int surfaceHeight = -1;
        private int viewWidth = -1;
        private int viewHeight = -1;
        private int surfaceFrameLeft = -1;
        private int surfaceFrameTop = -1;
        private int surfaceFrameRight = -1;
        private int surfaceFrameBottom = -1;
        private int eglRed = -1;
        private int eglGreen = -1;
        private int eglBlue = -1;
        private int eglAlpha = -1;
        private int eglDepth = -1;
        private int eglStencil = -1;
        private int eglSamples = -1;
        private int eglSampleBuffers = -1;
        private int eglRenderableType = -1;
        private int eglSurfaceType = -1;
        private int glErrorCount;
        private String glRenderer = "";
        private String glVersion = "";
        private String glVendor = "";
        private String glExtensions = "";
        private GlesCapabilitySnapshot glCapabilities;
        private boolean timerQueryExtension;
        private String eglChooserDiagnostics = "";
        private final boolean targetFpsProvided;
        private final int targetFps;
        private final String targetFpsStrategy;
        private final boolean targetFpsStrategyProvided;
        private final String targetFpsStrategyError;
        private String frameRateRequestStatus;
        private boolean frameRateRequestCalled;
        private boolean frameRateRequestSurfaceValid;
        private String frameRateRequestError = "";
        private int frameRateRequestAttemptCount;
        private int diagnosticDrawEntryCount;
        private int diagnosticEventDropped;
        private boolean reapplyAfterFirstSwapPostClaimed;
        private int reapplyAfterFirstSwapPostCount;
        private int displayChangeReapplyPostCount;
        private int displayChangeReapplyCoalescedCount;
        private int displayChangeReapplyBudgetExhaustedCount;
        private int displayChangeReapplyStaleCallbackCount;
        private int displayChangeReapplyCallbackCount;
        private int displayChangeReapplyExecutedCount;
        private int displayChangeReapplyTooEarlyCount;
        private int displayChangeReapplyEarlyRetryExhaustedCount;
        private int displayChangeReapplyEarlyRetryPostCount;
        private int displayChangeReapplyEarlyRetryPostRejectedCount;
        private String displayListenerStatus = "not_registered";
        private DisplaySnapshot initialDisplayModes;
        private DisplaySnapshot afterFrameRateRequestDisplayModes;
        private DisplaySnapshot finalDisplayModes;

        private static final int MAX_DRAW_ENTRY_SAMPLES = 65_536;

        private static final int MAX_FRAME_RATE_DIAGNOSTIC_EVENTS = 128;

        MetricsCollector(String runId, String mode, int iterations, long warmupMs, long durationMs,
                boolean finishEachFrame, boolean targetFpsProvided, int targetFps,
                String targetFpsStrategy, boolean targetFpsStrategyProvided,
                String targetFpsStrategyError) {
            this.runId = runId;
            this.mode = mode;
            this.iterations = iterations;
            this.requestedWarmupMs = warmupMs;
            this.requestedDurationMs = durationMs;
            this.finishEachFrame = finishEachFrame;
            this.targetFpsProvided = targetFpsProvided;
            this.targetFps = targetFps;
            this.targetFpsStrategy = targetFpsStrategy == null
                    ? TARGET_FPS_STRATEGY_INITIAL : targetFpsStrategy;
            this.targetFpsStrategyProvided = targetFpsStrategyProvided;
            this.targetFpsStrategyError = targetFpsStrategyError == null
                    ? "" : targetFpsStrategyError;
            this.frameRateRequestStatus = targetFpsProvided ? "not_requested" : "not_provided";
        }

        void start(long nowNano) {
            synchronized (lock) {
                startNano = nowNano;
                warmupEndNano = nowNano + requestedWarmupMs * 1_000_000L;
                measuredEndNano = warmupEndNano + requestedDurationMs * 1_000_000L;
                accepting = true;
                status = "running";
            }
        }

        long elapsedSinceStart(long nowNano) {
            return Math.max(0L, nowNano - startNano);
        }

        boolean shouldFinish(long nowNano) {
            return accepting && nowNano >= measuredEndNano;
        }

        boolean isAccepting() {
            return accepting;
        }

        void finish(String reason, long nowNano) {
            synchronized (lock) {
                if (!accepting && !"running".equals(status)) return;
                accepting = false;
                finishNano = nowNano;
                status = reason;
            }
        }

        private int phase(long timestampNano) {
            if (!accepting || timestampNano < startNano || timestampNano >= measuredEndNano) return 0;
            return timestampNano < warmupEndNano ? 1 : 2;
        }

        void recordFrameMetrics(FrameMetrics frame, long callbackNano) {
            int phase = phase(callbackNano);
            if (phase == 0) return;
            FrameMetricSample sample = new FrameMetricSample(
                    callbackNano,
                    frame.getMetric(FrameMetrics.TOTAL_DURATION),
                    frame.getMetric(FrameMetrics.DRAW_DURATION),
                    frame.getMetric(FrameMetrics.SWAP_BUFFERS_DURATION),
                    frame.getMetric(FrameMetrics.GPU_DURATION),
                    frame.getMetric(FrameMetrics.INTENDED_VSYNC_TIMESTAMP),
                    frame.getMetric(FrameMetrics.VSYNC_TIMESTAMP),
                    frame.getMetric(FrameMetrics.DEADLINE));
            synchronized (lock) {
                (phase == 1 ? warmupFrameMetrics : measuredFrameMetrics).add(sample);
            }
        }

        void recordChoreographer(long frameTimeNano) {
            int phase = phase(frameTimeNano);
            if (phase == 0) return;
            long interval = previousChoreographerNano == 0L
                    ? -1L : frameTimeNano - previousChoreographerNano;
            previousChoreographerNano = frameTimeNano;
            synchronized (lock) {
                (phase == 1 ? warmupIntervals : measuredIntervals)
                        .add(new IntervalSample(frameTimeNano, interval));
            }
        }

        boolean recordDrawFrameEntry(long entryNano, Display display) {
            boolean secondDiagnosticEntry = false;
            if (targetFpsProvided) {
                synchronized (lock) {
                    if (diagnosticDrawEntryCount < 2) {
                        diagnosticDrawEntryCount++;
                        appendDiagnosticEventLocked(FrameRateDiagnosticEvent.drawEntry(
                                entryNano, diagnosticDrawEntryCount, display,
                                targetFpsStrategy));
                        secondDiagnosticEntry = diagnosticDrawEntryCount == 2;
                    }
                }
            }
            int bucket = phase(entryNano);
            if (bucket == 0) return secondDiagnosticEntry;
            synchronized (lock) {
                long interval = previousDrawEntryPhase == bucket && previousDrawEntryNano != 0L
                        ? entryNano - previousDrawEntryNano : -1L;
                previousDrawEntryNano = entryNano;
                previousDrawEntryPhase = bucket;
                DrawEntrySample sample = new DrawEntrySample(entryNano, interval);
                if (bucket == 1) {
                    warmupDrawEntryCount++;
                    if (warmupDrawEntries.size() < MAX_DRAW_ENTRY_SAMPLES) {
                        warmupDrawEntries.add(sample);
                    } else {
                        warmupDrawEntryDropped++;
                    }
                } else {
                    measuredDrawEntryCount++;
                    if (measuredFirstDrawEntryNano < 0L) measuredFirstDrawEntryNano = entryNano;
                    measuredLastDrawEntryNano = entryNano;
                    if (measuredDrawEntries.size() < MAX_DRAW_ENTRY_SAMPLES) {
                        measuredDrawEntries.add(sample);
                    } else {
                        measuredDrawEntryDropped++;
                    }
                }
            }
            return secondDiagnosticEntry;
        }

        void recordDrawCompletion(int frameIndex, float phase, long start, long end) {
            int bucket = phase(end);
            if (bucket == 0) return;
            DrawSample sample = new DrawSample(frameIndex, phase, start, end, end - start);
            synchronized (lock) {
                (bucket == 1 ? warmupDraws : measuredDraws).add(sample);
            }
        }

        void recordDrawSubmission(int frameIndex, float phase, long start, long end) {
            int bucket = phase(end);
            if (bucket == 0) return;
            DrawSample sample = new DrawSample(frameIndex, phase, start, end, end - start);
            synchronized (lock) {
                (bucket == 1 ? warmupSubmissions : measuredSubmissions).add(sample);
            }
        }

        void recordTouch(long receiptNano, long eventTimeNanos, float x, float y, int toggle) {
            int bucket = phase(receiptNano);
            if (bucket == 0) return;
            synchronized (lock) {
                touches.add(new TouchSample(receiptNano, eventTimeNanos, x, y, toggle,
                        bucket == 1 ? "warmup" : "measured"));
            }
        }

        void recordSurfaceChanged(int width, int height, Display display) {
            if (!targetFpsProvided) return;
            synchronized (lock) {
                appendDiagnosticEventLocked(FrameRateDiagnosticEvent.surfaceChanged(
                        System.nanoTime(), width, height, display, targetFpsStrategy));
            }
        }

        void recordDisplayChanged(int displayId, Display display) {
            if (!targetFpsProvided) return;
            synchronized (lock) {
                appendDiagnosticEventLocked(FrameRateDiagnosticEvent.displayChanged(
                        System.nanoTime(), displayId, display, targetFpsStrategy));
            }
        }

        void recordDisplayRateReapplyPost(Display display, boolean posted) {
            synchronized (lock) {
                if (posted) displayChangeReapplyPostCount++;
                appendDiagnosticEventLocked(FrameRateDiagnosticEvent.reapplyPost(
                        System.nanoTime(), display, targetFpsStrategy, posted,
                        "display-change", posted ? "scheduled" : "rejected"));
            }
        }

        void recordDisplayRateReapplyCoalesced(Display display) {
            synchronized (lock) {
                displayChangeReapplyCoalescedCount++;
                appendDiagnosticEventLocked(FrameRateDiagnosticEvent.reapplyPost(
                        System.nanoTime(), display, targetFpsStrategy, false,
                        "display-change", "coalesced"));
            }
        }

        void recordDisplayRateReapplyBudgetExhausted(Display display) {
            synchronized (lock) {
                displayChangeReapplyBudgetExhaustedCount++;
                appendDiagnosticEventLocked(FrameRateDiagnosticEvent.reapplyPost(
                        System.nanoTime(), display, targetFpsStrategy, false,
                        "display-change", "budget_exhausted"));
            }
        }

        void recordDisplayRateReapplyCallback(Display display,
                FrameRateReapplyPolicy.DecisionKind kind) {
            synchronized (lock) {
                displayChangeReapplyCallbackCount++;
                if (kind == FrameRateReapplyPolicy.DecisionKind.EXECUTE) {
                    displayChangeReapplyExecutedCount++;
                } else if (kind == FrameRateReapplyPolicy.DecisionKind.TOO_EARLY) {
                    displayChangeReapplyTooEarlyCount++;
                } else if (kind == FrameRateReapplyPolicy.DecisionKind.EARLY_RETRY_EXHAUSTED) {
                    displayChangeReapplyEarlyRetryExhaustedCount++;
                }
                if (kind == FrameRateReapplyPolicy.DecisionKind.STALE_CALLBACK
                        || kind == FrameRateReapplyPolicy.DecisionKind.CLOSED) {
                    displayChangeReapplyStaleCallbackCount++;
                }
            }
        }

        void recordDisplayRateReapplyEarlyRetryPost(boolean posted) {
            synchronized (lock) {
                if (posted) {
                    displayChangeReapplyEarlyRetryPostCount++;
                } else {
                    displayChangeReapplyEarlyRetryPostRejectedCount++;
                }
            }
        }

        void setDisplayListenerStatus(String status) {
            synchronized (lock) {
                displayListenerStatus = status == null ? "" : status;
            }
        }

        boolean claimReapplyAfterFirstSwapPost() {
            if (!targetFpsProvided
                    || !TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP.equals(targetFpsStrategy)) {
                return false;
            }
            synchronized (lock) {
                if (reapplyAfterFirstSwapPostClaimed) return false;
                reapplyAfterFirstSwapPostClaimed = true;
                return true;
            }
        }

        void recordReapplyAfterFirstSwapPostResult(boolean posted, Display display) {
            if (!targetFpsProvided
                    || !TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP.equals(targetFpsStrategy)) {
                return;
            }
            synchronized (lock) {
                if (posted) reapplyAfterFirstSwapPostCount++;
                appendDiagnosticEventLocked(FrameRateDiagnosticEvent.reapplyPost(
                        System.nanoTime(), display, targetFpsStrategy, posted,
                        "first-swap", posted ? "scheduled" : "rejected"));
            }
        }

        void captureDisplayModes(Display display, String observation) {
            DisplaySnapshot snapshot = DisplaySnapshot.capture(display);
            synchronized (lock) {
                if ("initial".equals(observation)) {
                    initialDisplayModes = snapshot;
                } else if ("after_request".equals(observation)) {
                    afterFrameRateRequestDisplayModes = snapshot;
                } else if ("finish".equals(observation)) {
                    finalDisplayModes = snapshot;
                }
            }
        }

        void requestFrameRate(Surface surface, Display display, String requestStrategy) {
            requestFrameRate(surface, display, requestStrategy, "initial");
        }

        void requestFrameRate(Surface surface, Display display, String requestStrategy,
                String requestTrigger) {
            if (!targetFpsProvided) return;
            boolean validTarget = targetFps >= MIN_TARGET_FPS && targetFps <= MAX_TARGET_FPS;
            boolean validSurface = surface != null && surface.isValid();
            synchronized (lock) {
                frameRateRequestSurfaceValid = validSurface;
                if (!validTarget) {
                    frameRateRequestStatus = "invalid_target";
                    frameRateRequestError = "target_fps must be between 30 and 240";
                } else if (!validSurface) {
                    frameRateRequestStatus = "surface_invalid";
                    frameRateRequestError = "probe SurfaceView Surface was not valid";
                }
            }
            if (validTarget && validSurface) {
                final int attempt;
                final long attemptNano = System.nanoTime();
                synchronized (lock) {
                    attempt = ++frameRateRequestAttemptCount;
                    appendDiagnosticEventLocked(FrameRateDiagnosticEvent.setFrameRateAttempt(
                            attemptNano, attempt, targetFps, display, requestStrategy,
                            requestTrigger));
                }
                try {
                    surface.setFrameRate((float) targetFps,
                            Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
                            Surface.CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS);
                    synchronized (lock) {
                        frameRateRequestCalled = true;
                        frameRateRequestStatus = "requested";
                    }
                } catch (Throwable error) {
                    synchronized (lock) {
                        frameRateRequestStatus = "request_failed";
                        frameRateRequestError = error.getClass().getSimpleName() + ": "
                                + String.valueOf(error.getMessage());
                    }
                }
            }
            captureDisplayModes(display, "after_request");
        }

        private void appendDiagnosticEventLocked(FrameRateDiagnosticEvent event) {
            if (event == null) return;
            if (frameRateDiagnosticEvents.size() < MAX_FRAME_RATE_DIAGNOSTIC_EVENTS) {
                frameRateDiagnosticEvents.add(event);
            } else {
                diagnosticEventDropped++;
            }
        }

        void setSurfaceSize(int width, int height) {
            synchronized (lock) {
                surfaceWidth = width;
                surfaceHeight = height;
            }
        }

        void setViewAndSurfaceFrame(int width, int height, Rect frame) {
            synchronized (lock) {
                viewWidth = width;
                viewHeight = height;
                if (frame != null) {
                    surfaceFrameLeft = frame.left;
                    surfaceFrameTop = frame.top;
                    surfaceFrameRight = frame.right;
                    surfaceFrameBottom = frame.bottom;
                }
            }
        }

        void setEglConfig(int red, int green, int blue, int alpha, int depth,
                int stencil, int samples, int sampleBuffers, int renderableType,
                int surfaceType) {
            synchronized (lock) {
                eglRed = red;
                eglGreen = green;
                eglBlue = blue;
                eglAlpha = alpha;
                eglDepth = depth;
                eglStencil = stencil;
                eglSamples = samples;
                eglSampleBuffers = sampleBuffers;
                eglRenderableType = renderableType;
                eglSurfaceType = surfaceType;
            }
        }

        void setEglChooserDiagnostics(String diagnostics) {
            synchronized (lock) {
                eglChooserDiagnostics = diagnostics == null ? "" : diagnostics;
            }
        }

        void setGlInfo(String renderer, String version, String vendor,
                String extensions, boolean timerQueryExtension) {
            synchronized (lock) {
                glRenderer = renderer;
                glVersion = version;
                glVendor = vendor;
                glExtensions = extensions;
                this.timerQueryExtension = timerQueryExtension;
            }
        }

        void setGlCapabilities(GlesCapabilitySnapshot capabilities) {
            synchronized (lock) {
                glCapabilities = capabilities;
            }
        }

        void incrementGlError(int error) {
            synchronized (lock) {
                glErrorCount++;
                if (glErrorDetails.size() < 32) {
                    glErrorDetails.add(String.format(Locale.US, "0x%04x", error));
                }
            }
        }

        void recordGlError(String detail) {
            synchronized (lock) {
                glErrorCount++;
                if (glErrorDetails.size() < 32) glErrorDetails.add(detail == null ? "" : detail);
            }
        }

        WriteResult writeFiles(File filesDir) {
            Snapshot snapshot = snapshot();
            String safe = runId;
            File resultFile = new File(filesDir, "results-" + safe + ".json");
            File csvFile = new File(filesDir, "samples-" + safe + ".csv");
            File rawJsonFile = new File(filesDir, "samples-" + safe + ".json");
            Throwable error = null;
            try {
                writeRawCsv(csvFile, snapshot);
                writeRawJson(rawJsonFile, snapshot);
                writeResultJson(resultFile, csvFile.getName(), rawJsonFile.getName(), snapshot);
            } catch (Throwable throwable) {
                error = throwable;
                Log.e(TAG, "result write failed run_id=" + runId, throwable);
                try {
                    writeResultJson(resultFile, csvFile.getName(), rawJsonFile.getName(), snapshot);
                } catch (Throwable ignored) {
                    // The log still preserves the failure if the private file
                    // system itself is unavailable.
                }
            }
            return new WriteResult(resultFile.getAbsolutePath(), csvFile.getAbsolutePath(),
                    rawJsonFile.getAbsolutePath(), snapshot.status, error);
        }

        private Snapshot snapshot() {
            synchronized (lock) {
                return new Snapshot(
                        runId, mode, iterations, requestedWarmupMs, requestedDurationMs,
                        startNano, warmupEndNano, measuredEndNano, finishNano, status,
                        new ArrayList<>(warmupFrameMetrics), new ArrayList<>(measuredFrameMetrics),
                        new ArrayList<>(warmupIntervals), new ArrayList<>(measuredIntervals),
                        new ArrayList<>(warmupDraws), new ArrayList<>(measuredDraws),
                        new ArrayList<>(warmupSubmissions), new ArrayList<>(measuredSubmissions),
                        new ArrayList<>(warmupDrawEntries), new ArrayList<>(measuredDrawEntries),
                        warmupDrawEntryCount, measuredDrawEntryCount,
                        warmupDrawEntryDropped, measuredDrawEntryDropped,
                        measuredFirstDrawEntryNano, measuredLastDrawEntryNano,
                        new ArrayList<>(touches), new ArrayList<>(glErrorDetails),
                        surfaceWidth, surfaceHeight, viewWidth, viewHeight,
                        surfaceFrameLeft, surfaceFrameTop, surfaceFrameRight, surfaceFrameBottom,
                        eglRed, eglGreen, eglBlue, eglAlpha,
                        eglDepth, eglStencil, eglSamples, eglSampleBuffers,
                        eglRenderableType, eglSurfaceType, eglChooserDiagnostics, glErrorCount,
                        glRenderer, glVersion, glVendor, glExtensions, glCapabilities,
                        timerQueryExtension,
                        finishEachFrame, targetFpsProvided, targetFps, frameRateRequestStatus,
                        frameRateRequestCalled, frameRateRequestSurfaceValid, frameRateRequestError,
                        targetFpsStrategy, targetFpsStrategyProvided, targetFpsStrategyError,
                        frameRateRequestAttemptCount, reapplyAfterFirstSwapPostCount,
                        displayChangeReapplyPostCount, displayChangeReapplyCoalescedCount,
                        displayChangeReapplyBudgetExhaustedCount,
                        displayChangeReapplyStaleCallbackCount,
                        displayChangeReapplyCallbackCount, displayChangeReapplyExecutedCount,
                        displayChangeReapplyTooEarlyCount,
                        displayChangeReapplyEarlyRetryExhaustedCount,
                        displayChangeReapplyEarlyRetryPostCount,
                        displayChangeReapplyEarlyRetryPostRejectedCount,
                        displayListenerStatus, new ArrayList<>(frameRateDiagnosticEvents),
                        diagnosticEventDropped,
                        initialDisplayModes, afterFrameRateRequestDisplayModes, finalDisplayModes);
            }
        }

        private static void writeRawCsv(File file, Snapshot s) throws IOException {
            try (Writer writer = utf8Writer(file)) {
                writer.write("kind,phase,callback_nano,frame_index,phase_value,interval_ns,total_duration_ns,draw_duration_ns,swap_buffers_duration_ns,gpu_duration_ns,intended_vsync_ns,vsync_ns,deadline_ns,draw_start_nano,draw_end_nano,draw_completion_wall_ns,draw_submission_wall_ns,touch_receipt_nano,touch_event_time_nanos,touch_x,touch_y,touch_toggle,draw_entry_nano,draw_entry_interval_ns\n");
                for (FrameMetricSample sample : s.warmupFrameMetrics) writeCsvFrame(writer, "frame_metrics", "warmup", sample);
                for (FrameMetricSample sample : s.measuredFrameMetrics) writeCsvFrame(writer, "frame_metrics", "measured", sample);
                for (IntervalSample sample : s.warmupIntervals) writeCsvInterval(writer, "warmup", sample);
                for (IntervalSample sample : s.measuredIntervals) writeCsvInterval(writer, "measured", sample);
                for (DrawSample sample : s.warmupDraws) writeCsvDraw(writer, "warmup", sample);
                for (DrawSample sample : s.measuredDraws) writeCsvDraw(writer, "measured", sample);
                for (DrawSample sample : s.warmupSubmissions) writeCsvSubmission(writer, "warmup", sample);
                for (DrawSample sample : s.measuredSubmissions) writeCsvSubmission(writer, "measured", sample);
                for (DrawEntrySample sample : s.warmupDrawEntries) writeCsvDrawEntry(writer, "warmup", sample);
                for (DrawEntrySample sample : s.measuredDrawEntries) writeCsvDrawEntry(writer, "measured", sample);
                for (TouchSample sample : s.touches) writeCsvTouch(writer, sample);
            }
        }

        private static Writer utf8Writer(File file) throws IOException {
            return new BufferedWriter(new OutputStreamWriter(new FileOutputStream(file), StandardCharsets.UTF_8));
        }

        private static void writeCsvFrame(Writer w, String kind, String phase, FrameMetricSample s) throws IOException {
            w.write(kind + "," + phase + "," + s.callbackNano + ",,,,,"
                    + s.totalDuration + "," + s.drawDuration + "," + s.swapBuffersDuration + ","
                    + s.gpuDuration + "," + s.intendedVsync + "," + s.vsync + "," + s.deadline + ",,,,,,,\n");
        }

        private static void writeCsvInterval(Writer w, String phase, IntervalSample s) throws IOException {
            w.write("choreographer," + phase + "," + s.callbackNano + ",,,,,,,,,,,,,,,,,\n");
            // Interval is emitted in the phase_value column in a second compact row
            // to keep the CSV header stable for raw arrays.
            w.write("choreographer_interval," + phase + "," + s.callbackNano + ",," + s.intervalNano + ",,,,,,,,,,,,,,,,\n");
        }

        private static void writeCsvDraw(Writer w, String phase, DrawSample s) throws IOException {
            w.write("draw_completion," + phase + ",," + s.frameIndex + "," + s.phase + ",,,,,,,,,"
                    + s.startNano + "," + s.endNano + "," + s.wallCompletionNano + ",,,,,,\n");
        }

        private static void writeCsvSubmission(Writer w, String phase, DrawSample s) throws IOException {
            w.write("draw_submission," + phase + ",," + s.frameIndex + "," + s.phase + ",,,,,,,,,"
                    + s.startNano + "," + s.endNano + ",," + s.wallCompletionNano + ",,,,,\n");
        }

        private static void writeCsvTouch(Writer w, TouchSample s) throws IOException {
            w.write("touch," + s.phase + ",,,,,,,,,,,,,,,,," + s.receiptNano + ","
                    + s.eventTimeNanos + "," + s.x + "," + s.y + "," + s.toggle + ",,\n");
        }

        private static void writeCsvDrawEntry(Writer w, String phase, DrawEntrySample s)
                throws IOException {
            w.write("draw_entry," + phase + ",,,,,,,,,,,,,,,,,,,,,,,"
                    + s.entryNano + "," + s.intervalNano + "\n");
        }

        private static void writeRawJson(File file, Snapshot s) throws IOException {
            StringBuilder json = new StringBuilder(16_384);
            json.append('{');
            field(json, "schema_version", 1).append(',');
            field(json, "run_id", s.runId).append(',');
            field(json, "mode", s.mode).append(',');
            field(json, "warmup_ms", s.requestedWarmupMs).append(',');
            field(json, "duration_ms", s.requestedDurationMs).append(',');
            json.append("\"frame_rate_request\":");
            appendFrameRateRequest(json, s).append(',');
            json.append("\"frame_rate_diagnostic\":");
            appendFrameRateDiagnostic(json, s).append(',');
            json.append("\"display_modes\":");
            appendDisplayModes(json, s).append(',');
            json.append("\"frame_metrics\":{");
            json.append("\"warmup\":[");
            appendFrameArray(json, s.warmupFrameMetrics);
            json.append("],\"measured\":[");
            appendFrameArray(json, s.measuredFrameMetrics);
            json.append("],\"scope\":\"Window FrameMetrics callbacks; not a GLES_SurfaceView presented-frame measurement\"},");
            json.append("\"frame_intervals\":{");
            json.append("\"warmup\":[");
            appendIntervalArray(json, s.warmupIntervals);
            json.append("],\"measured\":[");
            appendIntervalArray(json, s.measuredIntervals);
            json.append("],\"scope\":\"Choreographer callbacks and intervals; callbacks are not presented-frame proof\"},");
            json.append("\"draw_completion\":{");
            json.append("\"warmup\":[");
            appendDrawArray(json, s.warmupDraws, "draw_completion_wall_ns");
            json.append("],\"measured\":[");
            appendDrawArray(json, s.measuredDraws, "draw_completion_wall_ns");
            json.append("],\"scope\":\"System.nanoTime immediately before glDrawArrays through glFinish; wall completion, not pure GPU time\"},");
            json.append("\"draw_submission\":{");
            json.append("\"warmup\":[");
            appendDrawArray(json, s.warmupSubmissions, "draw_submission_wall_ns");
            json.append("],\"measured\":[");
            appendDrawArray(json, s.measuredSubmissions, "draw_submission_wall_ns");
            json.append("],\"scope\":\"System.nanoTime immediately before glDrawArrays through return from glDrawArrays; no glFinish on this path\"},");
            json.append("\"draw_entry\":{");
            json.append("\"warmup\":[");
            appendDrawEntryArray(json, s.warmupDrawEntries);
            json.append("],\"measured\":[");
            appendDrawEntryArray(json, s.measuredDrawEntries);
            json.append("],\"counts\":{");
            field(json, "warmup", s.warmupDrawEntryCount).append(',');
            field(json, "measured", s.measuredDrawEntryCount).append(',');
            field(json, "warmup_recorded", s.warmupDrawEntries.size()).append(',');
            field(json, "measured_recorded", s.measuredDrawEntries.size()).append(',');
            field(json, "warmup_dropped", s.warmupDrawEntryDropped).append(',');
            field(json, "measured_dropped", s.measuredDrawEntryDropped);
            json.append("},\"measured_window\":");
            appendDrawEntryWindow(json, s);
            json.append(",\"scope\":\"GLSurfaceView.Renderer.onDrawFrame entry timestamps and callback/draw throughput only; not SurfaceFlinger present, game FPS, or physical scanout\"},");
            json.append("\"touch_events\":[");
            appendTouchArray(json, s.touches);
            json.append(']');
            json.append('}');
            try (Writer writer = utf8Writer(file)) {
                writer.write(json.toString());
            }
        }

        private static void writeResultJson(File file, String csvName, String rawJsonName, Snapshot s) throws IOException {
            StringBuilder json = new StringBuilder(8_192);
            json.append('{');
            field(json, "schema_version", 1).append(',');
            field(json, "status", s.status).append(',');
            field(json, "run_id", s.runId).append(',');
            field(json, "mode", s.mode).append(',');
            field(json, "iterations", s.iterations).append(',');
            field(json, "finish_each_frame", s.finishEachFrame).append(',');
            field(json, "requested_warmup_ms", s.requestedWarmupMs).append(',');
            field(json, "requested_duration_ms", s.requestedDurationMs).append(',');
            field(json, "actual_elapsed_ms", Math.max(0L, s.finishNano - s.startNano) / 1_000_000L).append(',');
            json.append("\"timing\":{");
            field(json, "start_system_nano", s.startNano).append(',');
            field(json, "warmup_end_system_nano", s.warmupEndNano).append(',');
            field(json, "measured_end_system_nano", s.measuredEndNano).append(',');
            field(json, "finish_system_nano", s.finishNano);
            json.append("},");
            json.append("\"frame_rate_request\":");
            appendFrameRateRequest(json, s).append(',');
            json.append("\"frame_rate_diagnostic\":");
            appendFrameRateDiagnostic(json, s).append(',');
            json.append("\"display_modes\":");
            appendDisplayModes(json, s).append(',');
            json.append("\"draw_entry\":");
            appendDrawEntrySummary(json, s).append(',');
            json.append("\"scope\":{");
            field(json, "warmup_arrays_separate", true).append(',');
            field(json, "frame_metrics", "Window FrameMetrics callback metrics; durations and vsync/deadline fields are kept raw").append(',');
            field(json, "frame_metrics_is_present_measurement", false).append(',');
            field(json, "choreographer_intervals", "Callback cadence records only; do not equate callbacks with presented frames").append(',');
            field(json, "draw_completion", "System.nanoTime immediately before glDrawArrays through glFinish; includes driver/queue wall completion, not pure GPU time").append(',');
            field(json, "draw_submission", "System.nanoTime immediately before glDrawArrays through return from glDrawArrays; asynchronous submission wall interval when finish_each_frame=false").append(',');
            field(json, "draw_entry", "GLSurfaceView.Renderer.onDrawFrame entry timestamps and callback/draw throughput only; not SurfaceFlinger present, game FPS, or physical scanout").append(',');
            field(json, "draw_entry_is_present_measurement", false);
            json.append("},");
            json.append("\"counts\":{");
            field(json, "frame_metrics_warmup", s.warmupFrameMetrics.size()).append(',');
            field(json, "frame_metrics_measured", s.measuredFrameMetrics.size()).append(',');
            field(json, "frame_intervals_warmup", s.warmupIntervals.size()).append(',');
            field(json, "frame_intervals_measured", s.measuredIntervals.size()).append(',');
            field(json, "draw_completion_warmup", s.warmupDraws.size()).append(',');
            field(json, "draw_completion_measured", s.measuredDraws.size()).append(',');
            field(json, "draw_submission_warmup", s.warmupSubmissions.size()).append(',');
            field(json, "draw_submission_measured", s.measuredSubmissions.size()).append(',');
            field(json, "draw_entry_warmup", s.warmupDrawEntryCount).append(',');
            field(json, "draw_entry_measured", s.measuredDrawEntryCount).append(',');
            field(json, "draw_entry_warmup_recorded", s.warmupDrawEntries.size()).append(',');
            field(json, "draw_entry_measured_recorded", s.measuredDrawEntries.size()).append(',');
            field(json, "touch_events", s.touches.size());
            json.append("},");
            json.append("\"stats\":{");
            json.append("\"frame_metrics_warmup_total_duration_ns\":");
            appendStats(json, frameValues(s.warmupFrameMetrics, 0)).append(',');
            json.append("\"frame_metrics_measured_total_duration_ns\":");
            appendStats(json, frameValues(s.measuredFrameMetrics, 0)).append(',');
            json.append("\"frame_metrics_measured_draw_duration_ns\":");
            appendStats(json, frameValues(s.measuredFrameMetrics, 1)).append(',');
            json.append("\"frame_metrics_measured_swap_buffers_duration_ns\":");
            appendStats(json, frameValues(s.measuredFrameMetrics, 2)).append(',');
            json.append("\"frame_metrics_measured_gpu_duration_ns\":");
            appendStats(json, frameValues(s.measuredFrameMetrics, 3)).append(',');
            json.append("\"draw_completion_warmup_wall_ns\":");
            appendStats(json, drawValues(s.warmupDraws)).append(',');
            json.append("\"draw_completion_measured_wall_ns\":");
            appendStats(json, drawValues(s.measuredDraws)).append(',');
            json.append("\"draw_submission_measured_wall_ns\":");
            appendStats(json, drawValues(s.measuredSubmissions)).append(',');
            json.append("\"draw_entry_warmup_interval_ns\":");
            appendStats(json, drawEntryIntervalValues(s.warmupDrawEntries)).append(',');
            json.append("\"draw_entry_measured_interval_ns\":");
            appendStats(json, drawEntryIntervalValues(s.measuredDrawEntries));
            json.append("},");
            json.append("\"surface\":{");
            field(json, "width", s.surfaceWidth).append(',');
            field(json, "height", s.surfaceHeight).append(',');
            field(json, "view_width", s.viewWidth).append(',');
            field(json, "view_height", s.viewHeight).append(',');
            field(json, "requested_width", GPU_WIDTH).append(',');
            field(json, "requested_height", GPU_HEIGHT).append(',');
            json.append("\"surface_frame\":{");
            field(json, "left", s.surfaceFrameLeft).append(',');
            field(json, "top", s.surfaceFrameTop).append(',');
            field(json, "right", s.surfaceFrameRight).append(',');
            field(json, "bottom", s.surfaceFrameBottom);
            json.append("}");
            json.append("},");
            json.append("\"egl_config\":{");
            field(json, "red_size", s.eglRed).append(',');
            field(json, "green_size", s.eglGreen).append(',');
            field(json, "blue_size", s.eglBlue).append(',');
            field(json, "alpha_size", s.eglAlpha).append(',');
            field(json, "depth_size", s.eglDepth).append(',');
            field(json, "stencil_size", s.eglStencil).append(',');
            field(json, "samples", s.eglSamples).append(',');
            field(json, "sample_buffers", s.eglSampleBuffers).append(',');
            field(json, "preferred_depth_size", PREFERRED_EGL_DEPTH_SIZE).append(',');
            field(json, "requested_stencil_size", REQUIRED_EGL_STENCIL_SIZE).append(',');
            field(json, "requested_samples", REQUIRED_EGL_SAMPLES).append(',');
            field(json, "requested_sample_buffers", REQUIRED_EGL_SAMPLE_BUFFERS).append(',');
            field(json, "renderable_type", s.eglRenderableType).append(',');
            field(json, "surface_type", s.eglSurfaceType).append(',');
            field(json, "chooser_diagnostics", s.eglChooserDiagnostics);
            json.append("},");
            json.append("\"gl\":{");
            field(json, "renderer", s.glRenderer).append(',');
            field(json, "vendor", s.glVendor).append(',');
            field(json, "version", s.glVersion).append(',');
            field(json, "extensions", s.glExtensions).append(',');
            json.append("\"limits\":");
            if (s.glCapabilities == null) {
                json.append("null");
            } else {
                s.glCapabilities.appendJson(json);
            }
            json.append(',');
            json.append("\"extension_enumeration\":");
            if (s.glCapabilities == null) {
                json.append("null");
            } else {
                s.glCapabilities.appendExtensionEnumerationJson(json);
            }
            json.append(',');
            field(json, "timer_query_extension_advertised", s.timerQueryExtension).append(',');
            field(json, "timer_query_samples_collected", false).append(',');
            field(json, "timer_query_note", "No timer-query sample is reported unless a supported Java GLES entry point is available; wall draw completion remains authoritative");
            json.append("},");
            field(json, "gl_error_count", s.glErrorCount).append(',');
            json.append("\"gl_error_details\":[");
            appendStringArray(json, s.glErrorDetails);
            json.append("],");
            json.append("\"files\":{");
            field(json, "raw_samples_csv", csvName).append(',');
            field(json, "raw_samples_json", rawJsonName).append(',');
            field(json, "private_app_files_only", true).append(',');
            field(json, "marker_contract", "screenshot top-left barcode centers y=8 at x=bit*16+8; magenta validation center x=8,y=40; touch square center x=1568,y=32");
            json.append("}");
            json.append('}');
            try (Writer writer = utf8Writer(file)) {
                writer.write(json.toString());
            }
        }

        private static StringBuilder appendFrameRateRequest(StringBuilder out, Snapshot s) {
            out.append('{');
            field(out, "target_provided", s.targetFpsProvided).append(',');
            out.append("\"requested_fps\":");
            if (s.targetFps >= MIN_TARGET_FPS && s.targetFps <= MAX_TARGET_FPS) {
                out.append(s.targetFps);
            } else {
                out.append("null");
            }
            out.append(',');
            field(out, "status", s.frameRateRequestStatus).append(',');
            field(out, "setFrameRate_called", s.frameRateRequestCalled).append(',');
            field(out, "surface_valid", s.frameRateRequestSurfaceValid).append(',');
            field(out, "error", s.frameRateRequestError);
            out.append('}');
            return out;
        }

        private static StringBuilder appendFrameRateDiagnostic(StringBuilder out, Snapshot s) {
            out.append('{');
            field(out, "strategy", s.targetFpsStrategy).append(',');
            field(out, "strategy_requested", s.targetFpsStrategyProvided).append(',');
            field(out, "strategy_error", s.targetFpsStrategyError).append(',');
            field(out, "setFrameRate_attempt_count", s.frameRateRequestAttemptCount).append(',');
            field(out, "reapply_post_count", s.reapplyAfterFirstSwapPostCount).append(',');
            field(out, "display_change_reapply_enabled",
                    TARGET_FPS_STRATEGY_REAPPLY_AFTER_FIRST_SWAP.equals(s.targetFpsStrategy)).append(',');
            field(out, "display_change_reapply_budget", DISPLAY_RATE_REAPPLY_BUDGET).append(',');
            field(out, "display_change_reapply_early_retry_budget",
                    FrameRateReapplyPolicy.DEFAULT_EARLY_CALLBACK_RETRY_BUDGET).append(',');
            field(out, "display_change_reapply_post_count", s.displayChangeReapplyPostCount).append(',');
            field(out, "display_change_reapply_coalesced_count",
                    s.displayChangeReapplyCoalescedCount).append(',');
            field(out, "display_change_reapply_budget_exhausted_count",
                    s.displayChangeReapplyBudgetExhaustedCount).append(',');
            field(out, "display_change_reapply_stale_callback_count",
                    s.displayChangeReapplyStaleCallbackCount).append(',');
            field(out, "display_change_reapply_callback_count",
                    s.displayChangeReapplyCallbackCount).append(',');
            field(out, "display_change_reapply_executed_count",
                    s.displayChangeReapplyExecutedCount).append(',');
            field(out, "display_change_reapply_too_early_count",
                    s.displayChangeReapplyTooEarlyCount).append(',');
            field(out, "display_change_reapply_early_retry_exhausted_count",
                    s.displayChangeReapplyEarlyRetryExhaustedCount).append(',');
            field(out, "display_change_reapply_early_retry_post_count",
                    s.displayChangeReapplyEarlyRetryPostCount).append(',');
            field(out, "display_change_reapply_early_retry_post_rejected_count",
                    s.displayChangeReapplyEarlyRetryPostRejectedCount).append(',');
            field(out, "display_listener_status", s.displayListenerStatus).append(',');
            field(out, "event_count", s.frameRateDiagnosticEvents.size()).append(',');
            field(out, "event_dropped", s.frameRateDiagnosticDropped).append(',');
            out.append("\"events\":[");
            for (int i = 0; i < s.frameRateDiagnosticEvents.size(); i++) {
                if (i > 0) out.append(',');
                appendFrameRateDiagnosticEvent(out, s.frameRateDiagnosticEvents.get(i));
            }
            out.append("],");
            field(out, "scope", "Bounded Surface.setFrameRate, SurfaceView lifecycle, DisplayManager, and first two GLSurfaceView.Renderer.onDrawFrame callback events; the second draw entry is an observed Java callback boundary after the first callback returned, not physical scanout");
            out.append('}');
            return out;
        }

        private static StringBuilder appendFrameRateDiagnosticEvent(StringBuilder out,
                FrameRateDiagnosticEvent event) {
            out.append('{');
            field(out, "kind", event.kind).append(',');
            field(out, "timestamp_nano", event.timestampNano).append(',');
            field(out, "ordinal", event.ordinal).append(',');
            field(out, "attempt", event.attempt).append(',');
            field(out, "display_id", event.displayId).append(',');
            field(out, "width", event.width).append(',');
            field(out, "height", event.height).append(',');
            field(out, "requested_fps", event.requestedFps).append(',');
            out.append("\"mode_hz\":");
            appendNullableFloat(out, event.modeHz).append(',');
            out.append("\"display_api_hz\":");
            appendNullableFloat(out, event.displayApiHz).append(',');
            field(out, "strategy", event.strategy).append(',');
            field(out, "trigger", event.trigger).append(',');
            field(out, "outcome", event.outcome);
            out.append('}');
            return out;
        }

        private static StringBuilder appendDisplayModes(StringBuilder out, Snapshot s) {
            DisplaySnapshot latest = s.finalDisplayModes != null ? s.finalDisplayModes
                    : (s.afterFrameRateRequestDisplayModes != null
                    ? s.afterFrameRateRequestDisplayModes : s.initialDisplayModes);
            out.append('{');
            out.append("\"supported\":");
            appendDisplayModeList(out, latest == null ? null : latest.supported);
            out.append(",\"active\":");
            appendDisplayMode(out, latest == null ? null : latest.active);
            out.append(",\"getRefreshRate\":");
            appendNullableFloat(out, latest == null ? -1.0f : latest.getRefreshRate);
            out.append(",\"observations\":{");
            out.append("\"initial\":");
            appendDisplaySnapshot(out, s.initialDisplayModes).append(',');
            out.append("\"after_frame_rate_request\":");
            appendDisplaySnapshot(out, s.afterFrameRateRequestDisplayModes).append(',');
            out.append("\"finish\":");
            appendDisplaySnapshot(out, s.finalDisplayModes);
            out.append("},\"scope\":\"Android Display supported/active mode metadata; getRefreshRate() is the Display API value and does not prove physical scanout\"");
            out.append('}');
            return out;
        }

        private static StringBuilder appendDisplaySnapshot(StringBuilder out, DisplaySnapshot snapshot) {
            if (snapshot == null) return out.append("null");
            out.append('{');
            out.append("\"supported\":");
            appendDisplayModeList(out, snapshot.supported);
            out.append(",\"active\":");
            appendDisplayMode(out, snapshot.active);
            out.append(",\"getRefreshRate\":");
            appendNullableFloat(out, snapshot.getRefreshRate).append(',');
            field(out, "available", snapshot.available).append(',');
            field(out, "error", snapshot.error);
            out.append('}');
            return out;
        }

        private static void appendDisplayModeList(StringBuilder out, List<DisplayModeSample> modes) {
            out.append('[');
            if (modes != null) {
                for (int i = 0; i < modes.size(); i++) {
                    if (i > 0) out.append(',');
                    appendDisplayMode(out, modes.get(i));
                }
            }
            out.append(']');
        }

        private static StringBuilder appendDisplayMode(StringBuilder out, DisplayModeSample mode) {
            if (mode == null) return out.append("null");
            out.append('{');
            field(out, "id", mode.id).append(',');
            field(out, "width", mode.width).append(',');
            field(out, "height", mode.height).append(',');
            out.append("\"refreshRate\":");
            appendNullableFloat(out, mode.refreshRate);
            out.append('}');
            return out;
        }

        private static StringBuilder appendNullableFloat(StringBuilder out, float value) {
            return Float.isFinite(value) && value >= 0.0f
                    ? out.append(value) : out.append("null");
        }

        private static StringBuilder appendDrawEntrySummary(StringBuilder out, Snapshot s) {
            out.append('{');
            field(out, "warmup_count", s.warmupDrawEntryCount).append(',');
            field(out, "measured_count", s.measuredDrawEntryCount).append(',');
            field(out, "warmup_recorded", s.warmupDrawEntries.size()).append(',');
            field(out, "measured_recorded", s.measuredDrawEntries.size()).append(',');
            field(out, "warmup_dropped", s.warmupDrawEntryDropped).append(',');
            field(out, "measured_dropped", s.measuredDrawEntryDropped).append(',');
            out.append("\"measured_window\":");
            appendDrawEntryWindow(out, s).append(',');
            field(out, "scope", "GLSurfaceView.Renderer.onDrawFrame entry timestamps; callback/draw throughput only; not SurfaceFlinger present, game FPS, or physical scanout");
            out.append('}');
            return out;
        }

        private static StringBuilder appendDrawEntryWindow(StringBuilder out, Snapshot s) {
            long scheduledStart = s.warmupEndNano;
            long scheduledEnd = s.finishNano > 0L ? Math.min(s.finishNano, s.measuredEndNano)
                    : s.measuredEndNano;
            long scheduledWall = Math.max(0L, scheduledEnd - scheduledStart);
            long observedWall = s.measuredFirstDrawEntryNano >= 0L
                    && s.measuredLastDrawEntryNano >= s.measuredFirstDrawEntryNano
                    ? s.measuredLastDrawEntryNano - s.measuredFirstDrawEntryNano : 0L;
            out.append('{');
            field(out, "scheduled_start_nano", scheduledStart).append(',');
            field(out, "scheduled_end_nano", scheduledEnd).append(',');
            field(out, "scheduled_wall_ns", scheduledWall).append(',');
            field(out, "first_entry_nano", s.measuredFirstDrawEntryNano).append(',');
            field(out, "last_entry_nano", s.measuredLastDrawEntryNano).append(',');
            field(out, "observed_wall_ns", observedWall);
            out.append('}');
            return out;
        }

        private static void appendDrawEntryArray(StringBuilder out, List<DrawEntrySample> samples) {
            for (int i = 0; i < samples.size(); i++) {
                if (i > 0) out.append(',');
                DrawEntrySample sample = samples.get(i);
                out.append('{');
                field(out, "entry_nano", sample.entryNano).append(',');
                field(out, "interval_ns", sample.intervalNano);
                out.append('}');
            }
        }

        private static long[] frameValues(List<FrameMetricSample> samples, int metric) {
            long[] values = new long[samples.size()];
            int count = 0;
            for (FrameMetricSample sample : samples) {
                long value = sample.value(metric);
                if (value >= 0L) values[count++] = value;
            }
            return Arrays.copyOf(values, count);
        }

        private static long[] drawValues(List<DrawSample> samples) {
            long[] values = new long[samples.size()];
            for (int i = 0; i < samples.size(); i++) values[i] = samples.get(i).wallCompletionNano;
            return values;
        }

        private static long[] drawEntryIntervalValues(List<DrawEntrySample> samples) {
            long[] values = new long[samples.size()];
            int count = 0;
            for (DrawEntrySample sample : samples) {
                if (sample.intervalNano >= 0L) values[count++] = sample.intervalNano;
            }
            return Arrays.copyOf(values, count);
        }

        private static StringBuilder appendStats(StringBuilder out, long[] values) {
            if (values.length == 0) return out.append("{\"count\":0,\"min_ns\":null,\"p50_ns\":null,\"p95_ns\":null,\"max_ns\":null,\"mean_ns\":null}");
            long[] sorted = values.clone();
            Arrays.sort(sorted);
            long total = 0L;
            for (long value : sorted) total += value;
            long p50 = sorted[(int) Math.min(sorted.length - 1, Math.round((sorted.length - 1) * 0.50f))];
            long p95 = sorted[(int) Math.min(sorted.length - 1, Math.round((sorted.length - 1) * 0.95f))];
            out.append("{\"count\":").append(sorted.length)
                    .append(",\"min_ns\":").append(sorted[0])
                    .append(",\"p50_ns\":").append(p50)
                    .append(",\"p95_ns\":").append(p95)
                    .append(",\"max_ns\":").append(sorted[sorted.length - 1])
                    .append(",\"mean_ns\":").append(total / (double) sorted.length).append('}');
            return out;
        }

        private static void appendFrameArray(StringBuilder out, List<FrameMetricSample> samples) {
            for (int i = 0; i < samples.size(); i++) {
                if (i > 0) out.append(',');
                FrameMetricSample s = samples.get(i);
                out.append('{');
                field(out, "callback_nano", s.callbackNano).append(',');
                field(out, "total_duration_ns", s.totalDuration).append(',');
                field(out, "draw_duration_ns", s.drawDuration).append(',');
                field(out, "swap_buffers_duration_ns", s.swapBuffersDuration).append(',');
                field(out, "gpu_duration_ns", s.gpuDuration).append(',');
                field(out, "intended_vsync_ns", s.intendedVsync).append(',');
                field(out, "vsync_ns", s.vsync).append(',');
                field(out, "deadline_ns", s.deadline).append(',');
                field(out, "TOTAL_DURATION", s.totalDuration).append(',');
                field(out, "DRAW_DURATION", s.drawDuration).append(',');
                field(out, "SWAP_BUFFERS_DURATION", s.swapBuffersDuration).append(',');
                field(out, "GPU_DURATION", s.gpuDuration).append(',');
                field(out, "VSYNC_TIMESTAMP", s.vsync).append(',');
                field(out, "DEADLINE", s.deadline);
                out.append('}');
            }
        }

        private static void appendIntervalArray(StringBuilder out, List<IntervalSample> samples) {
            for (int i = 0; i < samples.size(); i++) {
                if (i > 0) out.append(',');
                IntervalSample s = samples.get(i);
                out.append('{');
                field(out, "callback_nano", s.callbackNano).append(',');
                field(out, "interval_ns", s.intervalNano);
                out.append('}');
            }
        }

        private static void appendDrawArray(StringBuilder out, List<DrawSample> samples,
                String wallFieldName) {
            for (int i = 0; i < samples.size(); i++) {
                if (i > 0) out.append(',');
                DrawSample s = samples.get(i);
                out.append('{');
                field(out, "frame_index", s.frameIndex).append(',');
                field(out, "phase", s.phase).append(',');
                field(out, "draw_start_nano", s.startNano).append(',');
                field(out, "draw_end_nano", s.endNano).append(',');
                field(out, wallFieldName, s.wallCompletionNano);
                out.append('}');
            }
        }

        private static void appendTouchArray(StringBuilder out, List<TouchSample> samples) {
            for (int i = 0; i < samples.size(); i++) {
                if (i > 0) out.append(',');
                TouchSample s = samples.get(i);
                out.append('{');
                field(out, "receipt_nano", s.receiptNano).append(',');
                field(out, "event_time_nanos", s.eventTimeNanos).append(',');
                field(out, "x", s.x).append(',');
                field(out, "y", s.y).append(',');
                field(out, "toggle", s.toggle).append(',');
                field(out, "phase", s.phase);
                out.append('}');
            }
        }

        private static void appendStringArray(StringBuilder out, List<String> values) {
            for (int i = 0; i < values.size(); i++) {
                if (i > 0) out.append(',');
                out.append(quote(values.get(i)));
            }
        }

        private static StringBuilder field(StringBuilder out, String key, String value) {
            return out.append(quote(key)).append(':').append(quote(value));
        }

        private static StringBuilder field(StringBuilder out, String key, long value) {
            return out.append(quote(key)).append(':').append(value);
        }

        private static StringBuilder field(StringBuilder out, String key, int value) {
            return out.append(quote(key)).append(':').append(value);
        }

        private static StringBuilder field(StringBuilder out, String key, float value) {
            return out.append(quote(key)).append(':').append(value);
        }

        private static StringBuilder field(StringBuilder out, String key, boolean value) {
            return out.append(quote(key)).append(':').append(value);
        }

        private static String quote(String value) {
            if (value == null) return "null";
            StringBuilder out = new StringBuilder(value.length() + 2).append('"');
            for (int i = 0; i < value.length(); i++) {
                char c = value.charAt(i);
                switch (c) {
                    case '\\': out.append("\\\\"); break;
                    case '"': out.append("\\\""); break;
                    case '\n': out.append("\\n"); break;
                    case '\r': out.append("\\r"); break;
                    case '\t': out.append("\\t"); break;
                    default:
                        if (c < 0x20) out.append(String.format(Locale.US, "\\u%04x", (int) c));
                        else out.append(c);
                }
            }
            return out.append('"').toString();
        }

        static final class WriteResult {
            final String resultPath;
            final String csvPath;
            final String rawJsonPath;
            final String status;
            final Throwable error;

            WriteResult(String resultPath, String csvPath, String rawJsonPath,
                    String status, Throwable error) {
                this.resultPath = resultPath;
                this.csvPath = csvPath;
                this.rawJsonPath = rawJsonPath;
                this.status = status;
                this.error = error;
            }

            String toLogLine() {
                return "run_id=" + new File(resultPath).getName().replace("results-", "").replace(".json", "")
                        + " status=" + status + " result=" + resultPath
                        + " raw_csv=" + csvPath + " raw_json=" + rawJsonPath;
            }
        }

        private static final class Snapshot {
            final String runId;
            final String mode;
            final int iterations;
            final long requestedWarmupMs;
            final long requestedDurationMs;
            final boolean finishEachFrame;
            final long startNano;
            final long warmupEndNano;
            final long measuredEndNano;
            final long finishNano;
            final String status;
            final List<FrameMetricSample> warmupFrameMetrics;
            final List<FrameMetricSample> measuredFrameMetrics;
            final List<IntervalSample> warmupIntervals;
            final List<IntervalSample> measuredIntervals;
            final List<DrawSample> warmupDraws;
            final List<DrawSample> measuredDraws;
            final List<DrawSample> warmupSubmissions;
            final List<DrawSample> measuredSubmissions;
            final List<DrawEntrySample> warmupDrawEntries;
            final List<DrawEntrySample> measuredDrawEntries;
            final long warmupDrawEntryCount;
            final long measuredDrawEntryCount;
            final long warmupDrawEntryDropped;
            final long measuredDrawEntryDropped;
            final long measuredFirstDrawEntryNano;
            final long measuredLastDrawEntryNano;
            final List<TouchSample> touches;
            final List<String> glErrorDetails;
            final int surfaceWidth;
            final int surfaceHeight;
            final int viewWidth;
            final int viewHeight;
            final int surfaceFrameLeft;
            final int surfaceFrameTop;
            final int surfaceFrameRight;
            final int surfaceFrameBottom;
            final int eglRed;
            final int eglGreen;
            final int eglBlue;
            final int eglAlpha;
            final int eglDepth;
            final int eglStencil;
            final int eglSamples;
            final int eglSampleBuffers;
            final int eglRenderableType;
            final int eglSurfaceType;
            final String eglChooserDiagnostics;
            final int glErrorCount;
            final String glRenderer;
            final String glVersion;
            final String glVendor;
            final String glExtensions;
            final GlesCapabilitySnapshot glCapabilities;
            final boolean timerQueryExtension;
            final boolean targetFpsProvided;
            final int targetFps;
            final String targetFpsStrategy;
            final boolean targetFpsStrategyProvided;
            final String targetFpsStrategyError;
            final String frameRateRequestStatus;
            final boolean frameRateRequestCalled;
            final boolean frameRateRequestSurfaceValid;
            final String frameRateRequestError;
            final int frameRateRequestAttemptCount;
            final int reapplyAfterFirstSwapPostCount;
            final int displayChangeReapplyPostCount;
            final int displayChangeReapplyCoalescedCount;
            final int displayChangeReapplyBudgetExhaustedCount;
            final int displayChangeReapplyStaleCallbackCount;
            final int displayChangeReapplyCallbackCount;
            final int displayChangeReapplyExecutedCount;
            final int displayChangeReapplyTooEarlyCount;
            final int displayChangeReapplyEarlyRetryExhaustedCount;
            final int displayChangeReapplyEarlyRetryPostCount;
            final int displayChangeReapplyEarlyRetryPostRejectedCount;
            final String displayListenerStatus;
            final List<FrameRateDiagnosticEvent> frameRateDiagnosticEvents;
            final int frameRateDiagnosticDropped;
            final DisplaySnapshot initialDisplayModes;
            final DisplaySnapshot afterFrameRateRequestDisplayModes;
            final DisplaySnapshot finalDisplayModes;

            Snapshot(String runId, String mode, int iterations, long requestedWarmupMs,
                    long requestedDurationMs, long startNano, long warmupEndNano,
                    long measuredEndNano, long finishNano, String status,
                    List<FrameMetricSample> warmupFrameMetrics,
                    List<FrameMetricSample> measuredFrameMetrics,
                    List<IntervalSample> warmupIntervals, List<IntervalSample> measuredIntervals,
                    List<DrawSample> warmupDraws, List<DrawSample> measuredDraws,
                    List<DrawSample> warmupSubmissions, List<DrawSample> measuredSubmissions,
                    List<DrawEntrySample> warmupDrawEntries,
                    List<DrawEntrySample> measuredDrawEntries,
                    long warmupDrawEntryCount, long measuredDrawEntryCount,
                    long warmupDrawEntryDropped, long measuredDrawEntryDropped,
                    long measuredFirstDrawEntryNano, long measuredLastDrawEntryNano,
                    List<TouchSample> touches, List<String> glErrorDetails,
                    int surfaceWidth, int surfaceHeight, int viewWidth, int viewHeight,
                    int surfaceFrameLeft, int surfaceFrameTop, int surfaceFrameRight,
                    int surfaceFrameBottom, int eglRed, int eglGreen,
                    int eglBlue, int eglAlpha, int eglDepth, int eglStencil, int eglSamples,
                    int eglSampleBuffers, int eglRenderableType, int eglSurfaceType,
                    String eglChooserDiagnostics, int glErrorCount, String glRenderer,
                    String glVersion, String glVendor, String glExtensions,
                    GlesCapabilitySnapshot glCapabilities, boolean timerQueryExtension,
                    boolean finishEachFrame,
                    boolean targetFpsProvided, int targetFps, String frameRateRequestStatus,
                    boolean frameRateRequestCalled, boolean frameRateRequestSurfaceValid,
                    String frameRateRequestError, String targetFpsStrategy,
                    boolean targetFpsStrategyProvided, String targetFpsStrategyError,
                    int frameRateRequestAttemptCount, int reapplyAfterFirstSwapPostCount,
                    int displayChangeReapplyPostCount,
                    int displayChangeReapplyCoalescedCount,
                    int displayChangeReapplyBudgetExhaustedCount,
                    int displayChangeReapplyStaleCallbackCount,
                    int displayChangeReapplyCallbackCount,
                    int displayChangeReapplyExecutedCount,
                    int displayChangeReapplyTooEarlyCount,
                    int displayChangeReapplyEarlyRetryExhaustedCount,
                    int displayChangeReapplyEarlyRetryPostCount,
                    int displayChangeReapplyEarlyRetryPostRejectedCount,
                    String displayListenerStatus, List<FrameRateDiagnosticEvent> frameRateDiagnosticEvents,
                    int frameRateDiagnosticDropped, DisplaySnapshot initialDisplayModes,
                    DisplaySnapshot afterFrameRateRequestDisplayModes,
                    DisplaySnapshot finalDisplayModes) {
                this.runId = runId;
                this.mode = mode;
                this.iterations = iterations;
                this.requestedWarmupMs = requestedWarmupMs;
                this.requestedDurationMs = requestedDurationMs;
                this.finishEachFrame = finishEachFrame;
                this.startNano = startNano;
                this.warmupEndNano = warmupEndNano;
                this.measuredEndNano = measuredEndNano;
                this.finishNano = finishNano;
                this.status = status;
                this.warmupFrameMetrics = warmupFrameMetrics;
                this.measuredFrameMetrics = measuredFrameMetrics;
                this.warmupIntervals = warmupIntervals;
                this.measuredIntervals = measuredIntervals;
                this.warmupDraws = warmupDraws;
                this.measuredDraws = measuredDraws;
                this.warmupSubmissions = warmupSubmissions;
                this.measuredSubmissions = measuredSubmissions;
                this.warmupDrawEntries = warmupDrawEntries;
                this.measuredDrawEntries = measuredDrawEntries;
                this.warmupDrawEntryCount = warmupDrawEntryCount;
                this.measuredDrawEntryCount = measuredDrawEntryCount;
                this.warmupDrawEntryDropped = warmupDrawEntryDropped;
                this.measuredDrawEntryDropped = measuredDrawEntryDropped;
                this.measuredFirstDrawEntryNano = measuredFirstDrawEntryNano;
                this.measuredLastDrawEntryNano = measuredLastDrawEntryNano;
                this.touches = touches;
                this.glErrorDetails = glErrorDetails;
                this.surfaceWidth = surfaceWidth;
                this.surfaceHeight = surfaceHeight;
                this.viewWidth = viewWidth;
                this.viewHeight = viewHeight;
                this.surfaceFrameLeft = surfaceFrameLeft;
                this.surfaceFrameTop = surfaceFrameTop;
                this.surfaceFrameRight = surfaceFrameRight;
                this.surfaceFrameBottom = surfaceFrameBottom;
                this.eglRed = eglRed;
                this.eglGreen = eglGreen;
                this.eglBlue = eglBlue;
                this.eglAlpha = eglAlpha;
                this.eglDepth = eglDepth;
                this.eglStencil = eglStencil;
                this.eglSamples = eglSamples;
                this.eglSampleBuffers = eglSampleBuffers;
                this.eglRenderableType = eglRenderableType;
                this.eglSurfaceType = eglSurfaceType;
                this.eglChooserDiagnostics = eglChooserDiagnostics;
                this.glErrorCount = glErrorCount;
                this.glRenderer = glRenderer;
                this.glVersion = glVersion;
                this.glVendor = glVendor;
                this.glExtensions = glExtensions;
                this.glCapabilities = glCapabilities;
                this.timerQueryExtension = timerQueryExtension;
                this.targetFpsProvided = targetFpsProvided;
                this.targetFps = targetFps;
                this.targetFpsStrategy = targetFpsStrategy;
                this.targetFpsStrategyProvided = targetFpsStrategyProvided;
                this.targetFpsStrategyError = targetFpsStrategyError;
                this.frameRateRequestStatus = frameRateRequestStatus;
                this.frameRateRequestCalled = frameRateRequestCalled;
                this.frameRateRequestSurfaceValid = frameRateRequestSurfaceValid;
                this.frameRateRequestError = frameRateRequestError;
                this.frameRateRequestAttemptCount = frameRateRequestAttemptCount;
                this.reapplyAfterFirstSwapPostCount = reapplyAfterFirstSwapPostCount;
                this.displayChangeReapplyPostCount = displayChangeReapplyPostCount;
                this.displayChangeReapplyCoalescedCount = displayChangeReapplyCoalescedCount;
                this.displayChangeReapplyBudgetExhaustedCount = displayChangeReapplyBudgetExhaustedCount;
                this.displayChangeReapplyStaleCallbackCount = displayChangeReapplyStaleCallbackCount;
                this.displayChangeReapplyCallbackCount = displayChangeReapplyCallbackCount;
                this.displayChangeReapplyExecutedCount = displayChangeReapplyExecutedCount;
                this.displayChangeReapplyTooEarlyCount = displayChangeReapplyTooEarlyCount;
                this.displayChangeReapplyEarlyRetryExhaustedCount =
                        displayChangeReapplyEarlyRetryExhaustedCount;
                this.displayChangeReapplyEarlyRetryPostCount = displayChangeReapplyEarlyRetryPostCount;
                this.displayChangeReapplyEarlyRetryPostRejectedCount =
                        displayChangeReapplyEarlyRetryPostRejectedCount;
                this.displayListenerStatus = displayListenerStatus;
                this.frameRateDiagnosticEvents = frameRateDiagnosticEvents;
                this.frameRateDiagnosticDropped = frameRateDiagnosticDropped;
                this.initialDisplayModes = initialDisplayModes;
                this.afterFrameRateRequestDisplayModes = afterFrameRateRequestDisplayModes;
                this.finalDisplayModes = finalDisplayModes;
            }
        }

        private static final class FrameMetricSample {
            final long callbackNano;
            final long totalDuration;
            final long drawDuration;
            final long swapBuffersDuration;
            final long gpuDuration;
            final long intendedVsync;
            final long vsync;
            final long deadline;

            FrameMetricSample(long callbackNano, long totalDuration, long drawDuration,
                    long swapBuffersDuration, long gpuDuration, long intendedVsync,
                    long vsync, long deadline) {
                this.callbackNano = callbackNano;
                this.totalDuration = totalDuration;
                this.drawDuration = drawDuration;
                this.swapBuffersDuration = swapBuffersDuration;
                this.gpuDuration = gpuDuration;
                this.intendedVsync = intendedVsync;
                this.vsync = vsync;
                this.deadline = deadline;
            }

            long value(int metric) {
                switch (metric) {
                    case 0: return totalDuration;
                    case 1: return drawDuration;
                    case 2: return swapBuffersDuration;
                    case 3: return gpuDuration;
                    default: return -1L;
                }
            }
        }

        private static final class IntervalSample {
            final long callbackNano;
            final long intervalNano;

            IntervalSample(long callbackNano, long intervalNano) {
                this.callbackNano = callbackNano;
                this.intervalNano = intervalNano;
            }
        }

        private static final class DrawSample {
            final int frameIndex;
            final float phase;
            final long startNano;
            final long endNano;
            final long wallCompletionNano;

            DrawSample(int frameIndex, float phase, long startNano, long endNano,
                    long wallCompletionNano) {
                this.frameIndex = frameIndex;
                this.phase = phase;
                this.startNano = startNano;
                this.endNano = endNano;
                this.wallCompletionNano = wallCompletionNano;
            }
        }

        private static final class DrawEntrySample {
            final long entryNano;
            final long intervalNano;

            DrawEntrySample(long entryNano, long intervalNano) {
                this.entryNano = entryNano;
                this.intervalNano = intervalNano;
            }
        }

        /**
         * Small, bounded events around the target-fps request. These are
         * lifecycle and callback observations only; they are deliberately not
         * sampled from every rendered frame and never claim physical scanout.
         */
        private static final class FrameRateDiagnosticEvent {
            final String kind;
            final long timestampNano;
            final int ordinal;
            final int attempt;
            final int displayId;
            final int width;
            final int height;
            final int requestedFps;
            final float modeHz;
            final float displayApiHz;
            final String strategy;
            final String trigger;
            final String outcome;

            FrameRateDiagnosticEvent(String kind, long timestampNano, int ordinal, int attempt,
                    int displayId, int width, int height, int requestedFps, float modeHz,
                    float displayApiHz, String strategy, String trigger, String outcome) {
                this.kind = kind;
                this.timestampNano = timestampNano;
                this.ordinal = ordinal;
                this.attempt = attempt;
                this.displayId = displayId;
                this.width = width;
                this.height = height;
                this.requestedFps = requestedFps;
                this.modeHz = modeHz;
                this.displayApiHz = displayApiHz;
                this.strategy = strategy == null ? "" : strategy;
                this.trigger = trigger == null ? "" : trigger;
                this.outcome = outcome == null ? "" : outcome;
            }

            static FrameRateDiagnosticEvent surfaceChanged(long timestampNano, int width,
                    int height, Display display, String strategy) {
                return new FrameRateDiagnosticEvent("surface_changed", timestampNano, 0, 0,
                        displayId(display), width, height, -1, modeHz(display), apiHz(display),
                        strategy, "surface", "observed");
            }

            static FrameRateDiagnosticEvent drawEntry(long timestampNano, int ordinal,
                    Display display, String strategy) {
                return new FrameRateDiagnosticEvent("draw_entry", timestampNano, ordinal, 0,
                        displayId(display), -1, -1, -1, modeHz(display), apiHz(display),
                        strategy, "draw-entry", "observed");
            }

            static FrameRateDiagnosticEvent displayChanged(long timestampNano, int displayId,
                    Display display, String strategy) {
                return new FrameRateDiagnosticEvent("display_changed", timestampNano, 0, 0,
                        displayId, -1, -1, -1, modeHz(display), apiHz(display), strategy,
                        "display-change", "observed");
            }

            static FrameRateDiagnosticEvent setFrameRateAttempt(long timestampNano, int attempt,
                    int requestedFps, Display display, String strategy, String trigger) {
                return new FrameRateDiagnosticEvent("set_frame_rate_attempt", timestampNano,
                        0, attempt, displayId(display), -1, -1, requestedFps, modeHz(display),
                        apiHz(display), strategy, trigger, "called");
            }

            static FrameRateDiagnosticEvent reapplyPost(long timestampNano, Display display,
                    String strategy, boolean posted, String trigger, String outcome) {
                return new FrameRateDiagnosticEvent("reapply_post", timestampNano, 0, 0,
                        displayId(display), -1, -1, -1, modeHz(display), apiHz(display), strategy,
                        trigger, outcome == null ? (posted ? "scheduled" : "rejected") : outcome);
            }

            private static int displayId(Display display) {
                return display == null ? -1 : display.getDisplayId();
            }

            private static float modeHz(Display display) {
                try {
                    Display.Mode mode = display == null ? null : display.getMode();
                    return mode == null ? -1.0f : mode.getRefreshRate();
                } catch (Throwable ignored) {
                    return -1.0f;
                }
            }

            private static float apiHz(Display display) {
                try {
                    return display == null ? -1.0f : display.getRefreshRate();
                } catch (Throwable ignored) {
                    return -1.0f;
                }
            }
        }

        private static final class DisplayModeSample {
            final int id;
            final int width;
            final int height;
            final float refreshRate;

            DisplayModeSample(int id, int width, int height, float refreshRate) {
                this.id = id;
                this.width = width;
                this.height = height;
                this.refreshRate = refreshRate;
            }

            static DisplayModeSample from(Display.Mode mode) {
                return mode == null ? null : new DisplayModeSample(mode.getModeId(),
                        mode.getPhysicalWidth(), mode.getPhysicalHeight(), mode.getRefreshRate());
            }
        }

        private static final class DisplaySnapshot {
            final List<DisplayModeSample> supported;
            final DisplayModeSample active;
            final float getRefreshRate;
            final boolean available;
            final String error;

            DisplaySnapshot(List<DisplayModeSample> supported, DisplayModeSample active,
                    float getRefreshRate, boolean available, String error) {
                this.supported = supported;
                this.active = active;
                this.getRefreshRate = getRefreshRate;
                this.available = available;
                this.error = error == null ? "" : error;
            }

            static DisplaySnapshot capture(Display display) {
                if (display == null) {
                    return new DisplaySnapshot(Collections.emptyList(), null, -1.0f, false,
                            "Display unavailable");
                }
                try {
                    List<DisplayModeSample> modes = new ArrayList<>();
                    Display.Mode[] supportedModes = display.getSupportedModes();
                    if (supportedModes != null) {
                        for (Display.Mode mode : supportedModes) {
                            DisplayModeSample sample = DisplayModeSample.from(mode);
                            if (sample != null) modes.add(sample);
                        }
                    }
                    return new DisplaySnapshot(Collections.unmodifiableList(modes),
                            DisplayModeSample.from(display.getMode()), display.getRefreshRate(),
                            true, "");
                } catch (Throwable error) {
                    return new DisplaySnapshot(Collections.emptyList(), null, -1.0f, false,
                            error.getClass().getSimpleName() + ": " + String.valueOf(error.getMessage()));
                }
            }
        }

        private static final class TouchSample {
            final long receiptNano;
            final long eventTimeNanos;
            final float x;
            final float y;
            final int toggle;
            final String phase;

            TouchSample(long receiptNano, long eventTimeNanos, float x, float y,
                    int toggle, String phase) {
                this.receiptNano = receiptNano;
                this.eventTimeNanos = eventTimeNanos;
                this.x = x;
                this.y = y;
                this.toggle = toggle;
                this.phase = phase;
            }
        }
    }
}
