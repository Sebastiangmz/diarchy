// Contracts between the parts of the window engine. What travels is section 6 of
// docs/superpowers/specs/2026-12-23-windows-design.md; what each part does is section 7.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include <libavutil/buffer.h>
#include <libavutil/frame.h>
#include <wayland-client.h>

#define ENGINE_PROTOCOL 1
#define LENGTH(array) (sizeof(array) / sizeof *(array))

// ---------------------------------------------------------------- main.c
// One thread runs everything except the writing of wire.c. Nothing in it may block for long.

// One line on stderr. Never a title, a key or any other content of a window.
void note(const char *format, ...) __attribute__((format(printf, 1, 2)));
// `note`, then the engine ends as when the channel closed: keys and buttons are released, windows closed.
_Noreturn void die(const char *format, ...) __attribute__((format(printf, 1, 2)));

int64_t now_us(void);   // monotonic
uint64_t wall_us(void); // since the epoch, for messages
int64_t heard_us(void); // when bytes last came from the Mac, monotonic
void send_ping(void);   // a `P`

struct timer {
    void (*fire)(void *data);
    void *data;
    int64_t due_us; // 0: stopped
    struct timer *next;
};
void timer_start(struct timer *timer, int delay_ms); // again when it already runs
void timer_stop(struct timer *timer);                // before its memory goes away

// ---------------------------------------------------------------- wire.c

struct message {
    uint8_t type;
    uint32_t stream;
    const uint8_t *data; // valid until the handler returns
    uint32_t size;
};

// Cuts what arrived on stdin into messages and calls `handle` for each. False at the end of the input.
bool wire_read(void (*handle)(const struct message *message));
// Queues a message; a thread writes the queue to stdout in this order. The memory is copied.
void wire_send(uint8_t type, uint32_t stream, const void *head, size_t head_size, const void *body, size_t body_size);
void wire_start(void);

static inline uint16_t get_u16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static inline uint32_t get_u32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static inline uint64_t get_u64(const uint8_t *p) { return (uint64_t)get_u32(p) << 32 | get_u32(p + 4); }
static inline void put_u16(uint8_t *p, uint16_t v) { p[0] = v >> 8, p[1] = v; }
static inline void put_u32(uint8_t *p, uint32_t v) { put_u16(p, v >> 16), put_u16(p + 2, v); }
static inline void put_u64(uint8_t *p, uint64_t v) { put_u32(p, v >> 32), put_u32(p + 4, v); }

// ---------------------------------------------------------------- json.c
// The objects of the protocol are flat: strings, integers and booleans. False when the field is missing or not of that
// kind; `out` is untouched then.

bool json_string(const struct message *message, const char *name, char *out, size_t size); // cut between characters
bool json_int(const struct message *message, const char *name, int *out);
bool json_bool(const struct message *message, const char *name, bool *out);
// What Hyprland answers is deeper than the protocol: a number with a fraction, an object in an object (as a message of its
// own) and an array of two integers.
bool json_number(const struct message *message, const char *name, double *out);
bool json_pair(const struct message *message, const char *name, int *first, int *second);
// `text` as a JSON string with its quotes, cut to fit. Returns its length.
size_t json_quote(const char *text, char *out, size_t size);

// ---------------------------------------------------------------- wayland.c

struct output {
    struct wl_output *proxy;
    uint32_t global;
    char name[64];
    int x, y;          // in the Host's layout
    int width, height; // pixels
    int scale;
    struct output *next;
};

struct globals {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_subcompositor *subcompositor;
    struct wl_shm *shm;
    struct wl_seat *seat;
    struct xdg_wm_base *shell;
    struct wp_viewporter *viewporter;
    struct wp_fractional_scale_manager_v1 *fractional_scale;
    struct wp_cursor_shape_manager_v1 *cursor_shape;
    struct zxdg_decoration_manager_v1 *decoration;
    struct zwp_linux_dmabuf_v1 *dmabuf;
    struct ext_image_copy_capture_manager_v1 *capture;
    struct ext_foreign_toplevel_image_capture_source_manager_v1 *toplevel_source;
    struct zwp_virtual_keyboard_manager_v1 *virtual_keyboard;
    struct zwlr_virtual_pointer_manager_v1 *virtual_pointer;
    struct output *outputs;
};
extern struct globals wayland;

void wayland_connect(void); // dies without a compositor or one of the globals above
struct output *output_named(const char *name); // NULL when there is none
struct ext_foreign_toplevel_handle_v1 *toplevel_with_id(const char *id);
const char *toplevel_title(const char *id); // NULL when there is none

// ---------------------------------------------------------------- hypr.c

// One request to Hyprland's command socket, as `hyprctl` sends it (`j/activewindow`, `dispatch ...`, `eval ...`).
// False when it failed; `reply` is always terminated. `reply` may be NULL.
bool hypr_request(const char *request, char *reply, size_t size);
// A dispatcher in the syntax that the Host's configuration takes: `lua` as in `hl.dispatch(<lua>)`, `legacy` as in
// `hyprctl dispatch <legacy>`.
bool hypr_dispatch(const char *lua, const char *legacy);

// ---------------------------------------------------------------- gpu.c

// VAAPI on the GPU that renders the session (DIARCHY_RENDER_NODE). NULL when it has none; `gpu_problem` says why.
AVBufferRef *gpu_device(void);
const char *gpu_problem(void);
// Surfaces for 4-byte RGB pictures of `format` (a DRM fourcc), laid out in one of `modifiers`. NULL on failure.
AVBufferRef *gpu_surfaces(uint32_t format, int width, int height, int count, const uint64_t *modifiers, int modifier_count);
// The surface as a buffer that the compositor can read and write. NULL on failure.
struct wl_buffer *gpu_wl_buffer(AVFrame *surface, uint32_t format);

// ---------------------------------------------------------------- streams

struct placement {
    char address[32], toplevel[64], output[64];
    int x, y, width, height, scale;
};
bool placement_read(const struct message *message, struct placement *out);

// A stream is a capture or a viewer. main.c hands it its messages and destroys it when either end closed it.
struct stream_kind {
    void (*message)(void *self, const struct message *message);
    void (*destroy)(void *self);
};
// Called by a stream about itself. The stream is destroyed before the next event is handled, not during the call.
void stream_end(uint32_t stream, const char *reason);

// capture.c: a Host window for the Mac. NULL on failure, after `*reason` was set.
void *capture_open(uint32_t stream, const struct message *message, const char **reason);
extern const struct stream_kind capture_kind;
void captures_titled(const char *toplevel); // a window has a new title

// viewer.c: a Mac window on the Host. The same.
void *viewer_open(uint32_t stream, const struct message *message, const char **reason);
extern const struct stream_kind viewer_kind;

// ---------------------------------------------------------------- input.c
// The Host's side of a taken window.

struct input_target {
    struct placement window; // where it is; the caller keeps it up to date
    int32_t x, y;            // the pointer in it, 1/256 logical pixels from its top left corner
    bool pointed;            // it has had a position
};

void input_start(void); // reads the Host's keyboard layout and scroll speed
void input_message(struct input_target *target, const struct message *message); // M L B W K N F
void input_forget(struct input_target *target); // its stream is over: release what it holds, give focus back
void input_stop(void);                          // the engine ends
