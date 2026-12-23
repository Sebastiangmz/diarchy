// A Mac window on the Host: an ordinary window that shows the pictures the Mac sends, and gives the Mac the pointer, the
// keys and the scrolling that reach it. Spec sections 6 and 7.5.
#include "engine.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <drm_fourcc.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/hwcontext.h>
#include <linux/input-event-codes.h>
#include <xkbcommon/xkbcommon.h>

#include "cursor-shape-v1.h"
#include "fractional-scale-v1.h"
#include "viewporter.h"
#include "xdg-decoration-unstable-v1.h"
#include "xdg-shell.h"

enum {
    MAX_CURSOR = 512,
    // RGB surfaces besides the converter's own: the picture on the screen, the one the compositor is about to give back and
    // the one being converted.
    SPARE_SURFACES = 3,
    TAG_TRIES = 50,
    TAG_RETRY_MS = 20,
    CAPS_MASK = 2,
    NUM_MASK = 16,
    // While a key is down the Mac has to hear from here, or it takes the network for stopped and ends the repeating.
    KEY_PING_MS = 300,
    // The compositor gives no frame callback for a window that nobody sees.
    UNSEEN_US = 500 * 1000,
    // As many as the Mac has on the way.
    PICTURES_ON_THE_WAY = 2,
};

static const uint16_t modifier_keys[] = {KEY_LEFTSHIFT, KEY_RIGHTSHIFT, KEY_LEFTCTRL,  KEY_RIGHTCTRL,
                                         KEY_LEFTALT,   KEY_RIGHTALT,   KEY_LEFTMETA, KEY_RIGHTMETA};

// A converted picture's surface as the compositor knows it.
struct picture {
    struct picture *next;
    struct wl_buffer *buffer;
    AVFrame *frame; // holds the surface while the compositor reads it, so that the converter does not write into it
    uintptr_t surface;
};

struct viewer {
    uint32_t stream;
    // The Mac window: points, and pixels per point.
    int width, height, scale;
    char title[512];
    bool terminal;

    struct wl_surface *surface, *video; // black, and the picture on top of it
    struct wl_subsurface *subsurface;
    struct xdg_surface *shell_surface;
    struct xdg_toplevel *toplevel;
    struct zxdg_toplevel_decoration_v1 *decoration;
    struct wp_viewport *viewport, *video_viewport;
    struct wp_fractional_scale_v1 *fraction;
    struct wl_callback *frame, *sync;
    int64_t frame_asked_us;
    // Acknowledgements that wait until the compositor shows a picture again.
    uint8_t unseen[PICTURES_ON_THE_WAY][4];
    int unseen_count;
    struct timer tag_retry;
    int tag_tries;
    bool configured, mapped, tagged;

    // Logical pixels, except `view_*`: what `Z` said, in pixels.
    int offered_width, offered_height, window_width, window_height;
    int scale120, view_width, view_height;
    struct {
        int x, y, width, height;
    } shown; // where the picture is inside the window
    int picture_width, picture_height;

    AVCodecContext *decoder;
    AVPacket *packet;
    AVFrame *decoded, *next; // `next` waits for the compositor
    bool broken, asked_key, unsupported;
    AVFilterGraph *graph; // to RGB, for the surfaces and size of `source_pool`
    AVFilterContext *graph_in, *graph_out;
    AVBufferRef *source_pool;
    int source_width_pixels, source_height_pixels;
    AVFrame *converted;
    AVBufferRef *pool; // of the surfaces in `pictures`
    struct picture *pictures;

    uint8_t cursor_kind; // as `U` says
    struct wl_surface *cursor;
    struct wp_viewport *cursor_viewport;
    struct wl_buffer *cursor_buffer;
    int hotspot_x, hotspot_y;
    int locks; // as `N` said last
};

// The seat of the Host has one pointer and one keyboard, for all viewers.
static struct {
    struct wl_pointer *pointer;
    struct wl_keyboard *keyboard;
    struct wp_cursor_shape_device_v1 *shape;

    struct viewer *pointed;
    uint32_t enter_serial;
    double x, y; // in the window
    bool moved, told, over; // `told`: the Mac believes the pointer is in its window
    uint32_t buttons;       // those the Mac believes are down, from BTN_MOUSE
    struct {
        double dx, dy;
        int steps_x, steps_y;
        uint8_t source;
        bool stopped;
    } wheel;

    struct viewer *keyed;
    bool down[KEY_CNT]; // keys the Mac believes are down
    uint32_t wanted;    // the modifiers that the compositor says are down
    uint32_t implied[LENGTH(modifier_keys)];
} seat;

static void send_u16_flag(uint8_t type, uint32_t stream, uint16_t value, bool flag) {
    uint8_t payload[3];
    put_u16(payload, value);
    payload[2] = flag;
    wire_send(type, stream, payload, sizeof payload, NULL, 0);
}

static void send_byte(uint8_t type, uint32_t stream, uint8_t value) { wire_send(type, stream, &value, 1, NULL, 0); }

static struct wl_buffer *shm_buffer(const void *pixels, int width, int height, uint32_t format) {
    size_t size = (size_t)width * height * 4;
    int fd = memfd_create("pixels", MFD_CLOEXEC);
    struct wl_buffer *buffer = NULL;
    if (fd >= 0 && write(fd, pixels, size) == (ssize_t)size) {
        struct wl_shm_pool *pool = wl_shm_create_pool(wayland.shm, fd, size);
        buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, format);
        wl_shm_pool_destroy(pool);
    }
    if (fd >= 0) close(fd);
    return buffer;
}

// ---------------------------------------------------------------- cursor and pointer

static void apply_cursor(struct viewer *v) {
    if (seat.pointed != v) return;
    bool inside = seat.over || seat.buttons;
    if (inside && v->cursor_kind == 0) wl_pointer_set_cursor(seat.pointer, seat.enter_serial, NULL, 0, 0);
    else if (inside && v->cursor_kind == 2)
        wl_pointer_set_cursor(seat.pointer, seat.enter_serial, v->cursor, v->hotspot_x, v->hotspot_y);
    else wp_cursor_shape_device_v1_set_shape(seat.shape, seat.enter_serial, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
}

static void set_cursor(struct viewer *v, const uint8_t *data, uint32_t size) {
    if (!size || data[0] > 2) return;
    if (data[0] == 2) {
        if (size < 10) return;
        int width = get_u16(data + 5), height = get_u16(data + 7), scale = data[9];
        if (!width || width > MAX_CURSOR || !height || height > MAX_CURSOR || !scale || size - 10 != (size_t)width * height * 4)
            return;
        struct wl_buffer *buffer = shm_buffer(data + 10, width, height, WL_SHM_FORMAT_ARGB8888);
        if (!buffer) return;
        if (!v->cursor) {
            v->cursor = wl_compositor_create_surface(wayland.compositor);
            v->cursor_viewport = wp_viewporter_get_viewport(wayland.viewporter, v->cursor);
        }
        v->hotspot_x = (int16_t)get_u16(data + 1) / scale;
        v->hotspot_y = (int16_t)get_u16(data + 3) / scale;
        wp_viewport_set_destination(v->cursor_viewport, FFMAX(1, width / scale), FFMAX(1, height / scale));
        wl_surface_attach(v->cursor, buffer, 0, 0);
        wl_surface_damage_buffer(v->cursor, 0, 0, width, height);
        wl_surface_commit(v->cursor);
        if (v->cursor_buffer) wl_buffer_destroy(v->cursor_buffer);
        v->cursor_buffer = buffer;
    }
    v->cursor_kind = data[0];
    apply_cursor(v);
}

// The Mac window's size in its points, for positions. `V` has the picture's pixels only, which are fewer than the window's
// when it did not fit our `Z`: a picture that fills the view in one direction and has the window's shape is that window.
static void source_size(const struct viewer *v, double *width, double *height) {
    bool filled = v->picture_width >= v->view_width - 2 || v->picture_height >= v->view_height - 2;
    bool same_shape = llabs((long long)v->picture_width * v->height - (long long)v->picture_height * v->width) <=
                      2LL * FFMAX(v->width, v->height);
    *width = filled && same_shape ? v->width : (double)v->picture_width / v->scale;
    *height = filled && same_shape ? v->height : (double)v->picture_height / v->scale;
}

static void flush_motion(void) {
    struct viewer *v = seat.pointed;
    if (!v || !seat.moved) return;
    seat.moved = false;
    bool over = v->mapped && seat.x >= v->shown.x && seat.x < v->shown.x + v->shown.width && seat.y >= v->shown.y &&
                seat.y < v->shown.y + v->shown.height;
    // A drag keeps the pointer: outside the picture it stays at its edge.
    if (v->mapped && (over || seat.buttons)) {
        double width, height;
        source_size(v, &width, &height);
        double x = fmin(fmax((seat.x - v->shown.x) * width / v->shown.width, 0), width - 1.0 / 256);
        double y = fmin(fmax((seat.y - v->shown.y) * height / v->shown.height, 0), height - 1.0 / 256);
        uint8_t payload[8];
        put_u32(payload, (int32_t)lround(x * 256));
        put_u32(payload + 4, (int32_t)lround(y * 256));
        wire_send('M', v->stream, payload, sizeof payload, NULL, 0);
        seat.told = true;
    } else if (seat.told) {
        wire_send('L', v->stream, NULL, 0, NULL, 0);
        seat.told = false;
    }
    if (over != seat.over) {
        seat.over = over;
        apply_cursor(v);
    }
}

static void pointer_gone(void) {
    if (seat.pointed && seat.told) wire_send('L', seat.pointed->stream, NULL, 0, NULL, 0);
    seat.pointed = NULL;
    seat.told = seat.over = seat.moved = false;
    seat.buttons = 0;
    memset(&seat.wheel, 0, sizeof seat.wheel);
}

static void move_to(wl_fixed_t x, wl_fixed_t y) {
    seat.x = wl_fixed_to_double(x);
    seat.y = wl_fixed_to_double(y);
    seat.moved = true;
}

static void pointer_enter(void *data, struct wl_pointer *pointer, uint32_t serial, struct wl_surface *surface, wl_fixed_t x,
                          wl_fixed_t y) {
    (void)data, (void)pointer;
    pointer_gone();
    // NULL when the window went while the event was on the way. Only the windows of viewers take pointer input.
    seat.pointed = surface ? wl_surface_get_user_data(surface) : NULL;
    seat.enter_serial = serial;
    move_to(x, y);
    if (seat.pointed) apply_cursor(seat.pointed);
}

static void pointer_leave(void *data, struct wl_pointer *pointer, uint32_t serial, struct wl_surface *surface) {
    (void)data, (void)pointer, (void)serial, (void)surface;
    pointer_gone();
}

static void pointer_motion(void *data, struct wl_pointer *pointer, uint32_t time, wl_fixed_t x, wl_fixed_t y) {
    (void)data, (void)pointer, (void)time;
    move_to(x, y);
}

static void pointer_button(void *data, struct wl_pointer *pointer, uint32_t serial, uint32_t time, uint32_t button,
                           uint32_t state) {
    (void)data, (void)pointer, (void)serial, (void)time;
    flush_motion();
    struct viewer *v = seat.pointed;
    uint32_t index = button - BTN_MOUSE;
    if (!v || index >= 32) return;
    bool pressed = state == WL_POINTER_BUTTON_STATE_PRESSED;
    // A press on the black around the picture is no click in the Mac window; its release is none either.
    if (pressed ? !seat.over : !(seat.buttons & 1u << index)) return;
    seat.buttons ^= 1u << index;
    send_u16_flag('B', v->stream, button, pressed);
    if (!seat.buttons && !seat.over) {
        seat.moved = true;
        flush_motion();
        apply_cursor(v);
    }
}

static void pointer_axis(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t axis, wl_fixed_t value) {
    (void)data, (void)pointer, (void)time;
    *(axis == WL_POINTER_AXIS_HORIZONTAL_SCROLL ? &seat.wheel.dx : &seat.wheel.dy) += wl_fixed_to_double(value);
}

static void pointer_axis_source(void *data, struct wl_pointer *pointer, uint32_t source) {
    (void)data, (void)pointer;
    seat.wheel.source = source == WL_POINTER_AXIS_SOURCE_FINGER || source == WL_POINTER_AXIS_SOURCE_CONTINUOUS;
}

static void pointer_axis_stop(void *data, struct wl_pointer *pointer, uint32_t time, uint32_t axis) {
    (void)data, (void)pointer, (void)time, (void)axis;
    seat.wheel.stopped = true;
}

static void pointer_axis_value120(void *data, struct wl_pointer *pointer, uint32_t axis, int32_t value) {
    (void)data, (void)pointer;
    *(axis == WL_POINTER_AXIS_HORIZONTAL_SCROLL ? &seat.wheel.steps_x : &seat.wheel.steps_y) += value;
}

static void send_wheel(double dx, double dy, int steps_x, int steps_y, uint8_t source) {
    uint8_t payload[13];
    put_u32(payload, (int32_t)lround(dx * 256));
    put_u32(payload + 4, (int32_t)lround(dy * 256));
    put_u16(payload + 8, (int16_t)steps_x);
    put_u16(payload + 10, (int16_t)steps_y);
    payload[12] = source;
    wire_send('W', seat.pointed->stream, payload, sizeof payload, NULL, 0);
}

static void pointer_frame(void *data, struct wl_pointer *pointer) {
    (void)data, (void)pointer;
    flush_motion();
    if (seat.pointed && seat.told) {
        if (seat.wheel.dx || seat.wheel.dy || seat.wheel.steps_x || seat.wheel.steps_y)
            send_wheel(seat.wheel.dx, seat.wheel.dy, seat.wheel.steps_x, seat.wheel.steps_y, seat.wheel.source);
        if (seat.wheel.stopped) send_wheel(0, 0, 0, 0, 2);
    }
    memset(&seat.wheel, 0, sizeof seat.wheel);
}

// Version 8 of the seat: no `axis_discrete` any more, and nothing newer than `axis_value120`.
static const struct wl_pointer_listener pointer_listener = {
    .enter = pointer_enter,
    .leave = pointer_leave,
    .motion = pointer_motion,
    .button = pointer_button,
    .axis = pointer_axis,
    .frame = pointer_frame,
    .axis_source = pointer_axis_source,
    .axis_stop = pointer_axis_stop,
    .axis_value120 = pointer_axis_value120,
};

// ---------------------------------------------------------------- keyboard

static void ping_while_down(void *data);
static struct timer key_ping = {.fire = ping_while_down};

static void ping_while_down(void *data) {
    (void)data;
    for (int code = 0; code < KEY_CNT; code++) {
        if (!seat.down[code]) continue;
        send_ping();
        return timer_start(&key_ping, KEY_PING_MS);
    }
}

static void send_key(uint16_t code, bool pressed) {
    if (code >= KEY_CNT || seat.down[code] == pressed) return;
    seat.down[code] = pressed;
    if (pressed && !key_ping.due_us) timer_start(&key_ping, KEY_PING_MS);
    send_u16_flag('K', seat.keyed->stream, code, pressed);
}

static uint32_t held_modifiers(void) {
    uint32_t held = 0;
    for (size_t i = 0; i < LENGTH(modifier_keys); i++)
        if (seat.down[modifier_keys[i]]) held |= seat.implied[i];
    return held;
}

// Makes the Mac's modifier keys what the compositor says. They differ when a shortcut of the Host sends a combination
// to the window (Omarchy's copy and paste), and when modifiers were already down as the window got the keyboard.
static void match_modifiers(void) {
    for (size_t i = 0; i < LENGTH(modifier_keys); i++)
        if (seat.implied[i] && !(seat.implied[i] & seat.wanted)) send_key(modifier_keys[i], false);
    for (size_t i = 0; i < LENGTH(modifier_keys); i++) {
        uint32_t mask = seat.implied[i];
        if (mask && !(mask & ~seat.wanted) && (mask & ~held_modifiers())) send_key(modifier_keys[i], true);
    }
}

static void keyboard_keymap(void *data, struct wl_keyboard *keyboard, uint32_t format, int32_t fd, uint32_t size) {
    (void)data, (void)keyboard;
    char *text = format == WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 ? mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0) : MAP_FAILED;
    close(fd);
    if (text == MAP_FAILED) return;
    struct xkb_context *context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    struct xkb_keymap *keymap =
        context ? xkb_keymap_new_from_string(context, text, XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS) : NULL;
    // What each modifier key does in this layout: the right Alt key is AltGr in one and Alt in another.
    for (size_t i = 0; keymap && i < LENGTH(modifier_keys); i++) {
        struct xkb_state *state = xkb_state_new(keymap);
        if (!state) die("out of memory");
        xkb_state_update_key(state, modifier_keys[i] + 8, XKB_KEY_DOWN);
        seat.implied[i] = xkb_state_serialize_mods(state, XKB_STATE_MODS_DEPRESSED);
        xkb_state_unref(state);
    }
    xkb_keymap_unref(keymap);
    xkb_context_unref(context);
    munmap(text, size);
}

static void keyboard_gone(void) {
    seat.keyed = NULL;
    memset(seat.down, 0, sizeof seat.down);
    seat.wanted = 0;
}

static void keyboard_enter(void *data, struct wl_keyboard *keyboard, uint32_t serial, struct wl_surface *surface,
                           struct wl_array *keys) {
    (void)data, (void)keyboard, (void)serial, (void)keys;
    keyboard_gone();
    seat.keyed = surface ? wl_surface_get_user_data(surface) : NULL;
    if (!seat.keyed) return;
    send_byte('F', seat.keyed->stream, 1);
    seat.keyed->locks = -1;
}

static void keyboard_leave(void *data, struct wl_keyboard *keyboard, uint32_t serial, struct wl_surface *surface) {
    (void)data, (void)keyboard, (void)serial, (void)surface;
    // The Mac releases every key when its window loses the keyboard.
    if (seat.keyed) send_byte('F', seat.keyed->stream, 0);
    keyboard_gone();
}

static void keyboard_key(void *data, struct wl_keyboard *keyboard, uint32_t serial, uint32_t time, uint32_t key, uint32_t state) {
    (void)data, (void)keyboard, (void)serial, (void)time;
    if (!seat.keyed) return;
    bool pressed = state == WL_KEYBOARD_KEY_STATE_PRESSED, modifier = false;
    for (size_t i = 0; i < LENGTH(modifier_keys); i++) modifier |= modifier_keys[i] == key;
    if (pressed && !modifier) match_modifiers();
    send_key(key, pressed);
}

static void keyboard_modifiers(void *data, struct wl_keyboard *keyboard, uint32_t serial, uint32_t depressed, uint32_t latched,
                               uint32_t locked, uint32_t group) {
    (void)data, (void)keyboard, (void)serial, (void)latched, (void)group;
    if (!seat.keyed) return;
    int locks = (locked & CAPS_MASK ? 1 : 0) | (locked & NUM_MASK ? 2 : 0);
    if (locks != seat.keyed->locks) {
        seat.keyed->locks = locks;
        send_byte('N', seat.keyed->stream, locks);
    }
    seat.wanted = depressed;
    match_modifiers();
}

// The Mac repeats a key that stays down.
static void keyboard_repeat(void *data, struct wl_keyboard *keyboard, int32_t rate, int32_t delay) {
    (void)data, (void)keyboard, (void)rate, (void)delay;
}

static const struct wl_keyboard_listener keyboard_listener = {
    keyboard_keymap, keyboard_enter, keyboard_leave, keyboard_key, keyboard_modifiers, keyboard_repeat,
};

// Before the first window: the pointer and keyboard objects must exist when it gets the focus.
static void seat_setup(void) {
    if (seat.pointer) return;
    seat.pointer = wl_seat_get_pointer(wayland.seat);
    wl_pointer_add_listener(seat.pointer, &pointer_listener, NULL);
    seat.shape = wp_cursor_shape_manager_v1_get_pointer(wayland.cursor_shape, seat.pointer);
    seat.keyboard = wl_seat_get_keyboard(wayland.seat);
    wl_keyboard_add_listener(seat.keyboard, &keyboard_listener, NULL);
}

// ---------------------------------------------------------------- the window

static void show_title(struct viewer *v) {
    // Until the tag is set, Hyprland finds the window by the name it was born with.
    if (!v->terminal || v->tagged) xdg_toplevel_set_title(v->toplevel, v->title);
}

// Omarchy's copy and paste send Control+Shift combinations to windows with the tag `terminal`.
static void tag_terminal(void *data) {
    struct viewer *v = data;
    char selector[64], request[320], reply[128];
    snprintf(selector, sizeof selector, "initialtitle:^diarchy-mac-window-%d-%u$", getpid(), v->stream);
    snprintf(request, sizeof request,
             "eval if not hl.get_window(\"%1$s\") then error(\"not mapped\") end "
             "hl.dispatch(hl.dsp.window.tag({ tag = \"+terminal\", window = \"%1$s\" }))",
             selector);
    bool done = hypr_request(request, reply, sizeof reply) && !strcmp(reply, "ok");
    if (!done && strstr(reply, "only supported with the lua")) {
        snprintf(request, sizeof request, "dispatch tagwindow +terminal %s", selector);
        done = hypr_request(request, reply, sizeof reply) && !strcmp(reply, "ok");
    }
    // The compositor can map the window a little after the commit.
    if (!done && ++v->tag_tries < TAG_TRIES) return timer_start(&v->tag_retry, TAG_RETRY_MS);
    if (!done) note("cannot tag a window as a terminal");
    v->tagged = true;
    show_title(v);
}

static void sync_done(void *data, struct wl_callback *callback, uint32_t time) {
    (void)time;
    struct viewer *v = data;
    wl_callback_destroy(callback);
    v->sync = NULL;
    tag_terminal(v);
}
static const struct wl_callback_listener sync_listener = {sync_done};

static void picture_released(void *data, struct wl_buffer *buffer) {
    (void)buffer;
    av_frame_unref(((struct picture *)data)->frame);
}
static const struct wl_buffer_listener picture_listener = {picture_released};

static void free_pictures(struct picture *list) {
    while (list) {
        struct picture *gone = list;
        list = gone->next;
        wl_buffer_destroy(gone->buffer);
        av_frame_free(&gone->frame);
        free(gone);
    }
}

static struct picture *picture_of(struct viewer *v, AVFrame *frame) {
    uintptr_t surface = (uintptr_t)frame->data[3];
    for (struct picture *p = v->pictures; p; p = p->next)
        if (p->surface == surface) return p;
    struct wl_buffer *buffer = gpu_wl_buffer(frame, DRM_FORMAT_XRGB8888);
    if (!buffer) return NULL;
    struct picture *p = calloc(1, sizeof *p);
    if (!p || !(p->frame = av_frame_alloc())) die("out of memory");
    p->buffer = buffer;
    p->surface = surface;
    p->next = v->pictures;
    v->pictures = p;
    wl_buffer_add_listener(buffer, &picture_listener, p);
    return p;
}

// Fits the picture into the window, proportions kept, and applies both surfaces.
static void layout(struct viewer *v) {
    double fit = fmin((double)v->window_width / v->picture_width, (double)v->window_height / v->picture_height);
    v->shown.width = FFMAX(1, (int)lround(v->picture_width * fit));
    v->shown.height = FFMAX(1, (int)lround(v->picture_height * fit));
    v->shown.x = (v->window_width - v->shown.width) / 2;
    v->shown.y = (v->window_height - v->shown.height) / 2;
    wp_viewport_set_destination(v->viewport, v->window_width, v->window_height);
    wl_subsurface_set_position(v->subsurface, v->shown.x, v->shown.y);
    wp_viewport_set_destination(v->video_viewport, v->shown.width, v->shown.height);
    wl_surface_commit(v->video);
    wl_surface_commit(v->surface);
}

static void present(struct viewer *v);

// Hyprland 0.57.2 samples a NV12 buffer as if it were RGB and shows its brightness as red. So the GPU turns each picture
// that is shown into RGB first, with the Mac's matrix: BT.709, limited range.
static bool build_converter(struct viewer *v, AVFrame *picture) {
    avfilter_graph_free(&v->graph);
    av_buffer_unref(&v->source_pool);
    AVBufferSrcParameters *parameters = av_buffersrc_parameters_alloc();
    if (!(v->graph = avfilter_graph_alloc()) || !parameters || !(v->source_pool = av_buffer_ref(picture->hw_frames_ctx)))
        die("out of memory");
    v->graph_in = avfilter_graph_alloc_filter(v->graph, avfilter_get_by_name("buffer"), "decoder");
    AVFilterContext *convert = avfilter_graph_alloc_filter(v->graph, avfilter_get_by_name("scale_vaapi"), "convert");
    if (!v->graph_in || !convert) return av_free(parameters), false;
    parameters->format = AV_PIX_FMT_VAAPI;
    parameters->width = v->source_width_pixels = picture->width;
    parameters->height = v->source_height_pixels = picture->height;
    parameters->time_base = (AVRational){1, 1000000};
    parameters->hw_frames_ctx = v->source_pool;
    parameters->color_space = AVCOL_SPC_BT709;
    parameters->color_range = AVCOL_RANGE_MPEG;
    parameters->chroma_location = AVCHROMA_LOC_LEFT;
    int error = av_buffersrc_parameters_set(v->graph_in, parameters);
    av_free(parameters);
    convert->extra_hw_frames = SPARE_SURFACES;
    return error >= 0 && avfilter_init_str(v->graph_in, NULL) >= 0 &&
           avfilter_init_str(convert, "format=bgra:out_range=full") >= 0 &&
           avfilter_graph_create_filter(&v->graph_out, avfilter_get_by_name("buffersink"), "screen", NULL, NULL, v->graph) >= 0 &&
           avfilter_link(v->graph_in, 0, convert, 0) >= 0 && avfilter_link(convert, 0, v->graph_out, 0) >= 0 &&
           avfilter_graph_config(v->graph, NULL) >= 0;
}

// `next` as RGB in `converted`.
static bool convert(struct viewer *v) {
    AVFrame *picture = v->next;
    if ((!v->source_pool || v->source_pool->data != picture->hw_frames_ctx->data || picture->width != v->source_width_pixels ||
         picture->height != v->source_height_pixels) &&
        !build_converter(v, picture)) {
        av_buffer_unref(&v->source_pool); // no half-built graph is used: the next try builds again
        return false;
    }
    picture->colorspace = AVCOL_SPC_BT709;
    picture->color_primaries = AVCOL_PRI_BT709;
    picture->color_trc = AVCOL_TRC_BT709;
    picture->color_range = AVCOL_RANGE_MPEG;
    picture->chroma_location = AVCHROMA_LOC_LEFT;
    return av_buffersrc_add_frame(v->graph_in, picture) >= 0 && av_buffersink_get_frame(v->graph_out, v->converted) >= 0;
}

static void frame_done(void *data, struct wl_callback *callback, uint32_t time) {
    (void)time;
    struct viewer *v = data;
    wl_callback_destroy(callback);
    v->frame = NULL;
    for (int i = 0; i < v->unseen_count; i++) wire_send('A', v->stream, v->unseen[i], sizeof v->unseen[i], NULL, 0);
    v->unseen_count = 0;
    present(v);
}
static const struct wl_callback_listener frame_listener = {frame_done};

// Shows the newest decoded picture, once the compositor has used the one before.
static void present(struct viewer *v) {
    if (!v->configured || v->frame || !v->next->buf[0]) return;
    if (!convert(v)) return stream_end(v->stream, "The host's graphics card cannot show this window");
    // A new size brings new surfaces. The old buffers go once the new one is in their place.
    struct picture *old = NULL;
    if (!v->pool || v->pool->data != v->converted->hw_frames_ctx->data) {
        old = v->pictures;
        v->pictures = NULL;
        av_buffer_unref(&v->pool);
        if (!(v->pool = av_buffer_ref(v->converted->hw_frames_ctx))) die("out of memory");
    }
    struct picture *p = picture_of(v, v->converted);
    if (!p) {
        av_frame_unref(v->converted);
        free_pictures(old);
        return stream_end(v->stream, "The host's graphics card cannot show this window");
    }
    av_frame_unref(p->frame);
    av_frame_move_ref(p->frame, v->converted);
    v->picture_width = p->frame->width;
    v->picture_height = p->frame->height;
    if (!v->mapped) {
        static struct wl_buffer *black;
        static const uint8_t pixel[4];
        if (!black && !(black = shm_buffer(pixel, 1, 1, WL_SHM_FORMAT_XRGB8888))) die("cannot make a buffer");
        wl_surface_attach(v->surface, black, 0, 0);
    }
    wl_surface_attach(v->video, p->buffer, 0, 0);
    wl_surface_damage_buffer(v->video, 0, 0, INT32_MAX, INT32_MAX);
    v->frame = wl_surface_frame(v->video);
    v->frame_asked_us = now_us();
    wl_callback_add_listener(v->frame, &frame_listener, v);
    layout(v);
    free_pictures(old);
    if (!v->mapped && v->terminal) {
        v->sync = wl_display_sync(wayland.display);
        wl_callback_add_listener(v->sync, &sync_listener, v);
    }
    v->mapped = true;
}

static void report_view_size(struct viewer *v) {
    int width = FFMIN((v->window_width * v->scale120 + 60) / 120, UINT16_MAX);
    int height = FFMIN((v->window_height * v->scale120 + 60) / 120, UINT16_MAX);
    if (width == v->view_width && height == v->view_height) return;
    v->view_width = width;
    v->view_height = height;
    uint8_t payload[4];
    put_u16(payload, width);
    put_u16(payload + 2, height);
    wire_send('Z', v->stream, payload, sizeof payload, NULL, 0);
}

static void preferred_scale(void *data, struct wp_fractional_scale_v1 *fraction, uint32_t scale120) {
    (void)fraction;
    struct viewer *v = data;
    v->scale120 = scale120;
    if (v->configured) report_view_size(v);
}
static const struct wp_fractional_scale_v1_listener fraction_listener = {preferred_scale};

static void surface_configure(void *data, struct xdg_surface *shell_surface, uint32_t serial) {
    struct viewer *v = data;
    xdg_surface_ack_configure(shell_surface, serial);
    // Zero leaves the size to the window: the Mac window's, then whatever it had.
    v->window_width = v->offered_width > 0 ? v->offered_width : v->configured ? v->window_width : v->width;
    v->window_height = v->offered_height > 0 ? v->offered_height : v->configured ? v->window_height : v->height;
    v->configured = true;
    report_view_size(v);
    if (v->mapped) layout(v);
    present(v);
}
static const struct xdg_surface_listener shell_surface_listener = {surface_configure};

static void toplevel_configure(void *data, struct xdg_toplevel *toplevel, int32_t width, int32_t height,
                               struct wl_array *states) {
    (void)toplevel, (void)states;
    ((struct viewer *)data)->offered_width = width;
    ((struct viewer *)data)->offered_height = height;
}
// Closing on the Host ends the stream; the Mac window stays as it is.
static void toplevel_close(void *data, struct xdg_toplevel *toplevel) {
    (void)toplevel;
    stream_end(((struct viewer *)data)->stream, "closed");
}
static void toplevel_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d, (void)t, (void)w, (void)h; }
static void toplevel_capabilities(void *d, struct xdg_toplevel *t, struct wl_array *a) { (void)d, (void)t, (void)a; }
static const struct xdg_toplevel_listener window_listener = {
    toplevel_configure, toplevel_close, toplevel_bounds, toplevel_capabilities,
};

static void create_window(struct viewer *v) {
    v->surface = wl_compositor_create_surface(wayland.compositor);
    wl_surface_set_user_data(v->surface, v);
    v->video = wl_compositor_create_surface(wayland.compositor);
    v->subsurface = wl_subcompositor_get_subsurface(wayland.subcompositor, v->video, v->surface);
    // All input goes to the window, whose coordinates cover the black around the picture too.
    struct wl_region *nothing = wl_compositor_create_region(wayland.compositor);
    wl_surface_set_input_region(v->video, nothing);
    wl_region_destroy(nothing);
    v->viewport = wp_viewporter_get_viewport(wayland.viewporter, v->surface);
    v->video_viewport = wp_viewporter_get_viewport(wayland.viewporter, v->video);
    v->fraction = wp_fractional_scale_manager_v1_get_fractional_scale(wayland.fractional_scale, v->surface);
    wp_fractional_scale_v1_add_listener(v->fraction, &fraction_listener, v);
    v->shell_surface = xdg_wm_base_get_xdg_surface(wayland.shell, v->surface);
    xdg_surface_add_listener(v->shell_surface, &shell_surface_listener, v);
    v->toplevel = xdg_surface_get_toplevel(v->shell_surface);
    xdg_toplevel_add_listener(v->toplevel, &window_listener, v);
    xdg_toplevel_set_app_id(v->toplevel, "diarchy-mac-window");
    if (v->terminal) {
        char name[64];
        snprintf(name, sizeof name, "diarchy-mac-window-%d-%u", getpid(), v->stream);
        xdg_toplevel_set_title(v->toplevel, name);
    }
    show_title(v);
    v->decoration = zxdg_decoration_manager_v1_get_toplevel_decoration(wayland.decoration, v->toplevel);
    zxdg_toplevel_decoration_v1_set_mode(v->decoration, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    // Without a buffer: the compositor answers with the size, and the window appears with the first picture.
    wl_surface_commit(v->surface);
}

// ---------------------------------------------------------------- the stream

static enum AVPixelFormat choose_format(AVCodecContext *decoder, const enum AVPixelFormat *offered) {
    while (*offered != AV_PIX_FMT_NONE && *offered != AV_PIX_FMT_VAAPI) offered++;
    if (*offered == AV_PIX_FMT_NONE) ((struct viewer *)decoder->opaque)->unsupported = true;
    return *offered;
}

// Nothing is shown until the next key frame.
static void ask_for_key(struct viewer *v) {
    v->broken = v->asked_key = true;
    wire_send('I', v->stream, NULL, 0, NULL, 0);
}

static void decode(struct viewer *v, const uint8_t *data, uint32_t size) {
    if (av_new_packet(v->packet, size) < 0) die("out of memory");
    memcpy(v->packet->data, data, size);
    int error = avcodec_send_packet(v->decoder, v->packet);
    av_packet_unref(v->packet);
    while (error >= 0 && (error = avcodec_receive_frame(v->decoder, v->decoded)) >= 0) {
        if (v->decoded->flags & AV_FRAME_FLAG_CORRUPT || v->decoded->decode_error_flags) error = AVERROR_INVALIDDATA;
        else if (((AVHWFramesContext *)v->decoded->hw_frames_ctx->data)->sw_format != AV_PIX_FMT_NV12) v->unsupported = true;
        else {
            av_frame_unref(v->next);
            av_frame_move_ref(v->next, v->decoded);
        }
        av_frame_unref(v->decoded);
    }
    if (v->unsupported) return stream_end(v->stream, "The host's graphics card cannot decode this window");
    if (error != AVERROR(EAGAIN)) {
        note("decoding failed: %s", av_err2str(error));
        avcodec_flush_buffers(v->decoder);
        ask_for_key(v);
    }
}

static void video(struct viewer *v, const uint8_t *data, uint32_t size) {
    if (size < 17) return;
    // Every picture is acknowledged, also those that are dropped or broken: the Mac waits for it. While nobody sees the
    // window the acknowledgement waits, so that the Mac stops sending.
    if (v->frame && now_us() - v->frame_asked_us > UNSEEN_US && v->unseen_count < PICTURES_ON_THE_WAY)
        memcpy(v->unseen[v->unseen_count++], data, sizeof v->unseen[0]);
    else
        wire_send('A', v->stream, data, 4, NULL, 0);
    bool key = data[16] & 1;
    if (v->broken && !key) {
        if (!v->asked_key) ask_for_key(v);
        return;
    }
    if (key) v->broken = v->asked_key = false;
    decode(v, data + 17, size - 17);
    present(v);
}

static void viewer_message(void *self, const struct message *message) {
    struct viewer *v = self;
    switch (message->type) {
    case 'V': video(v, message->data, message->size); break;
    case 'U': set_cursor(v, message->data, message->size); break;
    case 'T': {
        size_t length = FFMIN(message->size, sizeof v->title - 1);
        while (length && length < message->size && (message->data[length] & 0xC0) == 0x80) length--;
        memcpy(v->title, message->data, length);
        v->title[length] = 0;
        show_title(v);
        break;
    }
    case 'G': {
        // The Mac window has a new size: its points, which its pictures alone do not tell.
        int width, height, scale;
        if (json_int(message, "width", &width) && json_int(message, "height", &height) && json_int(message, "scale", &scale) &&
            width > 0 && height > 0 && scale > 0)
            v->width = width, v->height = height, v->scale = scale;
        break;
    }
    }
}

static void viewer_destroy(void *self) {
    struct viewer *v = self;
    if (seat.pointed == v) {
        seat.told = false; // nothing is sent about a stream that is over
        pointer_gone();
    }
    if (seat.keyed == v) keyboard_gone();
    timer_stop(&v->tag_retry);
    if (v->frame) wl_callback_destroy(v->frame);
    if (v->sync) wl_callback_destroy(v->sync);
    if (v->cursor) {
        wp_viewport_destroy(v->cursor_viewport);
        wl_surface_destroy(v->cursor);
        if (v->cursor_buffer) wl_buffer_destroy(v->cursor_buffer);
    }
    zxdg_toplevel_decoration_v1_destroy(v->decoration);
    xdg_toplevel_destroy(v->toplevel);
    xdg_surface_destroy(v->shell_surface);
    wp_fractional_scale_v1_destroy(v->fraction);
    wp_viewport_destroy(v->video_viewport);
    wp_viewport_destroy(v->viewport);
    wl_subsurface_destroy(v->subsurface);
    wl_surface_destroy(v->video);
    wl_surface_destroy(v->surface);
    free_pictures(v->pictures);
    av_buffer_unref(&v->pool);
    avfilter_graph_free(&v->graph);
    av_buffer_unref(&v->source_pool);
    av_frame_free(&v->converted);
    avcodec_free_context(&v->decoder);
    av_frame_free(&v->decoded);
    av_frame_free(&v->next);
    av_packet_free(&v->packet);
    free(v);
}

const struct stream_kind viewer_kind = {viewer_message, viewer_destroy};

static AVCodecContext *open_decoder(struct viewer *v, AVBufferRef *device) {
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_HEVC);
    AVCodecContext *decoder = codec ? avcodec_alloc_context3(codec) : NULL;
    if (!decoder) return NULL;
    if (!(decoder->hw_device_ctx = av_buffer_ref(device))) die("out of memory");
    decoder->opaque = v;
    decoder->get_format = choose_format;
    decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
    decoder->thread_count = 1;
    decoder->extra_hw_frames = 2; // the picture that waits, and one to spare
    decoder->err_recognition = AV_EF_EXPLODE;
    if (avcodec_open2(decoder, codec, NULL) < 0) avcodec_free_context(&decoder);
    return decoder;
}

void *viewer_open(uint32_t stream, const struct message *message, const char **reason) {
    int width, height, scale;
    bool terminal = false;
    if (!json_int(message, "width", &width) || !json_int(message, "height", &height) || !json_int(message, "scale", &scale) ||
        width <= 0 || height <= 0 || scale <= 0)
        return *reason = "usage", NULL;
    AVBufferRef *device = gpu_device();
    if (!device) return *reason = gpu_problem(), NULL;
    struct viewer *v = calloc(1, sizeof *v);
    if (!v || !(v->packet = av_packet_alloc()) || !(v->decoded = av_frame_alloc()) || !(v->next = av_frame_alloc()) ||
        !(v->converted = av_frame_alloc()))
        die("out of memory");
    if (!(v->decoder = open_decoder(v, device))) {
        av_packet_free(&v->packet);
        av_frame_free(&v->decoded);
        av_frame_free(&v->next);
        av_frame_free(&v->converted);
        free(v);
        return *reason = "The host's graphics card cannot decode this window", NULL;
    }
    v->stream = stream;
    v->width = width;
    v->height = height;
    v->scale = scale;
    json_string(message, "title", v->title, sizeof v->title);
    json_bool(message, "terminal", &terminal);
    v->terminal = terminal;
    v->broken = true; // the first picture has to be a key frame
    v->cursor_kind = 1;
    v->scale120 = 120;
    v->tag_retry = (struct timer){.fire = tag_terminal, .data = v};
    seat_setup();
    create_window(v);
    return v;
}
