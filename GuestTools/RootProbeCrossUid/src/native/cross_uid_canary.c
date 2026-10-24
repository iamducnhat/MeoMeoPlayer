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

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void* g_page;
static size_t g_page_size;
static uint8_t g_marker[kCanaryBytes];

static size_t PageSize(void) {
    if (g_page_size != 0) return g_page_size;
    long value = sysconf(_SC_PAGESIZE);
    if (value <= 0) return 0;
    g_page_size = (size_t)value;
    return g_page_size;
}

static int MarkerLength(JNIEnv* env, jbyteArray marker) {
    return env != NULL && marker != NULL
            && (*env)->GetArrayLength(env, marker) == (jsize)kCanaryBytes;
}

static int HasIntactMarkerLocked(void) {
    return g_page != NULL
            && PageSize() >= kCanaryBytes
            && memcmp(g_page, g_marker, kCanaryBytes) == 0;
}

JNIEXPORT jlong JNICALL
Java_dev_meomeoplayer_rootprobecrossuid_target_TargetCanary_initialize(
        JNIEnv* env, jclass unused_class, jbyteArray marker) {
    jlong result = 0;
    size_t page_size;
    void* page;
    (void)unused_class;

    if (!MarkerLength(env, marker)) return 0;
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
    (*env)->GetByteArrayRegion(env, marker, 0, (jsize)kCanaryBytes, (jbyte*)g_marker);
    if ((*env)->ExceptionCheck(env)) {
        munmap(page, page_size);
        memset(g_marker, 0, sizeof(g_marker));
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    // GetByteArrayRegion copied into g_marker, so initialize the private page
    // only after the copy succeeds and keep it read-only for the rest of the run.
    memcpy(page, g_marker, kCanaryBytes);
    if (mprotect(page, page_size, PROT_READ) != 0) {
        munmap(page, page_size);
        memset(g_marker, 0, sizeof(g_marker));
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    g_page = page;
    result = (jlong)(uintptr_t)g_page;
    pthread_mutex_unlock(&g_lock);
    return result;
}

JNIEXPORT jint JNICALL
Java_dev_meomeoplayer_rootprobecrossuid_target_TargetCanary_length(
        JNIEnv* unused_env, jclass unused_class) {
    (void)unused_env;
    (void)unused_class;
    return (jint)kCanaryBytes;
}

JNIEXPORT jboolean JNICALL
Java_dev_meomeoplayer_rootprobecrossuid_target_TargetCanary_intact(
        JNIEnv* unused_env, jclass unused_class) {
    jboolean result;
    (void)unused_env;
    (void)unused_class;
    pthread_mutex_lock(&g_lock);
    result = HasIntactMarkerLocked() ? JNI_TRUE : JNI_FALSE;
    pthread_mutex_unlock(&g_lock);
    return result;
}

JNIEXPORT void JNICALL
Java_dev_meomeoplayer_rootprobecrossuid_target_TargetCanary_release(
        JNIEnv* unused_env, jclass unused_class) {
    (void)unused_env;
    (void)unused_class;
    pthread_mutex_lock(&g_lock);
    if (g_page != NULL) {
        munmap(g_page, PageSize());
        g_page = NULL;
    }
    memset(g_marker, 0, sizeof(g_marker));
    pthread_mutex_unlock(&g_lock);
}
