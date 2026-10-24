// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

#include <jni.h>

#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>

#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum {
    kCanaryBytes = 32,
};

static const char kMarkerSeed[] = "MEOMEO_ROOT_CANARY_V1";
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void* g_page;
static size_t g_page_size;
static void* g_companion_page;
static uint8_t g_companion_marker[kCanaryBytes];

static uint8_t MarkerByte(size_t index) {
    const size_t seed_length = sizeof(kMarkerSeed) - 1;
    const uint8_t seed = (uint8_t)kMarkerSeed[index % seed_length];
    return (uint8_t)(seed ^ (uint8_t)(index * 31U));
}

static size_t PageSize(void) {
    if (g_page_size != 0) return g_page_size;
    const long system_page_size = sysconf(_SC_PAGESIZE);
    if (system_page_size <= 0) return 0;
    g_page_size = (size_t)system_page_size;
    return g_page_size;
}

static int HasIntactMarkerLocked(void) {
    uint8_t expected[kCanaryBytes];
    size_t index;
    if (g_page == NULL || PageSize() < kCanaryBytes) return 0;
    for (index = 0; index < kCanaryBytes; ++index) {
        expected[index] = MarkerByte(index);
    }
    return memcmp(g_page, expected, kCanaryBytes) == 0;
}

JNIEXPORT jlong JNICALL
Java_dev_meomeoplayer_rootprobe_OwnCanary_initialize(JNIEnv* unused_env, jclass unused_class) {
    jlong result = 0;
    size_t index;
    size_t page_size;
    void* page;
    uint8_t* bytes;
    (void)unused_env;
    (void)unused_class;

    pthread_mutex_lock(&g_lock);
    if (g_page != NULL) {
        result = (jlong)(uintptr_t)g_page;
        pthread_mutex_unlock(&g_lock);
        return result;
    }

    page_size = PageSize();
    if (page_size < kCanaryBytes) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    page = mmap(NULL, page_size, PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (page == MAP_FAILED) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }

    bytes = (uint8_t*)page;
    for (index = 0; index < kCanaryBytes; ++index) {
        bytes[index] = MarkerByte(index);
    }
    if (mprotect(page, page_size, PROT_READ) != 0) {
        munmap(page, page_size);
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    g_page = page;
    result = (jlong)(uintptr_t)g_page;
    pthread_mutex_unlock(&g_lock);
    return result;
}

JNIEXPORT jbyteArray JNICALL
Java_dev_meomeoplayer_rootprobe_OwnCanary_marker(JNIEnv* env, jclass unused_class) {
    jbyteArray result = NULL;
    jbyte expected[kCanaryBytes];
    size_t index;
    (void)unused_class;

    pthread_mutex_lock(&g_lock);
    if (g_page != NULL) {
        result = (*env)->NewByteArray(env, (jsize)kCanaryBytes);
        if (result != NULL) {
            for (index = 0; index < kCanaryBytes; ++index) {
                expected[index] = (jbyte)MarkerByte(index);
            }
            (*env)->SetByteArrayRegion(env, result, 0, (jsize)kCanaryBytes, expected);
        }
    }
    pthread_mutex_unlock(&g_lock);
    return result;
}

JNIEXPORT jint JNICALL
Java_dev_meomeoplayer_rootprobe_OwnCanary_length(JNIEnv* unused_env, jclass unused_class) {
    (void)unused_env;
    (void)unused_class;
    return (jint)kCanaryBytes;
}

JNIEXPORT jboolean JNICALL
Java_dev_meomeoplayer_rootprobe_OwnCanary_intact(JNIEnv* unused_env, jclass unused_class) {
    jboolean result;
    (void)unused_env;
    (void)unused_class;
    pthread_mutex_lock(&g_lock);
    result = HasIntactMarkerLocked() ? JNI_TRUE : JNI_FALSE;
    pthread_mutex_unlock(&g_lock);
    return result;
}

static int CompanionMarkerLength(JNIEnv* env, jbyteArray marker) {
    if (env == NULL || marker == NULL) return 0;
    return (*env)->GetArrayLength(env, marker) == (jsize)kCanaryBytes;
}

static int HasCompanionMarkerLocked(void) {
    if (g_companion_page == NULL || PageSize() < kCanaryBytes) return 0;
    return memcmp(g_companion_page, g_companion_marker, kCanaryBytes) == 0;
}

JNIEXPORT jlong JNICALL
Java_dev_meomeoplayer_rootprobe_CompanionCanary_initialize(
        JNIEnv* env, jclass unused_class, jbyteArray marker) {
    jlong result = 0;
    size_t page_size;
    void* page;
    (void)unused_class;

    if (!CompanionMarkerLength(env, marker)) return 0;
    pthread_mutex_lock(&g_lock);
    if (g_companion_page != NULL) {
        result = (jlong)(uintptr_t)g_companion_page;
        pthread_mutex_unlock(&g_lock);
        return result;
    }

    page_size = PageSize();
    if (page_size < kCanaryBytes) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    page = mmap(NULL, page_size, PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (page == MAP_FAILED) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    (*env)->GetByteArrayRegion(env, marker, 0, (jsize)kCanaryBytes,
            (jbyte*)g_companion_marker);
    if ((*env)->ExceptionCheck(env)) {
        munmap(page, page_size);
        memset(g_companion_marker, 0, sizeof(g_companion_marker));
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    memcpy(page, g_companion_marker, kCanaryBytes);
    if (mprotect(page, page_size, PROT_READ) != 0) {
        munmap(page, page_size);
        memset(g_companion_marker, 0, sizeof(g_companion_marker));
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    g_companion_page = page;
    result = (jlong)(uintptr_t)g_companion_page;
    pthread_mutex_unlock(&g_lock);
    return result;
}

JNIEXPORT jint JNICALL
Java_dev_meomeoplayer_rootprobe_CompanionCanary_length(
        JNIEnv* unused_env, jclass unused_class) {
    (void)unused_env;
    (void)unused_class;
    return (jint)kCanaryBytes;
}

JNIEXPORT jboolean JNICALL
Java_dev_meomeoplayer_rootprobe_CompanionCanary_intact(
        JNIEnv* unused_env, jclass unused_class) {
    jboolean result;
    (void)unused_env;
    (void)unused_class;
    pthread_mutex_lock(&g_lock);
    result = HasCompanionMarkerLocked() ? JNI_TRUE : JNI_FALSE;
    pthread_mutex_unlock(&g_lock);
    return result;
}

JNIEXPORT void JNICALL
Java_dev_meomeoplayer_rootprobe_CompanionCanary_release(
        JNIEnv* unused_env, jclass unused_class) {
    (void)unused_env;
    (void)unused_class;
    pthread_mutex_lock(&g_lock);
    if (g_companion_page != NULL) {
        (void)munmap(g_companion_page, PageSize());
        g_companion_page = NULL;
    }
    memset(g_companion_marker, 0, sizeof(g_companion_marker));
    pthread_mutex_unlock(&g_lock);
}
