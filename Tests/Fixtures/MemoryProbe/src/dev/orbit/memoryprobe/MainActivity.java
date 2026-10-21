package dev.orbit.memoryprobe;

import android.app.Activity;
import android.os.Bundle;
import android.os.Process;
import android.util.Log;
import android.graphics.Color;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.EditText;
import android.text.Editable;
import android.text.TextWatcher;

import java.nio.charset.StandardCharsets;

/**
 * Small self-owned runtime fixture for exercising ADB install, launch, process
 * enumeration, map fencing and bounded reads. It deliberately has no runtime
 * permissions and does not inspect any other application.
 */
public final class MainActivity extends Activity {
    private static final String TAG = "OrbitProbe";
    private static final byte[] KNOWN_MARKER = buildMarker();

    private TextView factsView;
    private Button refreshButton;
    private EditText input;
    private View probeRoot;
    private ViewTreeObserver.OnGlobalLayoutListener probeLayoutListener;
    private String lastProbeBounds;
    private boolean probeReadyLogged;
    private String testNonce = "manual";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        String requestedNonce = getIntent().getStringExtra("orbit_test_nonce");
        if (requestedNonce != null && !requestedNonce.trim().isEmpty()) {
            testNonce = requestedNonce.trim();
        }
        super.onCreate(savedInstanceState);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setGravity(Gravity.CENTER_HORIZONTAL);
        root.setPadding(32, 32, 32, 32);

        TextView title = new TextView(this);
        title.setText("Orbit Probe");
        title.setTextSize(24.0f);
        title.setTextColor(Color.BLACK);
        title.setGravity(Gravity.CENTER);
        root.addView(title, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));

        factsView = new TextView(this);
        factsView.setTextSize(15.0f);
        factsView.setTextColor(Color.DKGRAY);
        factsView.setPadding(0, 24, 0, 24);
        root.addView(factsView, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));

        refreshButton = new Button(this);
        refreshButton.setText("Refresh process facts");
        refreshButton.setOnClickListener(view -> updateFacts());
        root.addView(refreshButton, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));

        input = new EditText(this);
        input.setHint("Type here");
        input.setSingleLine(true);
        input.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) { Log.i(TAG, withNonce("input_text=" + s)); }
            public void afterTextChanged(Editable e) {}
        });
        root.addView(input, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        root.setFocusableInTouchMode(true);
        root.requestFocus();

        setContentView(root);
        probeRoot = root;
        probeLayoutListener = this::logProbeLayoutIfReady;
        root.getViewTreeObserver().addOnGlobalLayoutListener(probeLayoutListener);
        root.post(this::logProbeLayoutIfReady);
        updateFacts();
    }

    @Override
    protected void onDestroy() {
        if (probeRoot != null && probeLayoutListener != null) {
            ViewTreeObserver observer = probeRoot.getViewTreeObserver();
            if (observer.isAlive()) {
                observer.removeOnGlobalLayoutListener(probeLayoutListener);
            }
        }
        super.onDestroy();
    }

    private void logProbeLayoutIfReady() {
        String buttonBounds = boundsString(refreshButton);
        String inputBounds = boundsString(input);
        if (buttonBounds == null || inputBounds == null) {
            return;
        }

        String bounds = "button_bounds=" + buttonBounds + " input_bounds=" + inputBounds;
        if (bounds.equals(lastProbeBounds)) {
            return;
        }
        lastProbeBounds = bounds;
        Log.i(TAG, withNonce("probe_bounds " + bounds));
        if (!probeReadyLogged) {
            probeReadyLogged = true;
            Log.i(TAG, withNonce("probe_ready " + bounds));
        }
    }

    private static String boundsString(View view) {
        if (view == null || !view.isShown() || view.getWidth() <= 0 || view.getHeight() <= 0) {
            return null;
        }
        int[] location = new int[2];
        view.getLocationOnScreen(location);
        int x = location[0];
        int y = location[1];
        int x2 = x + view.getWidth();
        int y2 = y + view.getHeight();
        return x + "," + y + "," + x2 + "," + y2;
    }

    private void updateFacts() {
        int pid = Process.myPid();
        String markerPrefix = markerPrefix();
        String facts = "PID: " + pid
                + "\nMarker bytes: " + KNOWN_MARKER.length
                + "\nMarker prefix: " + markerPrefix
                + "\nJava array address: unavailable"
                + "\nNative map reads: use the host developer panel";
        factsView.setText(facts);

        Log.i(TAG, withNonce("pid=" + pid
                + " marker_len=" + KNOWN_MARKER.length
                + " marker_prefix=" + markerPrefix
                + " java_array_address=unavailable"));
    }

    private String withNonce(String message) {
        return message + " test_nonce=" + testNonce;
    }

    private static byte[] buildMarker() {
        byte[] seed = "ORBIT_MEMORY_PROBE_V1".getBytes(StandardCharsets.US_ASCII);
        byte[] marker = new byte[4096];
        for (int i = 0; i < marker.length; i++) {
            marker[i] = (byte) (seed[i % seed.length] ^ (i * 31));
        }
        return marker;
    }

    private static String markerPrefix() {
        StringBuilder output = new StringBuilder(32);
        for (int i = 0; i < 16; i++) {
            int value = KNOWN_MARKER[i] & 0xff;
            if (value < 16) {
                output.append('0');
            }
            output.append(Integer.toHexString(value));
        }
        return output.toString();
    }
}
