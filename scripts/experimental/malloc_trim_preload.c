/*
 * Optional LD_PRELOAD helper (libmalloc_trim.so) that periodically calls
 * malloc_trim(0) to return unlocked idle glibc heap pages back to the OS.
 *
 * Disabled (zero threads, zero overhead) unless
 * ATRUST_MALLOC_TRIM_INTERVAL_SECONDS is set to a positive integer.
 * Positive values below 15 seconds are clamped to 15 seconds.
 *
 * License: MIT
 */

#include <errno.h>
#include <limits.h>
#include <malloc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

static void *trim_worker(void *arg)
{
    unsigned int interval = (unsigned int)(uintptr_t)arg;
    for (;;) {
        unsigned int remaining = interval;
        while (remaining > 0U) {
            remaining = sleep(remaining);
        }
        (void)malloc_trim(0);
    }
    return NULL;
}

__attribute__((constructor))
static void init_malloc_trim_preload(void)
{
    const char *env = getenv("ATRUST_MALLOC_TRIM_INTERVAL_SECONDS");
    if (env == NULL || env[0] == '\0') {
        return;
    }

    char *end = NULL;
    errno = 0;
    long val = strtol(env, &end, 10);
    if (errno != 0 || end == env || *end != '\0' || val <= 0L) {
        return;
    }
    if (val < 15L) {
        val = 15L;
    } else if (val > (long)UINT_MAX) {
        val = (long)UINT_MAX;
    }

    pthread_attr_t attr;
    if (pthread_attr_init(&attr) != 0) {
        return;
    }
    (void)pthread_attr_setstacksize(&attr, 65536U);
    (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);

    pthread_t tid;
    (void)pthread_create(&tid, &attr, trim_worker, (void *)(uintptr_t)(unsigned int)val);
    (void)pthread_attr_destroy(&attr);
}
