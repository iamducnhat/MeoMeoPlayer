package dev.meomeoplayer.displaywatcher;

import android.content.Context;
import android.graphics.Point;
import android.hardware.display.DisplayManager;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Display;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Small app_process helper which publishes the Android main display's logical
 * orientation state.  It deliberately has no APK lifecycle, socket server,
 * ADB polling loop, sensor reader, or pixel-frame access.
 *
 * <p>The only framework callbacks used after bootstrap are the public
 * DisplayManager.DisplayListener callbacks.  The ActivityThread reflection is
 * limited to obtaining the system Context required when app_process starts a
 * plain Java main method without an application Activity.</p>
 */
public final class Main implements DisplayManager.DisplayListener {
    private static final String SCHEMA = "meomeoplayer.guest-display-orientation.v1";
    private static final int MAIN_DISPLAY_ID = Display.DEFAULT_DISPLAY;
    private static final long DEFAULT_HEARTBEAT_MS = 5000L;
    private static final long MIN_HEARTBEAT_MS = 1000L;
    private static final long MAX_HEARTBEAT_MS = 60000L;

    private final BufferedWriter output;
    private final long heartbeatMs;
    private final AtomicBoolean stopping = new AtomicBoolean(false);

    private Handler handler;
    private DisplayManager displayManager;
    private boolean listenerRegistered;
    private boolean initialEmitted;
    private DisplayState pendingStateBeforeInitial;
    private Thread stdinThread;
    private DisplayState lastState;
    private long generation;

    private Main(BufferedWriter output, long heartbeatMs) {
        this.output = output;
        this.heartbeatMs = heartbeatMs;
    }

    public static void main(String[] args) {
        long heartbeatMs = parseHeartbeatMs(args);
        BufferedWriter output = new BufferedWriter(
                new OutputStreamWriter(System.out, StandardCharsets.UTF_8));
        Main watcher = new Main(output, heartbeatMs);
        watcher.run();
    }

    private static long parseHeartbeatMs(String[] args) {
        long value = DEFAULT_HEARTBEAT_MS;
        for (String arg : args) {
            if (arg == null || !arg.startsWith("heartbeat_ms=")) {
                continue;
            }
            try {
                value = Long.parseLong(arg.substring("heartbeat_ms=".length()));
            } catch (NumberFormatException ignored) {
                // Keep the bounded default. The host can inspect stderr.
                System.err.println("DisplayWatcher: invalid heartbeat_ms; using default");
            }
        }
        if (value < MIN_HEARTBEAT_MS) {
            return MIN_HEARTBEAT_MS;
        }
        return Math.min(value, MAX_HEARTBEAT_MS);
    }

    private void run() {
        Looper.prepare();
        handler = new Handler(Looper.myLooper());
        try {
            Context context = bootstrapSystemContext();
            displayManager = context.getSystemService(DisplayManager.class);
            if (displayManager == null) {
                throw new IllegalStateException("DisplayManager service is unavailable");
            }

            stdinThread = new Thread(new Runnable() {
                @Override
                public void run() {
                    readStopChannel();
                }
            }, "MeoMeoDisplayWatcher-stdin");
            // The handler owns the lifecycle. A blocked read cannot keep an
            // already-stopped app_process alive after the looper exits.
            stdinThread.setDaemon(true);
            stdinThread.start();

            displayManager.registerDisplayListener(this, handler);
            listenerRegistered = true;

            // The initial snapshot is emitted after registration. Callbacks
            // that happen re-entrantly during registration are held until the
            // initial record is first, then replayed as one changed state.
            publishInitialState();
            scheduleHeartbeat();
            Looper.loop();
        } catch (Throwable throwable) {
            System.err.println("DisplayWatcher: startup failed: " + describe(throwable));
            publishUnavailableDirect("startup_failed");
        } finally {
            cleanup();
        }
    }

    /**
     * app_process has no normal Application object. Android's own
     * ActivityThread.systemMain() path creates a system Context and the
     * ConfigurationController used by DisplayManagerGlobal. This is the
     * narrow source-backed bootstrap used here; no hidden API exemption is
     * installed and no private display transaction is invoked.
     */
    private static Context bootstrapSystemContext() throws Exception {
        Class<?> activityThreadClass = Class.forName("android.app.ActivityThread");

        // Android 16 exposes this method in the framework source, but it is
        // not part of the public SDK stubs used to compile this helper.
        try {
            Method currentSystemContext = activityThreadClass.getMethod("currentSystemContext");
            Object context = currentSystemContext.invoke(null);
            if (context instanceof Context) {
                return (Context) context;
            }
        } catch (NoSuchMethodException ignored) {
            // Fall through for older framework branches.
        } catch (InvocationTargetException ignored) {
            // Fall through if app_process has not initialized ActivityThread.
        }

        Method systemMain = activityThreadClass.getMethod("systemMain");
        Object activityThread = systemMain.invoke(null);
        Method getSystemContext = activityThreadClass.getMethod("getSystemContext");
        Object context = getSystemContext.invoke(activityThread);
        if (!(context instanceof Context)) {
            throw new IllegalStateException("ActivityThread did not provide a system Context");
        }
        return (Context) context;
    }

    private void readStopChannel() {
        try {
            BufferedReader input = new BufferedReader(
                    new InputStreamReader(System.in, StandardCharsets.UTF_8));
            String line;
            while ((line = input.readLine()) != null) {
                String command = line.trim();
                if ("stop".equals(command)
                        || "quit".equals(command)
                        || "{\"command\":\"stop\"}".equals(command)) {
                    requestStop("host_stop");
                    return;
                }
            }
            // EOF is the authenticated host channel's normal shutdown signal.
            requestStop("stdin_eof");
        } catch (IOException exception) {
            requestStop("stdin_error");
        }
    }

    @Override
    public void onDisplayAdded(int displayId) {
        if (displayId == MAIN_DISPLAY_ID) {
            publishCurrentState("changed", "display_added");
        }
    }

    @Override
    public void onDisplayChanged(int displayId) {
        if (displayId == MAIN_DISPLAY_ID) {
            publishCurrentState("changed", "display_changed");
        }
    }

    @Override
    public void onDisplayRemoved(int displayId) {
        if (displayId == MAIN_DISPLAY_ID) {
            // The callback itself is the authoritative removal transition;
            // do not race a stale DisplayManager.getDisplay() result here.
            DisplayState state = DisplayState.unavailable("main_display_unavailable");
            if (!initialEmitted) {
                pendingStateBeforeInitial = state;
            } else {
                publishState("unavailable", state);
            }
        }
    }

    private void publishCurrentState(String event, String source) {
        if (isStopping()) {
            return;
        }
        DisplayState state;
        try {
            Display display = displayManager.getDisplay(MAIN_DISPLAY_ID);
            state = readDisplayState(display);
        } catch (Throwable throwable) {
            state = DisplayState.unavailable("display_read_failed");
            System.err.println("DisplayWatcher: " + source + ": " + describe(throwable));
        }

        if (!initialEmitted) {
            pendingStateBeforeInitial = state;
            return;
        }
        publishState(event, state);
    }

    private void publishInitialState() {
        DisplayState initialState;
        try {
            initialState = readDisplayState(displayManager.getDisplay(MAIN_DISPLAY_ID));
        } catch (Throwable throwable) {
            initialState = DisplayState.unavailable("display_read_failed");
            System.err.println("DisplayWatcher: initial: " + describe(throwable));
        }
        emitState("initial", initialState);
        initialEmitted = true;

        DisplayState pending = pendingStateBeforeInitial;
        pendingStateBeforeInitial = null;
        if (pending != null && !pending.equals(initialState)) {
            publishState("changed", pending);
        }
    }

    private void publishState(String event, DisplayState state) {
        if (lastState != null && lastState.equals(state)) {
            return;
        }
        // The host decoder treats a valid state after an unavailable period
        // as a new baseline for the watcher session. It is therefore an
        // initial event, while ordinary valid-to-valid transitions remain
        // changed events.
        if (lastState != null && !lastState.available && state.available) {
            event = "initial";
        }
        emitState(event, state);
    }

    private static DisplayState readDisplayState(Display display) {
        if (display == null || !display.isValid()) {
            return DisplayState.unavailable("main_display_unavailable");
        }

        int rotation = display.getRotation();
        if (rotation < 0 || rotation > 3) {
            return DisplayState.unavailable("rotation_out_of_range");
        }

        Point realSize = new Point();
        display.getRealSize(realSize);
        if (realSize.x <= 0 || realSize.y <= 0) {
            return DisplayState.unavailable("logical_real_size_unavailable");
        }
        return DisplayState.available(rotation, realSize.x, realSize.y);
    }

    private void emitState(String event, DisplayState state) {
        if (isStopping()) {
            return;
        }
        long nextGeneration = generation + 1L;
        String emittedEvent = state.available ? event : "unavailable";
        StringBuilder json = new StringBuilder(256);
        json.append('{');
        field(json, "schema", SCHEMA);
        field(json, "event", emittedEvent);
        field(json, "display_id", MAIN_DISPLAY_ID);
        field(json, "generation", nextGeneration);
        field(json, "guest_uptime_ms", SystemClock.uptimeMillis());
        if (state.available) {
            field(json, "rotation", state.rotation);
            field(json, "logical_width", state.logicalWidth);
            field(json, "logical_height", state.logicalHeight);
            field(json, "reason", null);
        } else {
            field(json, "rotation", null);
            field(json, "logical_width", null);
            field(json, "logical_height", null);
            field(json, "reason", state.reason);
        }
        json.append('}');
        if (!writeLine(json.toString())) {
            return;
        }
        generation = nextGeneration;
        lastState = state;
    }

    private void publishUnavailableDirect(String reason) {
        if (generation != 0L || isStopping()) {
            return;
        }
        emitState("unavailable", DisplayState.unavailable(reason));
    }

    private void scheduleHeartbeat() {
        if (isStopping()) {
            return;
        }
        handler.postDelayed(new Runnable() {
            @Override
            public void run() {
                if (isStopping()) {
                    return;
                }
                StringBuilder json = new StringBuilder(160);
                json.append('{');
                field(json, "schema", SCHEMA);
                field(json, "event", "heartbeat");
                field(json, "display_id", MAIN_DISPLAY_ID);
                field(json, "generation", generation);
                field(json, "guest_uptime_ms", SystemClock.uptimeMillis());
                json.append('}');
                if (writeLine(json.toString())) {
                    scheduleHeartbeat();
                }
            }
        }, heartbeatMs);
    }

    private boolean writeLine(String line) {
        try {
            synchronized (output) {
                output.write(line);
                output.newLine();
                output.flush();
            }
            return true;
        } catch (IOException exception) {
            System.err.println("DisplayWatcher: stdout closed: " + describe(exception));
            requestStop("stdout_error");
            return false;
        }
    }

    private void requestStop(String reason) {
        if (!stopping.compareAndSet(false, true)) {
            return;
        }
        System.err.println("DisplayWatcher: stopping: " + reason);
        Handler currentHandler = handler;
        if (currentHandler != null && Looper.myLooper() != currentHandler.getLooper()) {
            currentHandler.post(new Runnable() {
                @Override
                public void run() {
                    finishLoop();
                }
            });
        } else {
            finishLoop();
        }
    }

    private boolean isStopping() {
        return stopping.get();
    }

    private void finishLoop() {
        if (handler != null) {
            handler.removeCallbacksAndMessages(null);
        }
        if (listenerRegistered && displayManager != null) {
            try {
                displayManager.unregisterDisplayListener(this);
            } catch (RuntimeException exception) {
                System.err.println("DisplayWatcher: unregister failed: " + describe(exception));
            }
            listenerRegistered = false;
        }
        Looper looper = Looper.myLooper();
        if (looper != null) {
            looper.quitSafely();
        }
    }

    private void cleanup() {
        if (!isStopping()) {
            stopping.set(true);
            finishLoop();
        }
        if (stdinThread != null && stdinThread != Thread.currentThread()) {
            stdinThread.interrupt();
        }
        try {
            output.flush();
        } catch (IOException ignored) {
            // The host already owns the broken output lifecycle.
        }
    }

    private static void field(StringBuilder json, String name, String value) {
        if (json.length() > 1) {
            json.append(',');
        }
        json.append('"').append(name).append("\":");
        if (value == null) {
            json.append("null");
        } else {
            json.append('"').append(escape(value)).append('"');
        }
    }

    private static void field(StringBuilder json, String name, long value) {
        if (json.length() > 1) {
            json.append(',');
        }
        json.append('"').append(name).append("\":").append(value);
    }

    private static String escape(String value) {
        StringBuilder result = new StringBuilder(value.length());
        for (int i = 0; i < value.length(); i++) {
            char character = value.charAt(i);
            switch (character) {
                case '\\': result.append("\\\\"); break;
                case '"': result.append("\\\""); break;
                case '\n': result.append("\\n"); break;
                case '\r': result.append("\\r"); break;
                case '\t': result.append("\\t"); break;
                default: result.append(character); break;
            }
        }
        return result.toString();
    }

    private static String describe(Throwable throwable) {
        Throwable cause = throwable;
        if (throwable instanceof InvocationTargetException
                && ((InvocationTargetException) throwable).getCause() != null) {
            cause = ((InvocationTargetException) throwable).getCause();
        }
        String message = cause.getMessage();
        return cause.getClass().getSimpleName()
                + (message == null || message.isEmpty() ? "" : ": " + message);
    }

    private static final class DisplayState {
        final boolean available;
        final int rotation;
        final int logicalWidth;
        final int logicalHeight;
        final String reason;

        private DisplayState(boolean available, int rotation, int logicalWidth,
                int logicalHeight, String reason) {
            this.available = available;
            this.rotation = rotation;
            this.logicalWidth = logicalWidth;
            this.logicalHeight = logicalHeight;
            this.reason = reason;
        }

        static DisplayState available(int rotation, int width, int height) {
            return new DisplayState(true, rotation, width, height, null);
        }

        static DisplayState unavailable(String reason) {
            return new DisplayState(false, -1, -1, -1, reason);
        }

        @Override
        public boolean equals(Object other) {
            if (!(other instanceof DisplayState)) {
                return false;
            }
            DisplayState state = (DisplayState) other;
            if (available != state.available) {
                return false;
            }
            if (!available) {
                return reason == null ? state.reason == null : reason.equals(state.reason);
            }
            return rotation == state.rotation
                    && logicalWidth == state.logicalWidth
                    && logicalHeight == state.logicalHeight;
        }

        @Override
        public int hashCode() {
            int result = available ? 1 : 0;
            result = 31 * result + rotation;
            result = 31 * result + logicalWidth;
            result = 31 * result + logicalHeight;
            return 31 * result + (reason == null ? 0 : reason.hashCode());
        }
    }
}
