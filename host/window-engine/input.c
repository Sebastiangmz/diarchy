// Pointer, keys and focus for the Host windows that the Mac shows. All of them share one keyboard, as the seat of the Host
// does, and each canvas has a pointer of its own.
#include "engine.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <xkbcommon/xkbcommon.h>

#include "virtual-keyboard-unstable-v1.h"
#include "wlr-virtual-pointer-unstable-v1.h"

enum { FIRST_BUTTON = 0x110, BUTTONS = 16, KEYS = 768, UNIT = 256 };
enum { LOOK_EVERY_MS = 50, SCROLL_LINGER_MS = 500, KEY_SILENCE_US = 1000000 };
enum { WHEEL_TICKS = 0, FINGER_MOVES = 1, FINGERS_LIFTED = 2 }; // the source of `W`
// The canvases of the agent; nothing shows them, so nobody at the Host can be working there.
#define CANVAS_PREFIX "DIARCHY-W"

static struct xkb_keymap *keymap;
static struct xkb_state *keys;
static struct zwp_virtual_keyboard_v1 *keyboard;
// One pointer for each canvas: of scale 1 and of scale 2.
static struct {
    struct zwlr_virtual_pointer_v1 *proxy;
    uint32_t output; // the global it is bound to; a canvas that was removed and made again has another one
} pointers[2];
static struct zwlr_virtual_pointer_v1 *pointer; // of the holder's canvas
static struct input_target *holder;             // the window that gets the input
static struct input_target *keyboard_in;        // the taken window that has the Mac's keyboard
static bool key_down[KEYS], button_down[BUTTONS];
static xkb_mod_mask_t mac_locks;
static double finger_speed = 1;
// What the Host had before the Mac borrowed the focus.
static struct {
    bool saved;
    char window[32], output[64];
    int x, y;
} host;

static void look(void *data);
static void end_scrolling(void *data);
static void release_repeating(void *data);
// While the Mac has the Host's pointer: where the engine left it, to see that something else moves it.
static struct timer watch = {.fire = look};
static bool acted; // since the last look
static int rest_x, rest_y;
static struct timer scrolled = {.fire = end_scrolling};
static struct timer stuck = {.fire = release_repeating};

static uint32_t now_ms(void) { return now_us() / 1000; }

// ---------------------------------------------------------------- what Hyprland says

static struct message reply_of(const char *request, char *reply, size_t size) {
    hypr_request(request, reply, size);
    return (struct message){.data = (const uint8_t *)reply, .size = strlen(reply)};
}

static bool host_locked(void) {
    char reply[128];
    struct message locked = reply_of("j/locked", reply, sizeof reply);
    bool value = false;
    json_bool(&locked, "locked", &value);
    return value;
}

static bool is_canvas(const struct output *output) { return !strncmp(output->name, CANVAS_PREFIX, strlen(CANVAS_PREFIX)); }

static const struct output *output_at(int x, int y) {
    const struct output *at = wayland.outputs;
    for (; at; at = at->next)
        if (at->scale && x >= at->x && y >= at->y && x < at->x + at->width / at->scale && y < at->y + at->height / at->scale)
            break;
    return at;
}

// The address of the focused window, empty when there is none. `canvas`: it is on one.
static void active_window(char address[32], bool *canvas) {
    char reply[8192];
    struct message window = reply_of("j/activewindow", reply, sizeof reply);
    address[0] = 0;
    json_string(&window, "address", address, 32);
    int x, y;
    const struct output *output = json_pair(&window, "at", &x, &y) ? output_at(x, y) : NULL;
    if (canvas) *canvas = output && is_canvas(output);
}

static bool is_active(const char *address) {
    char now[32];
    active_window(now, NULL);
    return !strcmp(now, address);
}

static bool cursor_position(int *x, int *y) {
    char reply[128];
    struct message cursor = reply_of("j/cursorpos", reply, sizeof reply);
    return json_int(&cursor, "x", x) && json_int(&cursor, "y", y);
}

static void option(const char *name, const char *field, char *out, size_t size) {
    char request[128], reply[1024];
    snprintf(request, sizeof request, "j/getoption %s", name);
    struct message answer = reply_of(request, reply, sizeof reply);
    out[0] = 0;
    json_string(&answer, field, out, size);
    if (!strcmp(out, "[[EMPTY]]")) out[0] = 0;
}

// ---------------------------------------------------------------- keyboard

static xkb_mod_mask_t mod_mask(const char *name) {
    xkb_mod_index_t index = xkb_keymap_mod_get_index(keymap, name);
    return index == XKB_MOD_INVALID ? 0 : 1u << index;
}

static void send_modifiers(void) {
    // Caps Lock and Num Lock are the Mac's, whatever its keys did here. Only while it has the focus: Hyprland tells every
    // window the locks of all keyboards.
    xkb_mod_mask_t mine = mod_mask(XKB_MOD_NAME_CAPS) | mod_mask(XKB_MOD_NAME_NUM);
    zwp_virtual_keyboard_v1_modifiers(keyboard, xkb_state_serialize_mods(keys, XKB_STATE_MODS_DEPRESSED),
                                      xkb_state_serialize_mods(keys, XKB_STATE_MODS_LATCHED),
                                      (xkb_state_serialize_mods(keys, XKB_STATE_MODS_LOCKED) & ~mine) | (holder ? mac_locks : 0),
                                      xkb_state_serialize_layout(keys, XKB_STATE_LAYOUT_EFFECTIVE));
}

// There from the start: a client learns of a seat's keyboard only when one exists, and would miss the first key.
static void create_keyboard(void) {
    char *text = xkb_keymap_get_as_string(keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
    if (!text || !(keys = xkb_state_new(keymap))) die("out of memory");
    size_t size = strlen(text) + 1;
    int fd = memfd_create("keymap", MFD_CLOEXEC);
    if (fd < 0 || write(fd, text, size) != (ssize_t)size) die("cannot share the keyboard layout");
    keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(wayland.virtual_keyboard, wayland.seat);
    zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, size);
    wl_display_flush(wayland.display);
    close(fd);
    free(text);
}

static void press_key(uint16_t code, bool pressed) {
    if (code >= KEYS || key_down[code] == pressed) return;
    key_down[code] = pressed;
    acted = true;
    zwp_virtual_keyboard_v1_key(keyboard, now_ms(), code, pressed);
    xkb_state_update_key(keys, code + 8, pressed ? XKB_KEY_DOWN : XKB_KEY_UP);
    send_modifiers();
    if (pressed && !stuck.due_us) timer_start(&stuck, KEY_SILENCE_US / 1000);
}

// Applications repeat a key that is down by themselves, and with the Mac silent its release may be stuck in the network.
// Modifiers do not repeat: they stay.
static void release_repeating(void *data) {
    (void)data;
    int64_t quiet = now_us() - heard_us();
    bool repeating = false;
    for (int code = 0; code < KEYS; code++) {
        if (!key_down[code] || !xkb_keymap_key_repeats(keymap, code + 8)) continue;
        if (quiet >= KEY_SILENCE_US) press_key(code, false);
        else repeating = true;
    }
    if (repeating) timer_start(&stuck, (KEY_SILENCE_US - quiet) / 1000 + 1);
}

static void set_locks(uint8_t bits) {
    mac_locks = (bits & 1 ? mod_mask(XKB_MOD_NAME_CAPS) : 0) | (bits & 2 ? mod_mask(XKB_MOD_NAME_NUM) : 0);
    // Without a window of its own the Host's focused one would see them.
    if (holder) send_modifiers();
}

void input_start(void) {
    char rules[64], model[64], layout[256], variant[256], options[256];
    option("input:kb_rules", "str", rules, sizeof rules);
    option("input:kb_model", "str", model, sizeof model);
    option("input:kb_layout", "str", layout, sizeof layout);
    option("input:kb_variant", "str", variant, sizeof variant);
    option("input:kb_options", "str", options, sizeof options);
    struct xkb_context *context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    const struct xkb_rule_names names = {rules, model, layout, variant, options};
    keymap = context ? xkb_keymap_new_from_names(context, &names, XKB_KEYMAP_COMPILE_NO_FLAGS) : NULL;
    if (!keymap) die("the keyboard layout of the host cannot be read");
    xkb_context_unref(context);
    create_keyboard();

    char reply[256];
    struct message speed = reply_of("j/getoption input:touchpad:scroll_factor", reply, sizeof reply);
    double factor;
    if (json_number(&speed, "float", &factor) && factor > 0) finger_speed = factor;
}

// ---------------------------------------------------------------- pointer

static void press_button(uint16_t code, bool pressed) {
    int index = code - FIRST_BUTTON;
    if (!pointer || index < 0 || index >= BUTTONS || button_down[index] == pressed) return;
    button_down[index] = pressed;
    acted = true;
    zwlr_virtual_pointer_v1_button(pointer, now_ms(), code, pressed);
    zwlr_virtual_pointer_v1_frame(pointer);
}

static void release_buttons(void) {
    for (int index = 0; index < BUTTONS; index++)
        if (button_down[index]) press_button(FIRST_BUTTON + index, false);
}

static bool any_button_down(void) {
    for (int index = 0; index < BUTTONS; index++)
        if (button_down[index]) return true;
    return false;
}

static void release_all(void) {
    for (int code = 0; code < KEYS; code++)
        if (key_down[code]) press_key(code, false);
    release_buttons();
}

static void use_pointer_of(const struct output *canvas) {
    int which = canvas->scale == 2;
    if (pointers[which].output != canvas->global) {
        if (pointers[which].proxy) {
            if (pointer == pointers[which].proxy) release_buttons(), pointer = NULL;
            zwlr_virtual_pointer_v1_destroy(pointers[which].proxy);
        }
        pointers[which].proxy = zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(
            wayland.virtual_pointer, wayland.seat, canvas->proxy);
        pointers[which].output = canvas->global;
    }
    if (pointer != pointers[which].proxy) release_buttons();
    pointer = pointers[which].proxy;
}

static int64_t within(int64_t value, int64_t low, int64_t high) {
    return value > high ? (high > low ? high : low) : value < low ? low : value;
}

// `x`, `y`: 1/256 logical pixels from the top left corner of the canvas. Never on its first or last column or row, where
// Lan Mouse has a strip that would take the pointer to the Mac.
static void warp(const struct output *canvas, int64_t x, int64_t y) {
    int64_t width = canvas->width / canvas->scale * (int64_t)UNIT, height = canvas->height / canvas->scale * (int64_t)UNIT;
    acted = true;
    zwlr_virtual_pointer_v1_motion_absolute(pointer, now_ms(), within(x, UNIT, width - UNIT - 1),
                                            within(y, UNIT, height - UNIT - 1), width, height);
    zwlr_virtual_pointer_v1_frame(pointer);
}

// To the position the Mac gave, but at least 1 logical pixel inside the window: nothing around it may get the input.
static void move_pointer(const struct input_target *target) {
    const struct placement *window = &target->window;
    const struct output *canvas = output_named(window->output);
    if (!canvas || !canvas->scale || !target->pointed) return;
    warp(canvas, (window->x - canvas->x) * (int64_t)UNIT + within(target->x, UNIT, (window->width - 1) * (int64_t)UNIT - 1),
         (window->y - canvas->y) * (int64_t)UNIT + within(target->y, UNIT, (window->height - 1) * (int64_t)UNIT - 1));
}

// Off the window, to the empty corner of the canvas, so that nothing in it stays highlighted.
static void leave(const struct input_target *target) {
    const struct placement *window = &target->window;
    const struct output *canvas = output_named(window->output);
    if (!canvas || !canvas->scale || any_button_down()) return;
    if (window->x - canvas->x <= 1 && window->y - canvas->y <= 1) return;
    warp(canvas, UNIT, UNIT);
}

static void axis(uint32_t which, int32_t value, uint32_t source) {
    if (!value) return;
    zwlr_virtual_pointer_v1_axis(pointer, now_ms(), which, value);
    // After the axis: Hyprland gives the source to the axis it saw last.
    zwlr_virtual_pointer_v1_axis_source(pointer, source);
}

static void scroll(const uint8_t *p) {
    int32_t dx = get_u32(p), dy = get_u32(p + 4);
    int16_t steps_x = get_u16(p + 8), steps_y = get_u16(p + 10);
    acted = true;
    if (p[12] == FINGERS_LIFTED) {
        for (uint32_t which = WL_POINTER_AXIS_VERTICAL_SCROLL; which <= WL_POINTER_AXIS_HORIZONTAL_SCROLL; which++) {
            zwlr_virtual_pointer_v1_axis_stop(pointer, now_ms(), which);
            zwlr_virtual_pointer_v1_axis_source(pointer, WL_POINTER_AXIS_SOURCE_FINGER);
        }
    } else if (p[12] == FINGER_MOVES) {
        // The distance is the Mac's; Hyprland would scale it by the speed of the Host's own touchpad.
        axis(WL_POINTER_AXIS_HORIZONTAL_SCROLL, lround(dx / finger_speed), WL_POINTER_AXIS_SOURCE_FINGER);
        axis(WL_POINTER_AXIS_VERTICAL_SCROLL, lround(dy / finger_speed), WL_POINTER_AXIS_SOURCE_FINGER);
    } else {
        // Hyprland makes 120ths of a notch out of a wheel's distance, 15 pixels to the notch.
        axis(WL_POINTER_AXIS_HORIZONTAL_SCROLL, steps_x ? steps_x * (UNIT / 8) : dx, WL_POINTER_AXIS_SOURCE_WHEEL);
        axis(WL_POINTER_AXIS_VERTICAL_SCROLL, steps_y ? steps_y * (UNIT / 8) : dy, WL_POINTER_AXIS_SOURCE_WHEEL);
    }
    zwlr_virtual_pointer_v1_frame(pointer);
}

// ---------------------------------------------------------------- focus

// Everything sent so far reaches the window it was meant for before the focus moves: Hyprland reads its command socket and
// its Wayland clients in no fixed order.
static void settle(void) { wl_display_roundtrip(wayland.display); }

static void focus_window(const char *address) {
    char lua[128], legacy[96];
    settle();
    acted = true;
    snprintf(lua, sizeof lua, "hl.dsp.focus({ window = \"address:%s\" })", address);
    snprintf(legacy, sizeof legacy, "focuswindow address:%s", address);
    hypr_dispatch(lua, legacy);
    snprintf(lua, sizeof lua, "hl.dsp.window.alter_zorder({ window = \"address:%s\", mode = \"top\" })", address);
    snprintf(legacy, sizeof legacy, "alterzorder top,address:%s", address);
    hypr_dispatch(lua, legacy);
}

static void remember_host(void) {
    if (host.saved) return;
    bool canvas;
    active_window(host.window, &canvas);
    if (canvas) host.window[0] = 0;
    if (!cursor_position(&host.x, &host.y)) return;
    const struct output *output = output_at(host.x, host.y);
    if (!output || is_canvas(output)) {
        for (output = wayland.outputs; output && is_canvas(output);) output = output->next;
        if (!output || !output->scale) return;
        host.x = output->x + output->width / output->scale / 2;
        host.y = output->y + output->height / output->scale / 2;
    }
    snprintf(host.output, sizeof host.output, "%s", output->name);
    host.saved = true;
}

// Unless the user of the Host has gone to another window since: then the focus is theirs already. A pointer that is not
// on a canvas is theirs too, and stays where it is.
static void give_back(void) {
    if (!host.saved) return;
    host.saved = false;
    settle();
    char now[32];
    bool canvas;
    active_window(now, &canvas);
    if (now[0] && !canvas) return;
    int x, y;
    bool borrowed = !cursor_position(&x, &y) || (output_at(x, y) && is_canvas(output_at(x, y)));
    if (!now[0] && !borrowed) return;
    char lua[128], legacy[96];
    if (host.window[0]) focus_window(host.window);
    // Without one, or when it has closed: the screen it was on, so that the keys of the Host stay off the canvas.
    if (!host.window[0] || !is_active(host.window)) {
        snprintf(lua, sizeof lua, "hl.dsp.focus({ monitor = \"%s\" })", host.output);
        snprintf(legacy, sizeof legacy, "focusmonitor %s", host.output);
        hypr_dispatch(lua, legacy);
    }
    // After the focus, which takes the pointer to the middle of the window it goes to.
    if (!borrowed) host.x = x, host.y = y;
    snprintf(lua, sizeof lua, "hl.dsp.cursor.move({ x = %d, y = %d })", host.x, host.y);
    snprintf(legacy, sizeof legacy, "movecursor %d %d", host.x, host.y);
    hypr_dispatch(lua, legacy);
}

static void let_go(void) {
    timer_stop(&watch);
    timer_stop(&scrolled);
    release_all();
    holder = NULL;
    if (mac_locks) send_modifiers(); // without them, before the focus moves
    give_back();
}

// Only the engine moves a borrowed pointer. When it moved by itself, somebody else wants it: KVM, or the Host's own mouse.
static void look(void *data) {
    (void)data;
    int x, y;
    if (acted) {
        settle();
        acted = !cursor_position(&rest_x, &rest_y);
    } else if (cursor_position(&x, &y) && (x != rest_x || y != rest_y)) {
        return let_go();
    }
    timer_start(&watch, LOOK_EVERY_MS);
}

// Scrolling over a window that never gets the keyboard: nothing else says when the Mac is done with the Host.
static void end_scrolling(void *data) {
    (void)data;
    if (keyboard_in) return;
    if (any_button_down()) return timer_start(&scrolled, SCROLL_LINGER_MS);
    let_go();
}

// The Mac's keyboard left this window, or its stream is over. The focus goes home unless the Mac types in another one.
static void keyboard_left(struct input_target *target) {
    if (target == keyboard_in) keyboard_in = NULL;
    else if (target != holder) return;
    if (target == holder || !keyboard_in) let_go();
}

// Input goes to the window that has the focus and is on top, so the right one has to be there before the first event.
// `pressing`: something is about to be pressed, which must not land anywhere else.
static bool bring_forward(struct input_target *target, bool pressing) {
    const struct output *canvas = output_named(target->window.output);
    if (!canvas) return false;
    bool changed = holder != target;
    if (changed) {
        release_all();
        remember_host();
        holder = target;
        acted = true;
        timer_start(&watch, LOOK_EVERY_MS);
    }
    use_pointer_of(canvas);
    if (!changed && !pressing) return true;
    // Never type into the lock screen, which nobody on the Mac can see.
    if (host_locked()) return false;
    if (!changed && is_active(target->window.address)) return true;
    focus_window(target->window.address);
    if (changed) send_modifiers();
    return is_active(target->window.address);
}

// ---------------------------------------------------------------- messages

void input_message(struct input_target *target, const struct message *message) {
    const uint8_t *p = message->data;
    switch (message->type) {
    case 'M':
        if (message->size < 8) return;
        target->x = get_u32(p), target->y = get_u32(p + 4);
        target->pointed = true;
        if (!bring_forward(target, false)) return;
        move_pointer(target);
        if (scrolled.due_us) timer_start(&scrolled, SCROLL_LINGER_MS);
        break;
    case 'L':
        if (holder != target) return;
        leave(target);
        // The pointer only passed over a window: without the Mac's keyboard there is no `F` to give the focus back.
        if (!keyboard_in && !any_button_down()) let_go();
        break;
    case 'B':
        if (message->size < 3) return;
        if (!p[2]) {
            if (holder == target) press_button(get_u16(p), false);
        } else if (target->pointed && bring_forward(target, true)) {
            // The Host's own mouse may have moved the pointer since the Mac last did.
            move_pointer(target);
            press_button(get_u16(p), true);
        }
        break;
    case 'W':
        if (message->size < 13) return;
        if (p[12] != FINGERS_LIFTED) {
            if (!target->pointed || !bring_forward(target, true)) return;
            move_pointer(target);
        } else if (holder != target) {
            return;
        }
        scroll(p);
        if (!keyboard_in) timer_start(&scrolled, SCROLL_LINGER_MS);
        break;
    case 'K':
        if (message->size < 3) return;
        if (!p[2]) {
            if (holder == target) press_key(get_u16(p), false);
        } else if (bring_forward(target, true)) {
            press_key(get_u16(p), true);
        }
        break;
    case 'N':
        if (message->size >= 1) set_locks(p[0]);
        break;
    case 'F':
        if (message->size < 1) return;
        if (!p[0]) return keyboard_left(target);
        keyboard_in = target;
        bring_forward(target, true);
        break;
    }
}

void input_forget(struct input_target *target) { keyboard_left(target); }

void input_stop(void) { release_all(); }
