// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

package dev.meomeoplayer.glesinvalidationprobe;

import android.app.Activity;
import android.graphics.Color;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES30;
import android.os.Build;
import android.os.Bundle;
import android.widget.TextView;

import java.io.BufferedWriter;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStreamWriter;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * Platform-only GLES3 regression probe for the resident-app crash.
 *
 * <p>Zero-attachment calls deliberately use an empty Java array without a
 * Java-side count guard. That keeps count=0 on the platform GLES JNI path
 * relevant to the host translator. The probe writes only to its own private
 * files directory and exits after the bounded test.</p>
 */
public final class MainActivity extends Activity {
    private static final int EGL_OPENGL_ES3_BIT_KHR = 0x0040;
    private static final int EGL_CONTEXT_CLIENT_VERSION = 0x3098;
    private static final int WIDTH = 8;
    private static final int HEIGHT = 8;
    private static final int GL_INVALID_ENUM = 0x0500;
    private static final int GL_INVALID_VALUE = 0x0501;
    private static final int GL_FRAMEBUFFER_COMPLETE = 0x8CD5;
    private static final int[] EMPTY_ATTACHMENTS = new int[0];
    private static final int[] COLOR_ATTACHMENTS = new int[] {GLES30.GL_COLOR_ATTACHMENT0};

    private final List<TestCase> tests = new ArrayList<TestCase>();

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        TextView status = new TextView(this);
        status.setTextColor(Color.WHITE);
        status.setBackgroundColor(Color.rgb(18, 21, 28));
        status.setText("Running GLES invalidation probe…");
        status.setPadding(32, 32, 32, 32);
        setContentView(status);
        new Thread(new Runnable() {
            @Override
            public void run() {
                final ProbeResult result = runProbe();
                try {
                    writeResult(result, new File(getFilesDir(), "gles-invalidation-result.json"));
                } catch (IOException error) {
                    android.util.Log.e("MeoGlesProbe", "result write failed", error);
                }
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        finish();
                    }
                });
            }
        }, "MeoGlesProbe").start();
    }

    private ProbeResult runProbe() {
        ProbeResult result = new ProbeResult();
        result.androidApi = Build.VERSION.SDK_INT;
        result.device = value(Build.DEVICE);
        result.buildFingerprint = value(Build.FINGERPRINT);
        EGLDisplay display = EGL14.EGL_NO_DISPLAY;
        EGLSurface surface = EGL14.EGL_NO_SURFACE;
        EGLContext context = EGL14.EGL_NO_CONTEXT;
        int framebuffer = 0;
        int texture = 0;
        try {
            display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
            if (display == null || display == EGL14.EGL_NO_DISPLAY) {
                result.failure = "eglGetDisplay failed: " + hex(EGL14.eglGetError());
                return result;
            }
            int[] major = new int[1];
            int[] minor = new int[1];
            if (!EGL14.eglInitialize(display, major, 0, minor, 0)) {
                result.failure = "eglInitialize failed: " + hex(EGL14.eglGetError());
                return result;
            }
            int[] configAttributes = new int[] {
                    EGL14.EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR,
                    EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT,
                    EGL14.EGL_RED_SIZE, 8,
                    EGL14.EGL_GREEN_SIZE, 8,
                    EGL14.EGL_BLUE_SIZE, 8,
                    EGL14.EGL_ALPHA_SIZE, 8,
                    EGL14.EGL_DEPTH_SIZE, 0,
                    EGL14.EGL_STENCIL_SIZE, 0,
                    EGL14.EGL_NONE
            };
            EGLConfig[] configs = new EGLConfig[1];
            int[] configCount = new int[1];
            if (!EGL14.eglChooseConfig(display, configAttributes, 0, configs, 0, 1,
                    configCount, 0) || configCount[0] == 0) {
                result.failure = "eglChooseConfig failed: " + hex(EGL14.eglGetError());
                return result;
            }
            int[] contextAttributes = new int[] {
                    EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE
            };
            context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
                    contextAttributes, 0);
            if (context == null || context == EGL14.EGL_NO_CONTEXT) {
                result.failure = "eglCreateContext failed: " + hex(EGL14.eglGetError());
                return result;
            }
            int[] surfaceAttributes = new int[] {
                    EGL14.EGL_WIDTH, WIDTH, EGL14.EGL_HEIGHT, HEIGHT, EGL14.EGL_NONE
            };
            surface = EGL14.eglCreatePbufferSurface(display, configs[0], surfaceAttributes, 0);
            if (surface == null || surface == EGL14.EGL_NO_SURFACE) {
                result.failure = "eglCreatePbufferSurface failed: " + hex(EGL14.eglGetError());
                return result;
            }
            if (!EGL14.eglMakeCurrent(display, surface, surface, context)) {
                result.failure = "eglMakeCurrent failed: " + hex(EGL14.eglGetError());
                return result;
            }

            result.contextCurrent = true;
            result.eglVersion = safeEglString(display, EGL14.EGL_VERSION);
            result.eglExtensions = safeEglString(display, EGL14.EGL_EXTENSIONS);
            result.glVendor = safeGlString(GLES30.GL_VENDOR);
            result.glRenderer = safeGlString(GLES30.GL_RENDERER);
            result.glVersion = safeGlString(GLES30.GL_VERSION);
            result.glExtensions = safeGlString(GLES30.GL_EXTENSIONS);
            drainGlErrors();

            // No Java count check: these direct GLES30 JNI calls are the case
            // that must survive a resident Flutter/GLES translator frame.
            result.defaultFramebuffer = currentFramebuffer();
            addZeroFramebufferTest("default.glInvalidateFramebuffer.zero",
                    GLES30.GL_DRAW_FRAMEBUFFER);
            addZeroSubFramebufferTest("default.glInvalidateSubFramebuffer.zero",
                    GLES30.GL_DRAW_FRAMEBUFFER);
            addNegativeFramebufferTest("default.glInvalidateFramebuffer.negative",
                    GLES30.GL_DRAW_FRAMEBUFFER);
            addNegativeSubFramebufferTest("default.glInvalidateSubFramebuffer.negative",
                    GLES30.GL_DRAW_FRAMEBUFFER);
            addInvalidTargetFramebufferTest("default.glInvalidateFramebuffer.invalidTarget",
                    GLES30.GL_DRAW_FRAMEBUFFER);
            addInvalidTargetSubFramebufferTest(
                    "default.glInvalidateSubFramebuffer.invalidTarget",
                    GLES30.GL_DRAW_FRAMEBUFFER);
            addNegativeRectSubFramebufferTest(
                    "default.glInvalidateSubFramebuffer.negativeWidth",
                    GLES30.GL_DRAW_FRAMEBUFFER);
            testDiscardExtension(result, false);

            int[] fbo = new int[1];
            GLES30.glGenFramebuffers(1, fbo, 0);
            int fboError = firstGlError();
            framebuffer = fbo[0];
            int[] textures = new int[1];
            GLES30.glGenTextures(1, textures, 0);
            int textureError = firstGlError();
            texture = textures[0];
            GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, texture);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER,
                    GLES30.GL_NEAREST);
            GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER,
                    GLES30.GL_NEAREST);
            GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA8,
                    WIDTH, HEIGHT, 0, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, null);
            GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, framebuffer);
            GLES30.glFramebufferTexture2D(GLES30.GL_FRAMEBUFFER,
                    GLES30.GL_COLOR_ATTACHMENT0, GLES30.GL_TEXTURE_2D, texture, 0);
            int framebufferStatus = GLES30.glCheckFramebufferStatus(GLES30.GL_FRAMEBUFFER);
            int setupError = firstGlError();
            result.userFramebuffer = framebuffer;
            result.userFramebufferStatus = hex(framebufferStatus);
            result.userFramebufferComplete = framebufferStatus == GL_FRAMEBUFFER_COMPLETE;
            result.userFramebufferSetupError = hex(firstNonError(fboError, textureError,
                    setupError));
            if (result.userFramebufferComplete && setupError == GLES30.GL_NO_ERROR
                    && fboError == GLES30.GL_NO_ERROR && textureError == GLES30.GL_NO_ERROR) {
                addZeroFramebufferTest("userFbo.glInvalidateFramebuffer.zero",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addZeroSubFramebufferTest("userFbo.glInvalidateSubFramebuffer.zero",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addPositiveFramebufferTest("userFbo.glInvalidateFramebuffer.positive",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addPositiveSubFramebufferTest("userFbo.glInvalidateSubFramebuffer.positive",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addNegativeFramebufferTest("userFbo.glInvalidateFramebuffer.negative",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addNegativeSubFramebufferTest("userFbo.glInvalidateSubFramebuffer.negative",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addInvalidTargetFramebufferTest("userFbo.glInvalidateFramebuffer.invalidTarget",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addInvalidTargetSubFramebufferTest(
                        "userFbo.glInvalidateSubFramebuffer.invalidTarget",
                        GLES30.GL_DRAW_FRAMEBUFFER);
                addNegativeRectSubFramebufferTest(
                        "userFbo.glInvalidateSubFramebuffer.negativeWidth",
                        GLES30.GL_DRAW_FRAMEBUFFER);
            } else {
                result.failure = "user FBO incomplete or setup GL error";
            }
            if (result.userFramebufferComplete && setupError == GLES30.GL_NO_ERROR) {
                testDiscardExtension(result, true);
            }
            result.glErrorsAfterTests = drainGlErrors();
            result.pass = result.failure == null && allExpectedTestsPassed();
        } catch (Throwable error) {
            result.failure = error.getClass().getName() + ": " + value(error.getMessage());
        } finally {
            if (display != EGL14.EGL_NO_DISPLAY) {
                if (context != EGL14.EGL_NO_CONTEXT) {
                    if (texture != 0) {
                        int[] ids = new int[] {texture};
                        GLES30.glDeleteTextures(1, ids, 0);
                    }
                    if (framebuffer != 0) {
                        int[] ids = new int[] {framebuffer};
                        GLES30.glDeleteFramebuffers(1, ids, 0);
                    }
                    EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE,
                            EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
                }
                if (surface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, surface);
                if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context);
                EGL14.eglTerminate(display);
            }
        }
        return result;
    }

    private void addZeroFramebufferTest(String name, final int target) {
        tests.add(invokeTest(name, "glInvalidateFramebuffer", 0, false,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateFramebuffer(target, 0, EMPTY_ATTACHMENTS, 0);
                    }
                }));
    }

    private void addPositiveFramebufferTest(String name, final int target) {
        tests.add(invokeTest(name, "glInvalidateFramebuffer", 1, false,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateFramebuffer(target, 1, COLOR_ATTACHMENTS, 0);
                    }
                }));
    }

    private void addNegativeFramebufferTest(String name, final int target) {
        tests.add(invokeTest(name, "glInvalidateFramebuffer", -1, true,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateFramebuffer(target, -1, COLOR_ATTACHMENTS, 0);
                    }
                }));
    }

    private void addZeroSubFramebufferTest(String name, final int target) {
        tests.add(invokeTest(name, "glInvalidateSubFramebuffer", 0, false,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateSubFramebuffer(target, 0, EMPTY_ATTACHMENTS, 0,
                                0, 0, WIDTH, HEIGHT);
                    }
                }));
    }

    private void addPositiveSubFramebufferTest(String name, final int target) {
        tests.add(invokeTest(name, "glInvalidateSubFramebuffer", 1, false,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateSubFramebuffer(target, 1, COLOR_ATTACHMENTS, 0,
                                0, 0, WIDTH, HEIGHT);
                    }
                }));
    }

    private void addNegativeSubFramebufferTest(String name, final int target) {
        tests.add(invokeTest(name, "glInvalidateSubFramebuffer", -1, true,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateSubFramebuffer(target, -1, COLOR_ATTACHMENTS, 0,
                                0, 0, WIDTH, HEIGHT);
                    }
                }));
    }

    private void addInvalidTargetFramebufferTest(String name, final int validTarget) {
        tests.add(invokeTest(name, "glInvalidateFramebuffer", 0, GL_INVALID_ENUM,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateFramebuffer(0xDEAD, 0, EMPTY_ATTACHMENTS, 0);
                    }
                }));
    }

    private void addInvalidTargetSubFramebufferTest(String name, final int validTarget) {
        tests.add(invokeTest(name, "glInvalidateSubFramebuffer", 0, GL_INVALID_ENUM,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateSubFramebuffer(0xDEAD, 0, EMPTY_ATTACHMENTS, 0,
                                0, 0, WIDTH, HEIGHT);
                    }
                }));
    }

    private void addNegativeRectSubFramebufferTest(String name, final int target) {
        tests.add(invokeTest(name, "glInvalidateSubFramebuffer", 0, GL_INVALID_VALUE,
                new Runnable() {
                    @Override
                    public void run() {
                        GLES30.glInvalidateSubFramebuffer(target, 0, EMPTY_ATTACHMENTS, 0,
                                0, 0, -1, HEIGHT);
                    }
                }));
    }

    private TestCase invokeTest(String name, String api, int count, boolean expectInvalidValue,
            Runnable call) {
        return invokeTest(name, api, count,
                expectInvalidValue ? GL_INVALID_VALUE : GLES30.GL_NO_ERROR, call);
    }

    private TestCase invokeTest(String name, String api, int count, int expectedError,
            Runnable call) {
        TestCase test = new TestCase();
        test.name = name;
        test.api = api;
        test.count = count;
        test.expected = hex(expectedError);
        test.jniDispatch = "not_observed";
        drainGlErrors();
        try {
            call.run();
            test.jniCallIssued = true;
            test.jniDispatch = "returned_from_gles30_wrapper";
            test.observed = hex(firstGlError());
            test.passed = test.observed.equals(hex(expectedError));
        } catch (Throwable error) {
            test.jniCallIssued = false;
            test.jniDispatch = "java_exception_before_observable_gl_error";
            test.exception = error.getClass().getName() + ": " + value(error.getMessage());
            test.observed = hex(firstGlError());
            test.passed = false;
        }
        return test;
    }

    private void testDiscardExtension(ProbeResult result, boolean userFbo) {
        boolean advertised = result.glExtensions != null
                && result.glExtensions.contains("GL_EXT_discard_framebuffer");
        TestCase test = new TestCase();
        test.name = (userFbo ? "userFbo" : "default") + ".glDiscardFramebufferEXT.zero";
        test.api = "glDiscardFramebufferEXT";
        test.count = 0;
        test.expected = hex(GLES30.GL_NO_ERROR);
        test.extensionAdvertised = advertised;
        try {
            Method method = Class.forName("android.opengl.GLES11Ext").getMethod(
                    "glDiscardFramebufferEXT", int.class, int.class, int[].class, int.class);
            if (!advertised) {
                test.status = "skipped_extension_not_advertised";
            } else {
                drainGlErrors();
                method.invoke(null, GLES30.GL_FRAMEBUFFER, 0, EMPTY_ATTACHMENTS, 0);
                test.jniCallIssued = true;
                test.jniDispatch = "returned_from_gles11ext_wrapper";
                test.observed = hex(firstGlError());
                test.passed = test.observed.equals(hex(GLES30.GL_NO_ERROR));
            }
        } catch (NoSuchMethodException error) {
            test.status = advertised ? "skipped_java_api_unavailable"
                    : "skipped_extension_not_advertised";
        } catch (ClassNotFoundException error) {
            test.status = advertised ? "skipped_java_api_unavailable"
                    : "skipped_extension_not_advertised";
        } catch (IllegalAccessException error) {
            test.jniDispatch = "reflection_access_failure";
            test.exception = error.getClass().getName() + ": " + value(error.getMessage());
            test.passed = false;
        } catch (InvocationTargetException error) {
            test.jniDispatch = "wrapper_exception";
            Throwable cause = error.getCause() == null ? error : error.getCause();
            test.exception = cause.getClass().getName() + ": " + value(cause.getMessage());
            test.observed = hex(firstGlError());
            test.passed = false;
        }
        tests.add(test);
    }

    private boolean allExpectedTestsPassed() {
        for (TestCase test : tests) {
            if (test.status != null && test.status.startsWith("skipped_")) continue;
            if (!test.passed) return false;
        }
        return true;
    }

    private static int currentFramebuffer() {
        int[] value = new int[1];
        GLES30.glGetIntegerv(GLES30.GL_DRAW_FRAMEBUFFER_BINDING, value, 0);
        return value[0];
    }

    private static int firstNonError(int... values) {
        for (int value : values) if (value != GLES30.GL_NO_ERROR) return value;
        return GLES30.GL_NO_ERROR;
    }

    private static int firstGlError() {
        return GLES30.glGetError();
    }

    private static int drainGlErrors() {
        int first = GLES30.GL_NO_ERROR;
        for (int index = 0; index < 32; index++) {
            int error = GLES30.glGetError();
            if (error == GLES30.GL_NO_ERROR) break;
            if (first == GLES30.GL_NO_ERROR) first = error;
        }
        return first;
    }

    private static String safeGlString(int name) {
        try {
            return value(GLES30.glGetString(name));
        } catch (Throwable error) {
            return "<error:" + error.getClass().getSimpleName() + ">";
        }
    }

    private static String safeEglString(EGLDisplay display, int name) {
        try {
            return value(EGL14.eglQueryString(display, name));
        } catch (Throwable error) {
            return "<error:" + error.getClass().getSimpleName() + ">";
        }
    }

    private static String value(String value) {
        return value == null ? "" : value;
    }

    private static String hex(int value) {
        return String.format(Locale.US, "0x%04X", value);
    }

    private void writeResult(ProbeResult result, File file) throws IOException {
        File parent = file.getParentFile();
        if (parent != null && !parent.exists() && !parent.mkdirs()) {
            throw new IOException("Could not create " + parent);
        }
        BufferedWriter writer = new BufferedWriter(new OutputStreamWriter(
                new FileOutputStream(file), StandardCharsets.UTF_8));
        try {
            writer.write("{\n");
            writer.write("  \"schema\": \"meomeoplayer.gles-invalidation.v1\",\n");
            writer.write("  \"probe\": \"GLESInvalidationProbe\",\n");
            writer.write("  \"android_api\": " + result.androidApi + ",\n");
            writer.write("  \"device\": \"" + json(result.device) + "\",\n");
            writer.write("  \"build_fingerprint\": \"" + json(result.buildFingerprint) + "\",\n");
            writer.write("  \"context_current\": " + result.contextCurrent + ",\n");
            writer.write("  \"egl_version\": \"" + json(result.eglVersion) + "\",\n");
            writer.write("  \"egl_extensions\": \"" + json(result.eglExtensions) + "\",\n");
            writer.write("  \"gl_vendor\": \"" + json(result.glVendor) + "\",\n");
            writer.write("  \"gl_renderer\": \"" + json(result.glRenderer) + "\",\n");
            writer.write("  \"gl_version\": \"" + json(result.glVersion) + "\",\n");
            writer.write("  \"gl_extensions\": \"" + json(result.glExtensions) + "\",\n");
            writer.write("  \"default_framebuffer\": " + result.defaultFramebuffer + ",\n");
            writer.write("  \"user_framebuffer\": " + result.userFramebuffer + ",\n");
            writer.write("  \"user_framebuffer_status\": \""
                    + json(result.userFramebufferStatus) + "\",\n");
            writer.write("  \"user_framebuffer_complete\": "
                    + result.userFramebufferComplete + ",\n");
            writer.write("  \"user_framebuffer_setup_error\": \""
                    + json(result.userFramebufferSetupError) + "\",\n");
            writer.write("  \"gl_errors_after_tests\": \""
                    + json(hex(result.glErrorsAfterTests)) + "\",\n");
            writer.write("  \"failure\": " + nullable(result.failure) + ",\n");
            writer.write("  \"pass\": " + result.pass + ",\n");
            writer.write("  \"tests\": [\n");
            for (int index = 0; index < tests.size(); index++) {
                TestCase test = tests.get(index);
                writer.write("    {\"name\":\"" + json(test.name) + "\"");
                writer.write(",\"api\":\"" + json(test.api) + "\"");
                writer.write(",\"count\":" + test.count);
                writer.write(",\"expected_error\":\"" + json(test.expected) + "\"");
                writer.write(",\"observed_error\":" + nullable(test.observed));
                writer.write(",\"jni_call_issued\":" + test.jniCallIssued);
                writer.write(",\"jni_dispatch\":\"" + json(test.jniDispatch) + "\"");
                writer.write(",\"extension_advertised\":" + test.extensionAdvertised);
                writer.write(",\"passed\":" + test.passed);
                writer.write(",\"status\":" + nullable(test.status));
                writer.write(",\"exception\":" + nullable(test.exception) + "}");
                if (index + 1 < tests.size()) writer.write(",");
                writer.write("\n");
            }
            writer.write("  ]\n");
            writer.write("}\n");
        } finally {
            writer.close();
        }
    }

    private static String nullable(String value) {
        return value == null ? "null" : "\"" + json(value) + "\"";
    }

    private static String json(String value) {
        if (value == null) return "";
        StringBuilder escaped = new StringBuilder(value.length() + 16);
        for (int index = 0; index < value.length(); index++) {
            char character = value.charAt(index);
            switch (character) {
                case '\\': escaped.append("\\\\"); break;
                case '"': escaped.append("\\\""); break;
                case '\n': escaped.append("\\n"); break;
                case '\r': escaped.append("\\r"); break;
                case '\t': escaped.append("\\t"); break;
                default:
                    if (character < 0x20) escaped.append('?');
                    else escaped.append(character);
            }
        }
        return escaped.toString();
    }

    private static final class ProbeResult {
        int androidApi;
        String device = "";
        String buildFingerprint = "";
        boolean contextCurrent;
        String eglVersion = "";
        String eglExtensions = "";
        String glVendor = "";
        String glRenderer = "";
        String glVersion = "";
        String glExtensions = "";
        int defaultFramebuffer;
        int userFramebuffer;
        String userFramebufferStatus = "";
        boolean userFramebufferComplete;
        String userFramebufferSetupError = "";
        int glErrorsAfterTests;
        String failure;
        boolean pass;
    }

    private static final class TestCase {
        String name;
        String api;
        int count;
        String expected;
        String observed;
        String status;
        String exception;
        boolean jniCallIssued;
        String jniDispatch = "not_observed";
        boolean extensionAdvertised;
        boolean passed;
    }
}
