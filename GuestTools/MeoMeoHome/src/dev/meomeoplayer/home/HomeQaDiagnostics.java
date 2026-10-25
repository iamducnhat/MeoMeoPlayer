package dev.meomeoplayer.home;

import android.os.SystemClock;
import android.util.Log;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * In-memory counters for diagnosing an unexpected Home traversal loop.
 *
 * The release build compiles this class with {@link HomeQaBuildConfig#ENABLED}
 * set to false.  Every mutator becomes a cheap branch and no intent or log
 * output is exposed.  A QA build enables the counters and exposes one
 * explicit dump action from {@link MainActivity}; it never starts a timer,
 * invalidates a view, or changes the launcher layout.
 */
final class HomeQaDiagnostics {
    static final String ACTION_DUMP =
            "dev.meomeoplayer.home.action.DUMP_QA_DIAGNOSTICS";
    static final String EXTRA_RESET =
            "dev.meomeoplayer.home.extra.RESET_QA_DIAGNOSTICS";
    private static final String TAG = "MeoMeoHome.QA";

    private final Object lock = new Object();
    private final LinkedHashMap<String, Long> counters = new LinkedHashMap<>();
    private long startedAtElapsedRealtime;

    HomeQaDiagnostics() {
        if (enabled()) {
            startedAtElapsedRealtime = SystemClock.elapsedRealtime();
        }
    }

    static boolean enabled() {
        return HomeQaBuildConfig.ENABLED;
    }

    void reset() {
        if (!enabled()) {
            return;
        }
        synchronized (lock) {
            counters.clear();
            startedAtElapsedRealtime = SystemClock.elapsedRealtime();
        }
    }

    void countGlobalLayout() {
        count("global_layout");
    }

    void countGlobalLayoutListener(String outcome) {
        count("global_layout_listener_" + outcome);
    }

    void countWindowInsets() {
        count("window_insets");
    }

    void countLayoutMutation(String target, String mutation) {
        count("layout_mutation_" + target + "_" + mutation);
    }

    void countFrostedSync(String target, String outcome) {
        count("frosted_sync_" + target + "_" + outcome);
    }

    void countAdapterGetView(String target) {
        count("adapter_get_view_" + target);
    }

    void countFrostedDraw(String target) {
        count("frosted_on_draw_" + target);
    }

    void countFrostedLayout(String target, boolean changed) {
        count("frosted_on_layout_" + target + (changed ? "_changed" : "_same"));
    }

    void countFrostedDirty(String target, String reason) {
        count("frosted_mark_dirty_" + target + "_" + reason);
    }

    void countFrostedSizeChanged(String target) {
        count("frosted_on_size_changed_" + target);
    }

    void countFrostedRecord(String target, String outcome) {
        count("frosted_record_" + target + "_" + outcome);
    }

    void countFrostedEffectRefresh(String target, boolean changed) {
        count("frosted_effect_refresh_" + target + (changed ? "_changed" : "_same"));
    }

    void countFrostedColors(String target, boolean changed) {
        count("frosted_colors_" + target + (changed ? "_changed" : "_same"));
    }

    void dump(String reason) {
        if (!enabled()) {
            return;
        }
        Log.i(TAG, snapshot(reason));
    }

    String snapshot(String reason) {
        if (!enabled()) {
            return "{\"enabled\":false}";
        }
        LinkedHashMap<String, Long> copy;
        long elapsed;
        synchronized (lock) {
            copy = new LinkedHashMap<>(counters);
            elapsed = Math.max(0L, SystemClock.elapsedRealtime() - startedAtElapsedRealtime);
        }
        StringBuilder output = new StringBuilder(256);
        output.append('{');
        appendString(output, "reason", reason == null ? "unspecified" : reason);
        output.append(",\"enabled\":true");
        output.append(",\"elapsed_realtime_ms\":").append(elapsed);
        output.append(",\"counters\":{");
        boolean first = true;
        for (Map.Entry<String, Long> entry : copy.entrySet()) {
            if (!first) {
                output.append(',');
            }
            first = false;
            appendString(output, entry.getKey(), entry.getValue());
        }
        output.append("}}\n");
        return output.toString();
    }

    private void count(String name) {
        if (!enabled()) {
            return;
        }
        synchronized (lock) {
            Long current = counters.get(name);
            counters.put(name, current == null ? 1L : current + 1L);
        }
    }

    private static void appendString(StringBuilder output, String key, String value) {
        output.append('"').append(escape(key)).append("\":\"")
                .append(escape(value)).append('"');
    }

    private static void appendString(StringBuilder output, String key, long value) {
        output.append('"').append(escape(key)).append("\":").append(value);
    }

    private static String escape(String value) {
        return value.replace("\\", "\\\\").replace("\"", "\\\"")
                .replace("\n", "\\n").replace("\r", "\\r");
    }
}
