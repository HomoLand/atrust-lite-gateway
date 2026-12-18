/*
 * Minimal headless stub for libgobject-2.0.so.0 with zero external dependencies.
 *
 * Provides safe no-op replacements for g_object_unref and g_signal_connect_data
 * in headless environments where desktop GIO/GObject types are stubbed out.
 *
 * License: MIT
 */

#include <stddef.h>

#define EXPORT __attribute__((visibility("default")))

EXPORT void g_object_unref(void *object)
{
    (void)object;
}

EXPORT unsigned long g_signal_connect_data(void *instance,
                                           const char *detailed_signal,
                                           void (*c_handler)(void),
                                           void *data,
                                           void (*destroy_data)(void *, void *),
                                           int connect_flags)
{
    (void)instance;
    (void)detailed_signal;
    (void)c_handler;
    (void)data;
    (void)destroy_data;
    (void)connect_flags;
    return 0UL;
}
