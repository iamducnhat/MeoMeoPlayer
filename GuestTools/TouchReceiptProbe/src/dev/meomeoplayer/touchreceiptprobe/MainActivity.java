package dev.meomeoplayer.touchreceiptprobe;

import android.app.Activity;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.Paint;
import android.graphics.Point;
import android.graphics.Rect;
import android.graphics.Typeface;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.Display;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowMetrics;
import android.widget.FrameLayout;

import java.io.BufferedWriter;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStreamWriter;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import java.util.regex.Pattern;

/**
 * A deliberately small, orientation-neutral guest-side touch receipt probe.
 *
 * <p>The Activity does not hide system bars, force an orientation, request a
 * permission, or create a fixed-size Surface. Android therefore owns the
 * window geometry and may recreate the Activity when WMS changes rotation.
 * Every line written to the private files directory carries the run ID and a
 * complete window/display snapshot so a host can compare it with its own
 * logical-to-physical mapping receipt.</p>
 */
public final class MainActivity extends Activity {
    private static final String SCHEMA = "meomeoplayer.touch-receipt.v1";
    private static final int MAX_SCROLL_RECEIPTS = 256;
    private static final String RUN_ID_EXTRA = "run_id";
    private static final Pattern RUN_ID_PATTERN =
            Pattern.compile("[A-Za-z0-9][A-Za-z0-9_.-]{0,95}");

    private ReceiptWriter receipt;
    private FrameLayout root;
    private ReceiptView touchView;
    private WindowInsets lastInsets;
    private String runId;
    private final String activityInstance = UUID.randomUUID().toString();
    private int scrollReceiptCount;
    private int verticalScrollCount;
    private int horizontalScrollCount;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        runId = parseRunID(getIntent() == null ? null
                : getIntent().getStringExtra(RUN_ID_EXTRA));
        try {
            receipt = new ReceiptWriter(getFilesDir(), runId, activityInstance);
        } catch (IOException error) {
            throw new IllegalStateException("Could not open the private receipt file", error);
        }

        root = new FrameLayout(this);
        root.setBackgroundColor(Color.rgb(18, 21, 28));
        root.setFocusable(true);
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            lastInsets = insets;
            view.post(this::recordWindowState);
            return insets;
        });

        touchView = new ReceiptView(this);
        root.addView(touchView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT));
        setContentView(root);

        receipt.activity("created", stateSnapshot());
        root.post(this::recordWindowState);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (receipt != null) {
            recordWindowState();
            receipt.activity("resumed", stateSnapshot());
        }
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (receipt != null) {
            // The callback argument is the authoritative focus transition.
            // Capture it directly instead of inferring it from a later view
            // traversal, which may run after the window has changed again.
            StateSnapshot callbackState = stateSnapshot(Boolean.valueOf(hasFocus));
            receipt.windowState(callbackState);
            receipt.activity(hasFocus ? "window_focused" : "window_unfocused",
                    callbackState);
            // Window/layout geometry may settle after the focus callback. Keep
            // that settled observation as a separate line without replacing
            // the callback evidence.
            if (root != null) {
                root.post(this::recordWindowState);
            }
        }
    }

    @Override
    protected void onPause() {
        if (receipt != null) {
            receipt.activity("paused", stateSnapshot());
        }
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        if (receipt != null) {
            receipt.activity("destroyed", stateSnapshot());
            receipt.close();
        }
        super.onDestroy();
    }

    private void recordWindowState() {
        if (receipt != null && root != null) {
            receipt.windowState(stateSnapshot());
        }
    }

    private void recordTouch(MotionEvent event) {
        if (receipt == null) return;
        final int action = event.getActionMasked();
        final int actionIndex = event.getActionIndex();
        if (action == MotionEvent.ACTION_CANCEL) {
            for (int index = 0; index < event.getPointerCount(); index++) {
                receipt.touch(event, action, actionIndex, index, stateSnapshot());
            }
            return;
        }

        switch (action) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_DOWN:
            case MotionEvent.ACTION_POINTER_UP:
                if (event.getPointerCount() > 0) {
                    int index = Math.min(actionIndex, event.getPointerCount() - 1);
                    receipt.touch(event, action, actionIndex, index, stateSnapshot());
                }
                break;
            default:
                // Moves are intentionally omitted. This tool validates the
                // bridge's contact down/up/cancel receipt and keeps the file
                // bounded even if a user drags during a rotation transition.
                break;
        }
    }

    private void recordScroll(MotionEvent event) {
        if (receipt == null || event.getActionMasked() != MotionEvent.ACTION_SCROLL) {
            return;
        }

        final float vertical = event.getAxisValue(MotionEvent.AXIS_VSCROLL);
        final float horizontal = event.getAxisValue(MotionEvent.AXIS_HSCROLL);
        final boolean hasVertical = Float.isFinite(vertical) && vertical != 0.0f;
        final boolean hasHorizontal = Float.isFinite(horizontal) && horizontal != 0.0f;
        if (scrollReceiptCount < MAX_SCROLL_RECEIPTS) {
            scrollReceiptCount++;
            if (hasVertical) verticalScrollCount++;
            if (hasHorizontal) horizontalScrollCount++;
            receipt.scroll(event, vertical, horizontal, scrollReceiptCount,
                    stateSnapshot());
        }
        if (touchView != null) {
            touchView.invalidate();
        }
    }

    private StateSnapshot stateSnapshot() {
        return stateSnapshot(null);
    }

    private StateSnapshot stateSnapshot(Boolean windowFocusOverride) {
        Rect windowBounds = new Rect();
        Rect visibleFrame = new Rect();
        Rect viewBounds = new Rect();
        Insets insets = Insets.NONE;
        Display display = getDisplay();

        if (android.os.Build.VERSION.SDK_INT >= 30) {
            WindowMetrics metrics = getWindowManager().getCurrentWindowMetrics();
            windowBounds.set(metrics.getBounds());
            WindowInsets metricsInsets = metrics.getWindowInsets();
            insets = metricsInsets.getInsetsIgnoringVisibility(
                    WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
        }
        if (lastInsets != null && android.os.Build.VERSION.SDK_INT >= 30) {
            insets = lastInsets.getInsetsIgnoringVisibility(
                    WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
        }
        getWindow().getDecorView().getWindowVisibleDisplayFrame(visibleFrame);

        int viewWidth = root == null ? 0 : root.getWidth();
        int viewHeight = root == null ? 0 : root.getHeight();
        int[] location = new int[] {0, 0};
        if (root != null && root.getWindowToken() != null) {
            root.getLocationOnScreen(location);
        }
        viewBounds.set(location[0], location[1], location[0] + viewWidth,
                location[1] + viewHeight);

        Point realSize = new Point();
        int rotation = -1;
        int displayId = -1;
        if (display != null) {
            displayId = display.getDisplayId();
            rotation = display.getRotation();
            display.getRealSize(realSize);
        }
        return new StateSnapshot(windowBounds, visibleFrame, viewBounds,
                viewWidth, viewHeight, insets, rotation, displayId,
                realSize.x, realSize.y,
                windowFocusOverride != null
                        ? windowFocusOverride.booleanValue()
                        : root != null && root.hasWindowFocus());
    }

    private static String parseRunID(String requested) {
        String value = requested == null ? "" : requested.trim();
        if (value.isEmpty()) {
            value = "touch-" + Long.toHexString(SystemClock.elapsedRealtimeNanos());
        }
        if (!RUN_ID_PATTERN.matcher(value).matches()) {
            throw new IllegalArgumentException(
                    "run_id must match [A-Za-z0-9][A-Za-z0-9_.-]{0,95}");
        }
        return value;
    }

    private final class ReceiptView extends View {
        private final Paint scrollOverlayPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint scrollOverlayTextPaint = new Paint(Paint.ANTI_ALIAS_FLAG);

        ReceiptView(Activity context) {
            super(context);
            setFocusable(true);
            setClickable(true);
            setBackgroundColor(Color.TRANSPARENT);
            setWillNotDraw(false);
            scrollOverlayPaint.setColor(Color.argb(190, 0, 0, 0));
            scrollOverlayTextPaint.setColor(Color.WHITE);
            scrollOverlayTextPaint.setTypeface(Typeface.create("sans", Typeface.NORMAL));
        }

        @Override
        protected void onDraw(Canvas canvas) {
            super.onDraw(canvas);
            if (scrollReceiptCount == 0) return;

            final float density = getResources().getDisplayMetrics().density;
            final float padding = 12.0f * density;
            final float textSize = 14.0f * density;
            scrollOverlayTextPaint.setTextSize(textSize);
            final String summary = "Scroll " + scrollReceiptCount
                    + "  • V " + verticalScrollCount
                    + "  • H " + horizontalScrollCount
                    + "  • r" + (getDisplay() == null ? "?" : getDisplay().getRotation());
            final float textWidth = scrollOverlayTextPaint.measureText(summary);
            final float left = padding;
            final float top = padding;
            final float right = left + textWidth + (padding * 2.0f);
            final float bottom = top + textSize + (padding * 1.5f);
            canvas.drawRoundRect(left, top, right, bottom, 10.0f * density,
                    10.0f * density, scrollOverlayPaint);
            final Paint.FontMetrics metrics = scrollOverlayTextPaint.getFontMetrics();
            final float baseline = top + (bottom - top - metrics.bottom - metrics.top) / 2.0f;
            canvas.drawText(summary, left + padding, baseline, scrollOverlayTextPaint);
        }

        @Override
        public boolean onTouchEvent(MotionEvent event) {
            recordTouch(event);
            if (event.getActionMasked() == MotionEvent.ACTION_UP) {
                performClick();
            }
            return true;
        }

        @Override
        public boolean onGenericMotionEvent(MotionEvent event) {
            if (event.getActionMasked() == MotionEvent.ACTION_SCROLL) {
                recordScroll(event);
                return true;
            }
            return super.onGenericMotionEvent(event);
        }

        @Override
        public boolean performClick() {
            super.performClick();
            return true;
        }
    }

    private static final class StateSnapshot {
        final Rect windowBounds;
        final Rect visibleFrame;
        final Rect viewBounds;
        final int viewWidth;
        final int viewHeight;
        final Insets insets;
        final int rotation;
        final int displayId;
        final int displayWidth;
        final int displayHeight;
        final boolean windowHasFocus;

        StateSnapshot(Rect windowBounds, Rect visibleFrame, Rect viewBounds,
                int viewWidth, int viewHeight, Insets insets, int rotation,
                int displayId, int displayWidth, int displayHeight,
                boolean windowHasFocus) {
            this.windowBounds = new Rect(windowBounds);
            this.visibleFrame = new Rect(visibleFrame);
            this.viewBounds = new Rect(viewBounds);
            this.viewWidth = viewWidth;
            this.viewHeight = viewHeight;
            this.insets = insets == null ? Insets.NONE : insets;
            this.rotation = rotation;
            this.displayId = displayId;
            this.displayWidth = displayWidth;
            this.displayHeight = displayHeight;
            this.windowHasFocus = windowHasFocus;
        }
    }

    private static final class ReceiptWriter {
        private final String runId;
        private final String activityInstance;
        private final File file;
        private final BufferedWriter output;
        private long sequence;

        ReceiptWriter(File filesDir, String runId, String activityInstance) throws IOException {
            this.runId = runId;
            this.activityInstance = activityInstance;
            file = new File(filesDir, "touch-receipt-" + runId + ".json");
            output = new BufferedWriter(new OutputStreamWriter(
                    new FileOutputStream(file, true), StandardCharsets.UTF_8));
        }

        synchronized void activity(String event, StateSnapshot state) {
            writeEvent("activity", event, null, -1, -1, 0, 0, 0, 0, 0, state);
        }

        synchronized void windowState(StateSnapshot state) {
            writeEvent("window_state", "state", null, -1, -1, 0, 0, 0, 0, 0, state);
        }

        synchronized void touch(MotionEvent event, int action, int actionIndex,
                int pointerIndex, StateSnapshot state) {
            String actionName = actionName(action);
            int pointerId = event.getPointerId(pointerIndex);
            writeEvent("touch", actionName, event, actionIndex, pointerIndex,
                    pointerId, event.getX(pointerIndex), event.getY(pointerIndex),
                    event.getPressure(pointerIndex), event.getSize(pointerIndex), state);
        }

        synchronized void scroll(MotionEvent event, float vertical, float horizontal,
                int scrollIndex, StateSnapshot state) {
            StringBuilder json = new StringBuilder(1_800);
            json.append('{');
            field(json, "schema", SCHEMA).append(',');
            field(json, "run_id", runId).append(',');
            field(json, "kind", "scroll").append(',');
            field(json, "event", "scroll").append(',');
            field(json, "sequence", ++sequence).append(',');
            field(json, "activity_instance", activityInstance).append(',');
            field(json, "receipt_elapsed_realtime_nanos",
                    SystemClock.elapsedRealtimeNanos()).append(',');
            field(json, "wall_time_millis", System.currentTimeMillis()).append(',');
            field(json, "action_code", event.getActionMasked()).append(',');
            field(json, "action_index", -1).append(',');
            field(json, "pointer_index", -1).append(',');
            field(json, "pointer_id", -1).append(',');
            field(json, "event_time_nanos", event.getEventTimeNanos()).append(',');
            field(json, "axis_vscroll", vertical).append(',');
            field(json, "axis_hscroll", horizontal).append(',');
            field(json, "source", event.getSource()).append(',');
            field(json, "device_id", event.getDeviceId()).append(',');
            field(json, "scroll_receipt_index", scrollIndex).append(',');
            field(json, "local_x", (String) null).append(',');
            field(json, "local_y", (String) null).append(',');
            field(json, "screen_x", (String) null).append(',');
            field(json, "screen_y", (String) null).append(',');
            field(json, "raw_x", (String) null).append(',');
            field(json, "raw_y", (String) null).append(',');
            field(json, "pressure", (String) null).append(',');
            field(json, "size", (String) null).append(',');
            json.append("\"state\":");
            appendState(json, state);
            json.append('}');
            try {
                output.write(json.toString());
                output.newLine();
                output.flush();
            } catch (IOException ignored) {
                // Preserve guest input if diagnostic storage is unavailable.
            }
        }

        private void writeEvent(String kind, String eventName, MotionEvent motion,
                int actionIndex, int pointerIndex, int pointerId, float x, float y,
                float pressure, float size, StateSnapshot state) {
            StringBuilder json = new StringBuilder(1_800);
            json.append('{');
            field(json, "schema", SCHEMA).append(',');
            field(json, "run_id", runId).append(',');
            field(json, "kind", kind).append(',');
            field(json, "event", eventName).append(',');
            field(json, "sequence", ++sequence).append(',');
            field(json, "activity_instance", activityInstance).append(',');
            field(json, "receipt_elapsed_realtime_nanos",
                    SystemClock.elapsedRealtimeNanos()).append(',');
            field(json, "wall_time_millis", System.currentTimeMillis()).append(',');
            if (motion == null) {
                field(json, "action_code", -1).append(',');
                field(json, "action_index", -1).append(',');
                field(json, "pointer_index", -1).append(',');
                field(json, "pointer_id", -1).append(',');
                field(json, "event_time_nanos", (String) null).append(',');
                field(json, "local_x", (String) null).append(',');
                field(json, "local_y", (String) null).append(',');
                field(json, "screen_x", (String) null).append(',');
                field(json, "screen_y", (String) null).append(',');
                field(json, "raw_x", (String) null).append(',');
                field(json, "raw_y", (String) null).append(',');
                field(json, "pressure", (String) null).append(',');
                field(json, "size", (String) null).append(',');
            } else {
                field(json, "action_code", motion.getActionMasked()).append(',');
                field(json, "action_index", actionIndex).append(',');
                field(json, "pointer_index", pointerIndex).append(',');
                field(json, "pointer_id", pointerId).append(',');
                field(json, "event_time_nanos", motion.getEventTimeNanos()).append(',');
                field(json, "local_x", x).append(',');
                field(json, "local_y", y).append(',');
                field(json, "screen_x", x + state.viewBounds.left).append(',');
                field(json, "screen_y", y + state.viewBounds.top).append(',');
                // getRawX/Y are Android's authoritative display-coordinate
                // values. Keep the reconstructed local+view-origin values
                // above as a separate diagnostic for comparison.
                field(json, "raw_x", motion.getRawX(pointerIndex)).append(',');
                field(json, "raw_y", motion.getRawY(pointerIndex)).append(',');
                field(json, "pressure", pressure).append(',');
                field(json, "size", size).append(',');
            }
            json.append("\"state\":");
            appendState(json, state);
            json.append('}');
            try {
                output.write(json.toString());
                output.newLine();
                output.flush();
            } catch (IOException ignored) {
                // The file is diagnostic evidence. Do not crash the guest or
                // interfere with the input event when storage is unavailable.
            }
        }

        synchronized void close() {
            try {
                output.flush();
                output.close();
            } catch (IOException ignored) {
                // Preserve the guest input path if the diagnostic file closes
                // after the process has already lost its private directory.
            }
        }

        private static String actionName(int action) {
            switch (action) {
                case MotionEvent.ACTION_DOWN: return "down";
                case MotionEvent.ACTION_UP: return "up";
                case MotionEvent.ACTION_POINTER_DOWN: return "pointer_down";
                case MotionEvent.ACTION_POINTER_UP: return "pointer_up";
                case MotionEvent.ACTION_CANCEL: return "cancel";
                default: return "unknown";
            }
        }

        private static void appendState(StringBuilder json, StateSnapshot state) {
            json.append('{');
            field(json, "rotation", state.rotation).append(',');
            field(json, "display_id", state.displayId).append(',');
            field(json, "display_real_width", state.displayWidth).append(',');
            field(json, "display_real_height", state.displayHeight).append(',');
            field(json, "window_has_focus", state.windowHasFocus).append(',');
            field(json, "view_width", state.viewWidth).append(',');
            field(json, "view_height", state.viewHeight).append(',');
            json.append("\"window_bounds\":");
            appendRect(json, state.windowBounds);
            json.append(',');
            json.append("\"visible_display_frame\":");
            appendRect(json, state.visibleFrame);
            json.append(',');
            json.append("\"view_bounds_on_screen\":");
            appendRect(json, state.viewBounds);
            json.append(',');
            json.append("\"insets\":");
            json.append('{');
            field(json, "left", state.insets.left).append(',');
            field(json, "top", state.insets.top).append(',');
            field(json, "right", state.insets.right).append(',');
            field(json, "bottom", state.insets.bottom);
            json.append('}');
            json.append('}');
        }

        private static void appendRect(StringBuilder json, Rect rect) {
            json.append('{');
            field(json, "left", rect.left).append(',');
            field(json, "top", rect.top).append(',');
            field(json, "right", rect.right).append(',');
            field(json, "bottom", rect.bottom);
            json.append('}');
        }

        private static StringBuilder field(StringBuilder json, String name, String value) {
            json.append('"').append(escape(name)).append("\":");
            if (value == null) json.append("null");
            else json.append('"').append(escape(value)).append('"');
            return json;
        }

        private static StringBuilder field(StringBuilder json, String name, long value) {
            json.append('"').append(escape(name)).append("\":").append(value);
            return json;
        }

        private static StringBuilder field(StringBuilder json, String name, boolean value) {
            json.append('"').append(escape(name)).append("\":").append(value);
            return json;
        }

        private static StringBuilder field(StringBuilder json, String name, int value) {
            return field(json, name, (long) value);
        }

        private static StringBuilder field(StringBuilder json, String name, float value) {
            json.append('"').append(escape(name)).append("\":");
            if (Float.isFinite(value)) json.append(Float.toString(value));
            else json.append("null");
            return json;
        }

        private static String escape(String value) {
            StringBuilder escaped = new StringBuilder(value.length() + 8);
            for (int i = 0; i < value.length(); i++) {
                char c = value.charAt(i);
                switch (c) {
                    case '\\': escaped.append("\\\\"); break;
                    case '"': escaped.append("\\\""); break;
                    case '\n': escaped.append("\\n"); break;
                    case '\r': escaped.append("\\r"); break;
                    case '\t': escaped.append("\\t"); break;
                    default:
                        if (c < 0x20) escaped.append(String.format("\\u%04x", (int) c));
                        else escaped.append(c);
                }
            }
            return escaped.toString();
        }
    }
}
