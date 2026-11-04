// Copyright 2026 The MeoMeoPlayer Authors
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Standalone Android EGL/GLES lifecycle probe for the gfxstream ColorBuffer
// bind race.  The probe is deliberately a cc_binary rather than a product
// package: a Linux builder can compile it with `m
// meomeo_colorbuffer_bind_sync_stress`, push it with ADB, and remove it after
// validation without making the guest image heavier.
//
// The positive modes use the real EGL pbuffer and
// EGL_ANDROID_image_native_buffer/eglGetNativeClientBufferANDROID APIs. Every
// iteration records the result of each API call. A missing extension, failed
// allocation, EGL error, or GL error is reported as a failed/unsupported
// result; no result is manufactured from the requested iteration count.

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <android/hardware_buffer.h>

#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>

namespace {

constexpr int kDefaultIterations = 100;
constexpr EGLint kPbufferWidth = 16;
constexpr EGLint kPbufferHeight = 16;
constexpr char kRetirementDelayOption[] = "--retirement-delay-ms=";

struct Counters {
    int requested = 0;
    int iterations = 0;
    int passed = 0;
    int failed = 0;
    int unsupported = 0;
    int apiFailures = 0;
    int descriptorFailures = 0;
    int releaseFailures = 0;
    int releaseDeferred = 0;
    int glFailures = 0;
    int expectedRejections = 0;
    int unexpectedSuccesses = 0;
};

struct Runtime {
    EGLDisplay display = EGL_NO_DISPLAY;
    EGLConfig config = nullptr;
    EGLContext context = EGL_NO_CONTEXT;
};

struct NativeBufferProcs {
    PFNEGLCREATEIMAGEKHRPROC createImage = nullptr;
    PFNEGLDESTROYIMAGEKHRPROC destroyImage = nullptr;
    PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC getNativeClientBuffer = nullptr;
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC imageTarget = nullptr;
};

enum class Mode {
    kPbuffer,
    kNativeBuffer,
    kBoth,
    kLegacyNegative,
};

struct Options {
    Mode mode = Mode::kBoth;
    int iterations = kDefaultIterations;
    int retirementDelayMs = 0;
    bool requireNative = false;
};

const char* modeName(Mode mode) {
    switch (mode) {
        case Mode::kPbuffer:
            return "pbuffer";
        case Mode::kNativeBuffer:
            return "native-buffer";
        case Mode::kBoth:
            return "both";
        case Mode::kLegacyNegative:
            return "legacy-negative";
    }
    return "unknown";
}

bool parsePositiveInt(const char* text, int* value) {
    if (text == nullptr || *text == '\0') return false;
    errno = 0;
    char* end = nullptr;
    const long parsed = std::strtol(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || parsed <= 0 || parsed > 1000000) {
        return false;
    }
    *value = static_cast<int>(parsed);
    return true;
}

bool parseRetirementDelay(const char* text, int* value) {
    if (text == nullptr || *text == '\0') return false;
    errno = 0;
    char* end = nullptr;
    const long parsed = std::strtol(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || parsed < 0 || parsed > 30000) {
        return false;
    }
    *value = static_cast<int>(parsed);
    return true;
}

bool parseMode(const char* text, Mode* mode) {
    if (std::strcmp(text, "pbuffer") == 0) {
        *mode = Mode::kPbuffer;
        return true;
    }
    if (std::strcmp(text, "native") == 0 || std::strcmp(text, "native-buffer") == 0) {
        *mode = Mode::kNativeBuffer;
        return true;
    }
    if (std::strcmp(text, "both") == 0) {
        *mode = Mode::kBoth;
        return true;
    }
    if (std::strcmp(text, "legacy-negative") == 0) {
        *mode = Mode::kLegacyNegative;
        return true;
    }
    return false;
}

void printUsage(const char* argv0) {
    std::fprintf(
        stderr,
        "Usage: %s [--mode=pbuffer|native|both|legacy-negative] "
        "[--iterations=N] [--retirement-delay-ms=0..30000] [--require-native]\n",
        argv0);
}

bool parseOptions(int argc, char** argv, Options* options) {
    for (int i = 1; i < argc; ++i) {
        const char* argument = argv[i];
        if (std::strncmp(argument, "--mode=", 7) == 0) {
            if (!parseMode(argument + 7, &options->mode)) return false;
            continue;
        }
        if (std::strncmp(argument, "--iterations=", 13) == 0) {
            if (!parsePositiveInt(argument + 13, &options->iterations)) return false;
            continue;
        }
        constexpr std::size_t kRetirementDelayOptionLength =
            sizeof(kRetirementDelayOption) - 1;
        if (std::strncmp(argument, kRetirementDelayOption, kRetirementDelayOptionLength) == 0) {
            if (!parseRetirementDelay(argument + kRetirementDelayOptionLength,
                                      &options->retirementDelayMs)) {
                return false;
            }
            continue;
        }
        if (std::strcmp(argument, "--require-native") == 0) {
            options->requireNative = true;
            continue;
        }
        if (std::strcmp(argument, "--help") == 0 || std::strcmp(argument, "-h") == 0) {
            printUsage(argv[0]);
            return false;
        }
        return false;
    }
    if (options->mode == Mode::kNativeBuffer) options->requireNative = true;
    return true;
}

void printEglError(const char* operation, EGLint error) {
    std::fprintf(stderr, "colorbuffer-probe: %s failed (EGL error=0x%04x)\n", operation,
                 static_cast<unsigned>(error));
}

EGLint takeEglError() {
    const EGLint error = eglGetError();
    return error;
}

bool checkGl(const char* operation, Counters* counters) {
    const GLenum error = glGetError();
    if (error == GL_NO_ERROR) return true;
    ++counters->glFailures;
    std::fprintf(stderr, "colorbuffer-probe: %s failed (GL error=0x%04x)\n", operation,
                 static_cast<unsigned>(error));
    return false;
}

void waitForRetirement(int delayMs) {
    if (delayMs <= 0) return;
    std::this_thread::sleep_for(std::chrono::milliseconds(delayMs));
}

bool checkPostCloseReadback(const char* label, Counters* counters) {
    bool passed = true;
    glFinish();
    if (!checkGl(label, counters)) passed = false;

    unsigned char pixel[4] = {0, 0, 0, 0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    if (!checkGl("post-close readback", counters)) {
        passed = false;
    } else {
        std::printf("%s pixel=%u,%u,%u,%u\n", label, static_cast<unsigned>(pixel[0]),
                    static_cast<unsigned>(pixel[1]), static_cast<unsigned>(pixel[2]),
                    static_cast<unsigned>(pixel[3]));
    }
    return passed;
}

bool choosePbufferConfig(EGLDisplay display, EGLConfig* outConfig) {
    const EGLint attributes[] = {
        EGL_SURFACE_TYPE,
        EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE,
        EGL_OPENGL_ES2_BIT,
        EGL_BIND_TO_TEXTURE_RGBA,
        EGL_TRUE,
        EGL_RED_SIZE,
        8,
        EGL_GREEN_SIZE,
        8,
        EGL_BLUE_SIZE,
        8,
        EGL_ALPHA_SIZE,
        8,
        EGL_NONE,
    };
    EGLint count = 0;
    if (eglChooseConfig(display, attributes, outConfig, 1, &count) != EGL_TRUE || count != 1) {
        printEglError("eglChooseConfig", takeEglError());
        return false;
    }
    return true;
}

bool initializeRuntime(Runtime* runtime) {
    runtime->display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (runtime->display == EGL_NO_DISPLAY) {
        printEglError("eglGetDisplay", takeEglError());
        return false;
    }

    EGLint major = 0;
    EGLint minor = 0;
    if (eglInitialize(runtime->display, &major, &minor) != EGL_TRUE) {
        printEglError("eglInitialize", takeEglError());
        return false;
    }
    if (eglBindAPI(EGL_OPENGL_ES_API) != EGL_TRUE) {
        printEglError("eglBindAPI", takeEglError());
        return false;
    }
    if (!choosePbufferConfig(runtime->display, &runtime->config)) return false;

    const EGLint contextAttributes[] = {
        EGL_CONTEXT_CLIENT_VERSION,
        2,
        EGL_NONE,
    };
    runtime->context = eglCreateContext(runtime->display, runtime->config, EGL_NO_CONTEXT,
                                        contextAttributes);
    if (runtime->context == EGL_NO_CONTEXT) {
        printEglError("eglCreateContext", takeEglError());
        return false;
    }

    const char* vendor = eglQueryString(runtime->display, EGL_VENDOR);
    const char* version = eglQueryString(runtime->display, EGL_VERSION);
    const char* extensions = eglQueryString(runtime->display, EGL_EXTENSIONS);
    std::printf("runtime egl=%d.%d vendor=%s version=%s extensions=%s\n", major, minor,
                vendor != nullptr ? vendor : "<null>", version != nullptr ? version : "<null>",
                extensions != nullptr ? extensions : "<null>");
    return true;
}

void shutdownRuntime(Runtime* runtime) {
    if (runtime->display == EGL_NO_DISPLAY) return;
    eglMakeCurrent(runtime->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    if (runtime->context != EGL_NO_CONTEXT) eglDestroyContext(runtime->display, runtime->context);
    eglTerminate(runtime->display);
    runtime->context = EGL_NO_CONTEXT;
    runtime->display = EGL_NO_DISPLAY;
    runtime->config = nullptr;
}

bool makePbufferCurrent(const Runtime& runtime, EGLSurface surface, Counters* counters) {
    if (eglMakeCurrent(runtime.display, surface, surface, runtime.context) == EGL_TRUE) return true;
    ++counters->apiFailures;
    printEglError("eglMakeCurrent", takeEglError());
    return false;
}

bool runPbufferStress(const Runtime& runtime, int iterations, int retirementDelayMs,
                      Counters* counters) {
    const EGLint textureSurfaceAttributes[] = {
        EGL_WIDTH,
        kPbufferWidth,
        EGL_HEIGHT,
        kPbufferHeight,
        EGL_TEXTURE_FORMAT,
        EGL_TEXTURE_RGBA,
        EGL_TEXTURE_TARGET,
        EGL_TEXTURE_2D,
        EGL_NONE,
    };
    const EGLint renderSurfaceAttributes[] = {
        EGL_WIDTH,
        kPbufferWidth,
        EGL_HEIGHT,
        kPbufferHeight,
        EGL_NONE,
    };

    bool allPassed = true;
    for (int i = 0; i < iterations; ++i) {
        ++counters->iterations;
        bool passed = true;
        bool producerCurrent = false;
        bool renderCurrent = false;
        GLuint texture = 0;
        EGLSurface textureSurface = eglCreatePbufferSurface(runtime.display, runtime.config,
                                                            textureSurfaceAttributes);
        EGLSurface renderSurface = eglCreatePbufferSurface(runtime.display, runtime.config,
                                                           renderSurfaceAttributes);
        if (textureSurface == EGL_NO_SURFACE || renderSurface == EGL_NO_SURFACE) {
            ++counters->apiFailures;
            printEglError("eglCreatePbufferSurface(texture/render)", takeEglError());
            passed = false;
        }

        // Render the ColorBuffer while the texture surface is current. EGL's
        // pbuffer binding contract requires switching to another draw/read
        // surface before eglBindTexImage; keeping the producer current would
        // turn this into an EGL_BAD_ACCESS validation test rather than the
        // lifetime race under investigation.
        if (passed) {
            if (!makePbufferCurrent(runtime, textureSurface, counters)) {
                passed = false;
            } else {
                producerCurrent = true;
            }
        }

        if (passed) {
            glViewport(0, 0, kPbufferWidth, kPbufferHeight);
            const float red = (i & 1) != 0 ? 1.0f : 0.0f;
            glClearColor(red, 0.25f, 0.5f, 1.0f);
            glClear(GL_COLOR_BUFFER_BIT);
            if (!checkGl("pbuffer producer clear", counters)) passed = false;
            glFinish();
            if (!checkGl("pbuffer producer finish", counters)) passed = false;

            unsigned char pixel[4] = {0, 0, 0, 0};
            glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
            if (!checkGl("pbuffer producer readback", counters)) {
                passed = false;
            } else {
                std::printf("pbuffer iteration=%d pixel=%u,%u,%u,%u\n", i,
                            static_cast<unsigned>(pixel[0]), static_cast<unsigned>(pixel[1]),
                            static_cast<unsigned>(pixel[2]), static_cast<unsigned>(pixel[3]));
            }
        }

        // Move the context away from the producer before binding. This is the
        // same ordering used by ANGLE's pbuffer tests and leaves the producer
        // eligible for the immediate close below.
        if (passed &&
            eglMakeCurrent(runtime.display, renderSurface, renderSurface, runtime.context) !=
                EGL_TRUE) {
            ++counters->apiFailures;
            printEglError("eglMakeCurrent(render pbuffer)", takeEglError());
            passed = false;
        } else if (passed) {
            producerCurrent = false;
            renderCurrent = true;
        }

        if (!passed && producerCurrent) {
            // The producer may still be current only on an earlier setup
            // failure, before a bind was attempted. Detach it before entering
            // the bind/close window so the normal path has no context call in
            // that interval.
            if (eglMakeCurrent(runtime.display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT) !=
                EGL_TRUE) {
                ++counters->apiFailures;
                printEglError("eglMakeCurrent(detach producer failure)", takeEglError());
            }
            producerCurrent = false;
        }

        if (passed) {
            glGenTextures(1, &texture);
            glBindTexture(GL_TEXTURE_2D, texture);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
            if (!checkGl("pbuffer texture setup", counters)) passed = false;

            // This call is the guest producer changed by the compatibility
            // patch. We close the producer's lifetime immediately after the
            // bind while the destination context remains current.
            if (eglBindTexImage(runtime.display, textureSurface, EGL_BACK_BUFFER) != EGL_TRUE) {
                ++counters->apiFailures;
                printEglError("eglBindTexImage", takeEglError());
                passed = false;
            }
        }

        // Do not issue a GL query, readback, release, or context transition
        // between the bind and producer close. Those operations can flush the
        // render-control stream and make an unfenced guest look healthy.
        ++counters->releaseDeferred;
        if (textureSurface != EGL_NO_SURFACE &&
            eglDestroySurface(runtime.display, textureSurface) != EGL_TRUE) {
            ++counters->apiFailures;
            printEglError("eglDestroySurface(texture pbuffer)", takeEglError());
            passed = false;
        } else {
            textureSurface = EGL_NO_SURFACE;
        }

        waitForRetirement(retirementDelayMs);
        if (renderCurrent && !checkPostCloseReadback("pbuffer post-close", counters)) {
            passed = false;
        }

        // Delete the destination texture only after the producer close and
        // post-close retirement check have completed.
        if (texture != 0 && renderCurrent) glDeleteTextures(1, &texture);
        if (renderCurrent &&
            eglMakeCurrent(runtime.display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT) !=
                EGL_TRUE) {
            ++counters->apiFailures;
            printEglError("eglMakeCurrent(detach pbuffer)", takeEglError());
            passed = false;
        }
        if (renderSurface != EGL_NO_SURFACE &&
            eglDestroySurface(runtime.display, renderSurface) != EGL_TRUE) {
            ++counters->apiFailures;
            printEglError("eglDestroySurface(render pbuffer)", takeEglError());
            passed = false;
        }
        if (textureSurface != EGL_NO_SURFACE) {
            // Keep cleanup deterministic if the first producer close failed;
            // the iteration is already failed and this retry is after the
            // diagnostic delay.
            if (eglDestroySurface(runtime.display, textureSurface) != EGL_TRUE) {
                ++counters->apiFailures;
                printEglError("eglDestroySurface(texture cleanup)", takeEglError());
            }
        }

        if (passed) {
            ++counters->passed;
        } else {
            ++counters->failed;
            allPassed = false;
        }
    }

    return allPassed;
}

NativeBufferProcs loadNativeBufferProcs() {
    NativeBufferProcs procs;
    procs.createImage = reinterpret_cast<PFNEGLCREATEIMAGEKHRPROC>(
        eglGetProcAddress("eglCreateImageKHR"));
    procs.destroyImage = reinterpret_cast<PFNEGLDESTROYIMAGEKHRPROC>(
        eglGetProcAddress("eglDestroyImageKHR"));
    procs.getNativeClientBuffer = reinterpret_cast<PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC>(
        eglGetProcAddress("eglGetNativeClientBufferANDROID"));
    procs.imageTarget = reinterpret_cast<PFNGLEGLIMAGETARGETTEXTURE2DOESPROC>(
        eglGetProcAddress("glEGLImageTargetTexture2DOES"));
    return procs;
}

bool hasNativeBufferProcs(const NativeBufferProcs& procs) {
    return procs.createImage != nullptr && procs.destroyImage != nullptr &&
           procs.getNativeClientBuffer != nullptr && procs.imageTarget != nullptr;
}

bool runNativeBufferStress(const Runtime& runtime, int iterations, int retirementDelayMs,
                           Counters* counters) {
    const NativeBufferProcs procs = loadNativeBufferProcs();
    if (!hasNativeBufferProcs(procs)) {
        ++counters->unsupported;
        std::fprintf(stderr,
                     "colorbuffer-probe: native-buffer extensions unavailable; "
                     "no native iterations were counted as passed\n");
        return false;
    }

    const EGLint surfaceAttributes[] = {
        EGL_WIDTH,
        kPbufferWidth,
        EGL_HEIGHT,
        kPbufferHeight,
        EGL_NONE,
    };
    EGLSurface surface = eglCreatePbufferSurface(runtime.display, runtime.config, surfaceAttributes);
    if (surface == EGL_NO_SURFACE) {
        ++counters->apiFailures;
        printEglError("native setup pbuffer", takeEglError());
        return false;
    }
    if (!makePbufferCurrent(runtime, surface, counters)) {
        if (surface != EGL_NO_SURFACE) eglDestroySurface(runtime.display, surface);
        return false;
    }

    GLuint texture = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    if (!checkGl("native texture setup", counters)) {
        glDeleteTextures(1, &texture);
        eglMakeCurrent(runtime.display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglDestroySurface(runtime.display, surface);
        return false;
    }

    const EGLint imageAttributes[] = {
        EGL_IMAGE_PRESERVED_KHR,
        EGL_TRUE,
        EGL_NONE,
    };
    bool allPassed = true;
    for (int i = 0; i < iterations; ++i) {
        ++counters->iterations;
        bool passed = true;
        AHardwareBuffer_Desc description = {};
        description.width = kPbufferWidth;
        description.height = kPbufferHeight;
        description.layers = 1;
        description.format = AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM;
        description.usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
                            AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT;

        AHardwareBuffer* buffer = nullptr;
        const int allocationResult = AHardwareBuffer_allocate(&description, &buffer);
        if (allocationResult != 0 || buffer == nullptr) {
            ++counters->apiFailures;
            std::fprintf(stderr,
                         "colorbuffer-probe: AHardwareBuffer_allocate failed at iteration %d "
                         "(result=%d)\n",
                         i, allocationResult);
            passed = false;
        }

        if (passed) {
            AHardwareBuffer_Desc actualDescription = {};
            AHardwareBuffer_describe(buffer, &actualDescription);
            if (actualDescription.width != description.width ||
                actualDescription.height != description.height ||
                actualDescription.layers != description.layers ||
                actualDescription.format != description.format) {
                ++counters->descriptorFailures;
                std::fprintf(stderr,
                             "colorbuffer-probe: AHardwareBuffer description mismatch at "
                             "iteration %d (actual=%ux%u layers=%u format=0x%x)\n",
                             i, actualDescription.width, actualDescription.height,
                             actualDescription.layers, actualDescription.format);
                passed = false;
            }
        }

        EGLImageKHR image = EGL_NO_IMAGE_KHR;
        if (passed) {
            const EGLClientBuffer clientBuffer = procs.getNativeClientBuffer(buffer);
            if (clientBuffer == nullptr) {
                ++counters->apiFailures;
                std::fprintf(stderr,
                             "colorbuffer-probe: eglGetNativeClientBufferANDROID returned "
                             "null at iteration %d\n",
                             i);
                passed = false;
            } else {
                image = procs.createImage(runtime.display, EGL_NO_CONTEXT,
                                          EGL_NATIVE_BUFFER_ANDROID, clientBuffer, imageAttributes);
                if (image == EGL_NO_IMAGE_KHR) {
                    ++counters->apiFailures;
                    printEglError("eglCreateImageKHR(native buffer)", takeEglError());
                    passed = false;
                }
            }
        }

        if (passed) {
            // Do not call glGetError or glFinish here. Either can flush the
            // asynchronous bind before the producer-side image close and make
            // the unfenced guest appear to pass.
            procs.imageTarget(GL_TEXTURE_2D, image);
        }

        if (image != EGL_NO_IMAGE_KHR && procs.destroyImage(runtime.display, image) != EGL_TRUE) {
            ++counters->apiFailures;
            printEglError("eglDestroyImageKHR", takeEglError());
            passed = false;
        }
        image = EGL_NO_IMAGE_KHR;
        // Release only after EGL has dropped its image reference. This is the
        // producer-side close that used to race the asynchronous numeric bind.
        if (buffer != nullptr) {
            AHardwareBuffer_release(buffer);
            buffer = nullptr;
        }

        waitForRetirement(retirementDelayMs);
        if (!checkPostCloseReadback("native post-close", counters)) passed = false;

        if (passed) {
            ++counters->passed;
        } else {
            ++counters->failed;
            allPassed = false;
        }
    }

    glDeleteTextures(1, &texture);
    if (!checkGl("native texture teardown", counters)) allPassed = false;
    if (eglMakeCurrent(runtime.display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT) !=
        EGL_TRUE) {
        ++counters->apiFailures;
        printEglError("eglMakeCurrent(detach native pbuffer)", takeEglError());
        allPassed = false;
    }
    if (eglDestroySurface(runtime.display, surface) != EGL_TRUE) {
        ++counters->apiFailures;
        printEglError("eglDestroySurface(native pbuffer)", takeEglError());
        allPassed = false;
    }
    return allPassed;
}

bool runLegacyNegative(const Runtime& runtime, int iterations, Counters* counters) {
    // This is a deliberately invalid API control. It does not claim to prove
    // the old asynchronous race; it proves that the deployed EGL stack
    // rejects the stale/no-surface calls instead of reporting a manufactured
    // success. It is useful alongside the positive bind/destroy stress.
    bool allRejected = true;
    for (int i = 0; i < iterations; ++i) {
        ++counters->iterations;
        const EGLBoolean bindResult =
            eglBindTexImage(runtime.display, EGL_NO_SURFACE, EGL_BACK_BUFFER);
        const EGLint bindError = takeEglError();
        if (bindResult == EGL_FALSE && bindError != EGL_SUCCESS) {
            ++counters->expectedRejections;
        } else {
            ++counters->unexpectedSuccesses;
            ++counters->failed;
            allRejected = false;
            std::fprintf(stderr,
                         "colorbuffer-probe: legacy-negative bind unexpectedly succeeded "
                         "at iteration %d (result=%d error=0x%04x)\n",
                         i, bindResult, static_cast<unsigned>(bindError));
        }

        const EGLBoolean releaseResult =
            eglReleaseTexImage(runtime.display, EGL_NO_SURFACE, EGL_BACK_BUFFER);
        const EGLint releaseError = takeEglError();
        if (releaseResult == EGL_FALSE && releaseError != EGL_SUCCESS) {
            ++counters->expectedRejections;
        } else {
            ++counters->unexpectedSuccesses;
            ++counters->failed;
            allRejected = false;
            std::fprintf(stderr,
                         "colorbuffer-probe: legacy-negative release unexpectedly succeeded "
                         "at iteration %d (result=%d error=0x%04x)\n",
                         i, releaseResult, static_cast<unsigned>(releaseError));
        }
        if (allRejected) ++counters->passed;
    }
    return allRejected;
}

void printCounters(const char* label, const Counters& counters) {
    std::printf(
        "result label=%s requested=%d iterations=%d passed=%d failed=%d unsupported=%d "
        "api_failures=%d descriptor_failures=%d release_failures=%d release_deferred=%d "
        "gl_failures=%d "
        "expected_rejections=%d "
        "unexpected_successes=%d\n",
        label, counters.requested, counters.iterations, counters.passed, counters.failed,
        counters.unsupported, counters.apiFailures, counters.descriptorFailures,
        counters.releaseFailures, counters.releaseDeferred, counters.glFailures,
        counters.expectedRejections, counters.unexpectedSuccesses);
}

}  // namespace

int main(int argc, char** argv) {
    Options options;
    if (!parseOptions(argc, argv, &options)) {
        printUsage(argv[0]);
        return 2;
    }

    std::printf("colorbuffer-probe mode=%s iterations=%d retirement_delay_ms=%d require_native=%s\n",
                modeName(options.mode), options.iterations, options.retirementDelayMs,
                options.requireNative ? "true" : "false");

    Runtime runtime;
    if (!initializeRuntime(&runtime)) {
        std::fprintf(stderr, "colorbuffer-probe: EGL runtime initialization failed\n");
        return 3;
    }

    bool passed = true;
    Counters pbufferCounters;
    pbufferCounters.requested = options.iterations;
    Counters nativeCounters;
    nativeCounters.requested = options.iterations;
    Counters negativeCounters;
    negativeCounters.requested = options.iterations;

    if (options.mode == Mode::kPbuffer || options.mode == Mode::kBoth) {
        passed = runPbufferStress(runtime, options.iterations, options.retirementDelayMs,
                                   &pbufferCounters) && passed;
        printCounters("pbuffer", pbufferCounters);
    }
    if (options.mode == Mode::kNativeBuffer || options.mode == Mode::kBoth) {
        const bool nativePassed = runNativeBufferStress(
            runtime, options.iterations, options.retirementDelayMs, &nativeCounters);
        // Combined mode is a required two-producer validation. An unavailable
        // native-buffer extension or a failed native iteration must fail the
        // command rather than letting the pbuffer half mask it.
        passed = nativePassed && passed;
        printCounters("native-buffer", nativeCounters);
    }
    if (options.mode == Mode::kLegacyNegative) {
        passed = runLegacyNegative(runtime, options.iterations, &negativeCounters) && passed;
        printCounters("legacy-negative", negativeCounters);
    }

    shutdownRuntime(&runtime);
    std::printf("colorbuffer-probe final=%s\n", passed ? "PASS" : "FAIL");
    return passed ? 0 : 1;
}
