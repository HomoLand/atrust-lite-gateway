/*
 * Minimal headless stub for libXtst.so.6 with zero external dependencies.
 *
 * All XRecord entry points safely return NULL/0 when no X11 display is present.
 *
 * License: MIT
 */

#include <stddef.h>

#define EXPORT __attribute__((visibility("default")))

typedef void (*XRecordInterceptProc)(char *closure, void *recorded_data);

EXPORT void *XRecordAllocRange(void)
{
    return NULL;
}

EXPORT unsigned long XRecordCreateContext(void *display,
                                          int datum_flags,
                                          unsigned long *clients,
                                          int nclients,
                                          void **ranges,
                                          int nranges)
{
    (void)display;
    (void)datum_flags;
    (void)clients;
    (void)nclients;
    (void)ranges;
    (void)nranges;
    return 0;
}

EXPORT int XRecordDisableContext(void *display, unsigned long context)
{
    (void)display;
    (void)context;
    return 0;
}

EXPORT int XRecordEnableContext(void *display,
                                unsigned long context,
                                XRecordInterceptProc callback,
                                char *closure)
{
    (void)display;
    (void)context;
    (void)callback;
    (void)closure;
    return 0;
}

EXPORT void XRecordFreeData(void *data)
{
    (void)data;
}
