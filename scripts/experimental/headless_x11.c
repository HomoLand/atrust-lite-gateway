/*
 * Minimal headless stub for libX11.so.6 with zero external dependencies.
 *
 * Matches the behavior observed when DISPLAY is unset in headless containers:
 * XOpenDisplay always returns NULL and the remaining symbols are safe no-ops.
 *
 * License: MIT
 */

#include <stddef.h>

#define EXPORT __attribute__((visibility("default")))

typedef int (*XErrorHandler)(void *display, void *error_event);
typedef int (*XIOErrorHandler)(void *display);

EXPORT void *XOpenDisplay(const char *display_name)
{
    (void)display_name;
    return NULL;
}

EXPORT int XCloseDisplay(void *display)
{
    (void)display;
    return 0;
}

EXPORT int XFree(void *data)
{
    (void)data;
    return 0;
}

EXPORT XErrorHandler XSetErrorHandler(XErrorHandler handler)
{
    (void)handler;
    return NULL;
}

EXPORT XIOErrorHandler XSetIOErrorHandler(XIOErrorHandler handler)
{
    (void)handler;
    return NULL;
}

EXPORT int XSync(void *display, int discard)
{
    (void)display;
    (void)discard;
    return 0;
}
