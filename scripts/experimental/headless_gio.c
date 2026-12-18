/*
 * Minimal headless stub for libgio-2.0.so.0 depending only on libglib-2.0.so.0.
 *
 * Returns NULL/0 for desktop integration and D-Bus proxy entry points that are
 * unused in headless containers. Populates caller-provided GError output slots
 * via GLib's g_set_error_literal() so callers that follow the GLib GError
 * contract (dereferencing error->message on NULL/FALSE return and freeing with
 * g_error_free()) never hit a NULL dereference or mismatched allocator.
 *
 * License: MIT
 */

#include <stddef.h>
#include <stdint.h>

#define EXPORT __attribute__((visibility("default")))

/* Provided by libglib-2.0.so.0 (already linked by libQt5Core.so.5). */
extern uint32_t g_quark_from_static_string(const char *string);
extern void g_set_error_literal(void **err, uint32_t domain, int code, const char *message);

static void set_unavailable_error(void **error, const char *message)
{
    if (error != NULL && *error == NULL) {
        g_set_error_literal(error, g_quark_from_static_string("atrust-headless-gio"), 1, message);
    }
}

EXPORT void *g_app_info_get_default_for_type(const char *content_type, int must_support_uris)
{
    (void)content_type;
    (void)must_support_uris;
    return NULL;
}

EXPORT void *g_app_info_get_default_for_uri_scheme(const char *uri_scheme)
{
    (void)uri_scheme;
    return NULL;
}

EXPORT int g_app_info_launch(void *appinfo, void *files, void *context, void **error)
{
    (void)appinfo;
    (void)files;
    (void)context;
    set_unavailable_error(error, "Desktop app launch unavailable in headless container");
    return 0;
}

EXPORT int g_dbus_error_strip_remote_error(void *error)
{
    (void)error;
    return 0;
}

EXPORT void *g_dbus_proxy_new_for_bus_sync(int bus_type,
                                           unsigned int flags,
                                           void *info,
                                           const char *name,
                                           const char *object_path,
                                           const char *interface_name,
                                           void *cancellable,
                                           void **error)
{
    (void)bus_type;
    (void)flags;
    (void)info;
    (void)name;
    (void)object_path;
    (void)interface_name;
    (void)cancellable;
    set_unavailable_error(error, "D-Bus unavailable in headless container");
    return NULL;
}

EXPORT const char *g_desktop_app_info_get_filename(void *info)
{
    (void)info;
    return NULL;
}

EXPORT char *g_desktop_app_info_get_string(void *info, const char *key)
{
    (void)info;
    (void)key;
    return NULL;
}

EXPORT int g_desktop_app_info_has_key(void *info, const char *key)
{
    (void)info;
    (void)key;
    return 0;
}

EXPORT void *g_desktop_app_info_new_from_filename(const char *filename)
{
    (void)filename;
    return NULL;
}

EXPORT const char *g_file_info_get_content_type(void *info)
{
    (void)info;
    return NULL;
}

EXPORT void *g_file_new_for_path(const char *path)
{
    (void)path;
    return NULL;
}

EXPORT void *g_file_new_for_uri(const char *uri)
{
    (void)uri;
    return NULL;
}

EXPORT void *g_file_query_info(void *file,
                               const char *attributes,
                               unsigned int flags,
                               void *cancellable,
                               void **error)
{
    (void)file;
    (void)attributes;
    (void)flags;
    (void)cancellable;
    set_unavailable_error(error, "Desktop file info unavailable in headless container");
    return NULL;
}
