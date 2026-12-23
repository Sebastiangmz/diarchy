// Pointer, keys and focus for the Host windows that the Mac shows. All of them share one keyboard and one pointer, as the
// seat of the Host does.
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

static struct zwp_virtual_keyboard_v1 *keyboard;
static struct xkb_state *keys;
static struct zwlr_virtual_pointer_v1 *pointer;
static char pointer_output[64], focused[32];
static bool key_down[768], button_down[16];

enum { FIRST_BUTTON = 0x110 };

static uint32_t now_ms(void) { return now_us() / 1000; }

static void create_keyboard(void) {
    struct xkb_context *context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    // The layout of XKB_DEFAULT_*, which `diarchy-windows media` sets to the Host's.
    struct xkb_keymap *keymap = context ? xkb_keymap_new_from_names(context, NULL, XKB_KEYMAP_COMPILE_NO_FLAGS) : NULL;
    char *text = keymap ? xkb_keymap_get_as_string(keymap, XKB_KEYMAP_FORMAT_TEXT_V1) : NULL;
    if (!text) die("the keyboard layout of the host cannot be read");
    size_t size = strlen(text) + 1;
    int fd = memfd_create("keymap", MFD_CLOEXEC);
    if (fd < 0 || write(fd, text, size) != (ssize_t)size) die("cannot share the keyboard layout");
    keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(wayland.virtual_keyboard, wayland.seat);
    zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, size);
    wl_display_flush(wayland.display);
    close(fd);
    free(text);
    keys = xkb_state_new(keymap);
    xkb_keymap_unref(keymap);
    xkb_context_unref(context);
}

static void press_key(uint16_t code, bool pressed) {
    if (code >= LENGTH(key_down) || key_down[code] == pressed) return;
    if (!keyboard) create_keyboard();
    key_down[code] = pressed;
    zwp_virtual_keyboard_v1_key(keyboard, now_ms(), code, pressed);
    xkb_state_update_key(keys, code + 8, pressed ? XKB_KEY_DOWN : XKB_KEY_UP);
    zwp_virtual_keyboard_v1_modifiers(keyboard, xkb_state_serialize_mods(keys, XKB_STATE_MODS_DEPRESSED),
                                      xkb_state_serialize_mods(keys, XKB_STATE_MODS_LATCHED),
                                      xkb_state_serialize_mods(keys, XKB_STATE_MODS_LOCKED),
                                      xkb_state_serialize_layout(keys, XKB_STATE_LAYOUT_EFFECTIVE));
}

static void press_button(uint16_t code, bool pressed) {
    int index = code - FIRST_BUTTON;
    if (!pointer || index < 0 || index >= (int)LENGTH(button_down) || button_down[index] == pressed) return;
    button_down[index] = pressed;
    zwlr_virtual_pointer_v1_button(pointer, now_ms(), code, pressed);
    zwlr_virtual_pointer_v1_frame(pointer);
}

static void release_all(void) {
    for (size_t code = 0; code < LENGTH(key_down); code++)
        if (key_down[code]) press_key(code, false);
    for (size_t index = 0; index < LENGTH(button_down); index++)
        if (button_down[index]) press_button(FIRST_BUTTON + index, false);
}

// Input goes to the window that is on top, so the right one has to be there before the first event.
static bool bring_forward(const struct placement *window) {
    if (!strcmp(focused, window->address)) return true;
    struct output *output = output_named(window->output);
    if (!output) return false;
    release_all();
    if (strcmp(pointer_output, window->output)) {
        if (pointer) zwlr_virtual_pointer_v1_destroy(pointer);
        pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(wayland.virtual_pointer, wayland.seat, output->proxy);
        snprintf(pointer_output, sizeof pointer_output, "%s", window->output);
    }
    wl_display_flush(wayland.display);
    char request[256];
    snprintf(request, sizeof request,
             "eval hl.dispatch(hl.dsp.focus({ window = \"address:%1$s\" })) "
             "hl.dispatch(hl.dsp.window.alter_zorder({ window = \"address:%1$s\", mode = \"top\" }))",
             window->address);
    if (!hypr_request(request, NULL, 0)) return false;
    snprintf(focused, sizeof focused, "%s", window->address);
    return true;
}

void input_message(const struct placement *window, const struct message *message) {
    const uint8_t *p = message->data;
    if (!strchr("MBWKNF", message->type) || !bring_forward(window)) return;
    if (message->type == 'K' && message->size >= 3) press_key(get_u16(p), p[2]);
    if (message->type == 'B' && message->size >= 3) press_button(get_u16(p), p[2]);
    if (message->type == 'F' && message->size >= 1 && !p[0]) release_all(), focused[0] = 0;
    // 'M' and 'W' need the size of the output: they come with the rest of this file.
}

void input_forget(const struct placement *window) {
    if (strcmp(focused, window->address)) return;
    release_all();
    focused[0] = 0;
}

void input_stop(void) { release_all(); }
