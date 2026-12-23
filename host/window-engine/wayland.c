#include "engine.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "cursor-shape-v1.h"
#include "ext-foreign-toplevel-list-v1.h"
#include "ext-image-capture-source-v1.h"
#include "ext-image-copy-capture-v1.h"
#include "fractional-scale-v1.h"
#include "linux-dmabuf-v1.h"
#include "viewporter.h"
#include "virtual-keyboard-unstable-v1.h"
#include "wlr-virtual-pointer-unstable-v1.h"
#include "xdg-decoration-unstable-v1.h"
#include "xdg-shell.h"

struct globals wayland;

struct toplevel {
    struct ext_foreign_toplevel_handle_v1 *handle;
    char id[64];
    char *title, *announced; // `title` is what arrived, `announced` what the last `done` made of it
    struct toplevel *next;
};
static struct toplevel *toplevels;

static void output_name(void *data, struct wl_output *proxy, const char *name) {
    (void)proxy;
    snprintf(((struct output *)data)->name, sizeof((struct output *)0)->name, "%s", name);
}
static void output_geometry(void *data, struct wl_output *o, int32_t x, int32_t y, int32_t w, int32_t h, int32_t s,
                            const char *a, const char *b, int32_t t) {
    (void)o, (void)w, (void)h, (void)s, (void)a, (void)b, (void)t;
    struct output *output = data;
    output->x = x, output->y = y;
}
static void output_mode(void *data, struct wl_output *o, uint32_t flags, int32_t width, int32_t height, int32_t r) {
    (void)o, (void)r;
    struct output *output = data;
    if (flags & WL_OUTPUT_MODE_CURRENT) output->width = width, output->height = height;
}
static void output_scale(void *data, struct wl_output *o, int32_t scale) {
    (void)o;
    ((struct output *)data)->scale = scale;
}
static void ignore_done(void *d, struct wl_output *o) { (void)d, (void)o; }
static void ignore_text(void *d, struct wl_output *o, const char *s) { (void)d, (void)o, (void)s; }
static const struct wl_output_listener output_listener = {
    output_geometry, output_mode, ignore_done, output_scale, output_name, ignore_text,
};

static void toplevel_closed(void *data, struct ext_foreign_toplevel_handle_v1 *handle) {
    for (struct toplevel **at = &toplevels; *at; at = &(*at)->next) {
        if (*at != data) continue;
        *at = (*at)->next;
        break;
    }
    ext_foreign_toplevel_handle_v1_destroy(handle);
    free(((struct toplevel *)data)->title);
    free(((struct toplevel *)data)->announced);
    free(data);
}
static void toplevel_id(void *data, struct ext_foreign_toplevel_handle_v1 *handle, const char *id) {
    (void)handle;
    snprintf(((struct toplevel *)data)->id, sizeof((struct toplevel *)0)->id, "%s", id);
}
static void toplevel_title_changed(void *data, struct ext_foreign_toplevel_handle_v1 *handle, const char *title) {
    (void)handle;
    struct toplevel *toplevel = data;
    free(toplevel->title);
    if (!(toplevel->title = strdup(title))) die("out of memory");
}
static void toplevel_done(void *data, struct ext_foreign_toplevel_handle_v1 *handle) {
    (void)handle;
    struct toplevel *toplevel = data;
    if (!toplevel->title || (toplevel->announced && !strcmp(toplevel->title, toplevel->announced))) return;
    free(toplevel->announced);
    if (!(toplevel->announced = strdup(toplevel->title))) die("out of memory");
    captures_titled(toplevel->id);
}
static void ignore_app_id(void *d, struct ext_foreign_toplevel_handle_v1 *h, const char *s) { (void)d, (void)h, (void)s; }
static const struct ext_foreign_toplevel_handle_v1_listener toplevel_listener = {
    toplevel_closed, toplevel_done, toplevel_title_changed, ignore_app_id, toplevel_id,
};
static void list_toplevel(void *data, struct ext_foreign_toplevel_list_v1 *list, struct ext_foreign_toplevel_handle_v1 *handle) {
    (void)data, (void)list;
    struct toplevel *new = calloc(1, sizeof *new);
    if (!new) die("out of memory");
    new->handle = handle;
    new->next = toplevels;
    toplevels = new;
    ext_foreign_toplevel_handle_v1_add_listener(handle, &toplevel_listener, new);
}
static void list_finished(void *d, struct ext_foreign_toplevel_list_v1 *l) { (void)d, (void)l; }
static const struct ext_foreign_toplevel_list_v1_listener list_listener = {list_toplevel, list_finished};

static void shell_ping(void *data, struct xdg_wm_base *shell, uint32_t serial) {
    (void)data;
    xdg_wm_base_pong(shell, serial);
}
static const struct xdg_wm_base_listener shell_listener = {shell_ping};

static struct ext_foreign_toplevel_list_v1 *list;

// Every global the engine needs, with the version it was written for.
static const struct needed {
    const struct wl_interface *interface;
    void *proxy;
    uint32_t version;
} needed[] = {
    {&wl_compositor_interface, &wayland.compositor, 5},
    {&wl_subcompositor_interface, &wayland.subcompositor, 1},
    {&wl_shm_interface, &wayland.shm, 1},
    {&wl_seat_interface, &wayland.seat, 8},
    {&xdg_wm_base_interface, &wayland.shell, 5},
    {&wp_viewporter_interface, &wayland.viewporter, 1},
    {&wp_fractional_scale_manager_v1_interface, &wayland.fractional_scale, 1},
    {&wp_cursor_shape_manager_v1_interface, &wayland.cursor_shape, 1},
    {&zxdg_decoration_manager_v1_interface, &wayland.decoration, 1},
    {&zwp_linux_dmabuf_v1_interface, &wayland.dmabuf, 3},
    {&ext_image_copy_capture_manager_v1_interface, &wayland.capture, 1},
    {&ext_foreign_toplevel_image_capture_source_manager_v1_interface, &wayland.toplevel_source, 1},
    {&ext_foreign_toplevel_list_v1_interface, &list, 1},
    {&zwp_virtual_keyboard_manager_v1_interface, &wayland.virtual_keyboard, 1},
    {&zwlr_virtual_pointer_manager_v1_interface, &wayland.virtual_pointer, 2},
};

static void global_added(void *data, struct wl_registry *registry, uint32_t id, const char *interface, uint32_t version) {
    (void)data;
    if (!strcmp(interface, wl_output_interface.name) && version >= 4) {
        struct output *new = calloc(1, sizeof *new);
        if (!new) die("out of memory");
        new->proxy = wl_registry_bind(registry, id, &wl_output_interface, 4);
        new->global = id;
        new->next = wayland.outputs;
        wayland.outputs = new;
        wl_output_add_listener(new->proxy, &output_listener, new);
    }
    for (size_t i = 0; i < LENGTH(needed); i++) {
        if (strcmp(interface, needed[i].interface->name) || version < needed[i].version || *(void **)needed[i].proxy) continue;
        *(void **)needed[i].proxy = wl_registry_bind(registry, id, needed[i].interface, needed[i].version);
        if (needed[i].proxy == &list) ext_foreign_toplevel_list_v1_add_listener(list, &list_listener, NULL);
        if (needed[i].proxy == &wayland.shell) xdg_wm_base_add_listener(wayland.shell, &shell_listener, NULL);
    }
}
static void global_removed(void *data, struct wl_registry *registry, uint32_t id) {
    (void)data, (void)registry;
    for (struct output **at = &wayland.outputs; *at; at = &(*at)->next) {
        if ((*at)->global != id) continue;
        struct output *gone = *at;
        *at = gone->next;
        wl_output_release(gone->proxy);
        free(gone);
        return;
    }
}
static const struct wl_registry_listener registry_listener = {global_added, global_removed};

void wayland_connect(void) {
    if (!(wayland.display = wl_display_connect(NULL))) die("no Wayland session");
    wl_registry_add_listener(wl_display_get_registry(wayland.display), &registry_listener, NULL);
    // The globals, then their first events: the names of the outputs and the identifiers of the windows.
    for (int i = 0; i < 3; i++) wl_display_roundtrip(wayland.display);
    for (size_t i = 0; i < LENGTH(needed); i++)
        if (!*(void **)needed[i].proxy) die("this Hyprland has no %s version %u", needed[i].interface->name, needed[i].version);
}

struct output *output_named(const char *name) {
    struct output *at = wayland.outputs;
    while (at && strcmp(at->name, name)) at = at->next;
    return at;
}

static struct toplevel *toplevel_of(const char *id) {
    struct toplevel *at = toplevels;
    while (at && strcmp(at->id, id)) at = at->next;
    return at;
}

struct ext_foreign_toplevel_handle_v1 *toplevel_with_id(const char *id) {
    struct toplevel *found = toplevel_of(id);
    return found ? found->handle : NULL;
}

const char *toplevel_title(const char *id) {
    struct toplevel *found = toplevel_of(id);
    return found ? found->announced : NULL;
}
