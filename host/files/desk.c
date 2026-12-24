// Wayland: the drag that hangs on the Host's pointer, and the edge that takes a drag of the Host's programs.
#include "daemon.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
#include <wayland-client.h>

#include "wlr-layer-shell-unstable-v1.h"
#include "xdg-output-unstable-v1.h"

#define URIS "text/uri-list"
#define OWN "application/x-diarchy-drag"

enum {
    STRIP = 2,  // how far the edge reaches into the screen
    MIDDLE = 240,
    AWAY = 16,  // from this far a drag has left the edge; less is the jitter of a hand that holds still
    LOOK_EVERY_MS = 30,
    LIST_LIMIT = 4 << 20,
    LIST_WAIT_MS = 5000, // for the list of a drag that was dropped already
};

// The layer shell names xdg_popup in a request that this program never makes; its description would come with xdg-shell.
const struct wl_interface xdg_popup_interface = {"xdg_popup", 1, 0, NULL, 0, NULL};

struct output {
    struct output *next;
    struct wl_output *proxy;
    struct zxdg_output_v1 *logical;
    uint32_t global;
    char name[64];
    int x, y, width, height; // in the compositor's coordinates
    bool known;
};

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct wl_data_device_manager *manager;
static struct wl_data_device *device;
static struct zwlr_layer_shell_v1 *layer_shell;
static struct zxdg_output_manager_v1 *output_manager;
static struct wl_surface *origin; // of our drags; never shown
static struct output *outputs;
static int poller = -1;

static struct {
    enum edge edge, made_edge;
    enum reach reach, made_reach;
    struct wl_surface *surface;
    struct zwlr_layer_surface_v1 *layer;
    struct wl_buffer *buffer;
    struct output *output;
    int width, height;
} strip;

static struct {
    struct wl_data_source *source;
    struct wl_surface *icon;
    uint32_t stream;
    char *uris;
    bool left; // it has been away from the edge: from now on it can come back
    int64_t read_ms;
    struct timer look;
} drag;

struct offer {
    struct wl_data_offer *proxy;
    bool uris, own;
};
static struct offer *entered; // the offer of the drag that is over one of our surfaces

// The drag over the edge.
static struct {
    struct offer *offer; // NULL: none
    uint32_t serial;
    bool inside, told, dropped;
    int fd; // the list as it arrives, -1 when it is not being read
    char *list;
    size_t size, room;
    bool complete;
    struct timer patience;
} hover = {.fd = -1};

// ---------------------------------------------------------------- Hyprland

static bool hypr_request(const char *request, char *reply, size_t size) {
    *reply = 0;
    const char *runtime = getenv("XDG_RUNTIME_DIR"), *signature = getenv("HYPRLAND_INSTANCE_SIGNATURE");
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (!runtime || !signature ||
        snprintf(address.sun_path, sizeof address.sun_path, "%s/hypr/%s/.socket.sock", runtime, signature) >=
            (int)sizeof address.sun_path)
        return false;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    // Hyprland answers in well under a millisecond. The limit only keeps a hung one from hanging the service.
    struct timeval limit = {.tv_usec = 200000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof limit);
    size_t length = strlen(request), used = 0;
    bool ok = !connect(fd, (struct sockaddr *)&address, sizeof address) && write(fd, request, length) == (ssize_t)length;
    while (ok && used + 1 < size) {
        ssize_t got = read(fd, reply + used, size - 1 - used);
        if (got < 0) ok = false;
        if (got <= 0) break;
        reply[used += got] = 0;
    }
    close(fd);
    return ok;
}

bool desk_locked(void) {
    char reply[64];
    return hypr_request("j/locked", reply, sizeof reply) && strstr(reply, "true");
}

// ---------------------------------------------------------------- buffers

static struct wl_buffer *buffer_of(int width, int height, int stride, const uint8_t *pixels) {
    size_t size = (size_t)stride * height;
    int fd = memfd_create("diarchy-files", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, size)) die("cannot share memory with the compositor");
    for (size_t done = 0; pixels && done < size;) {
        ssize_t wrote = pwrite(fd, pixels + done, size - done, done);
        if (wrote <= 0) die("cannot share memory with the compositor");
        done += wrote;
    }
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, stride, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    return buffer;
}

static void buffer_released(void *data, struct wl_buffer *buffer) {
    (void)data;
    wl_buffer_destroy(buffer);
}
static const struct wl_buffer_listener release_listener = {buffer_released};

// ---------------------------------------------------------------- the list of a drag over the edge

static void offer_destroy(struct offer *offer) {
    if (entered == offer) entered = NULL;
    wl_data_offer_destroy(offer->proxy);
    free(offer);
}

static void list_close(void) {
    if (hover.fd < 0) return;
    epoll_ctl(poller, EPOLL_CTL_DEL, hover.fd, NULL);
    close(hover.fd);
    hover.fd = -1;
}

// Forgets what is over the edge. The offer stays until Hyprland is done with it: destroying one in the middle of a drag
// tells its source that the drag has finished.
static void hover_reset(void) {
    list_close();
    timer_stop(&hover.patience);
    free(hover.list);
    hover.list = NULL;
    hover.size = hover.room = 0;
    hover.offer = NULL;
    hover.inside = hover.told = hover.dropped = hover.complete = false;
}

static void hover_abandon(void) {
    struct offer *offer = hover.offer;
    bool told = hover.told;
    hover_reset();
    offer_destroy(offer);
    if (told) edge_left();
}

// The list was let go on the edge and is complete: the drag is over for its program.
static void hover_deliver(void) {
    struct offer *offer = hover.offer;
    char *list = hover.list;
    size_t size = hover.size;
    bool told = hover.told;
    wl_data_offer_finish(offer->proxy);
    hover.list = NULL;
    hover_reset();
    offer_destroy(offer);
    if (!told) edge_reached(list, size);
    edge_released();
    free(list);
}

static void list_read(void) {
    for (;;) {
        if (hover.room - hover.size < 4096) {
            hover.room = hover.room ? hover.room * 2 : 1 << 13;
            if (!(hover.list = realloc(hover.list, hover.room))) die("out of memory");
        }
        ssize_t got = read(hover.fd, hover.list + hover.size, hover.room - hover.size - 1);
        if (got > 0 && (hover.size += got) <= LIST_LIMIT) continue;
        if (got < 0 && (errno == EAGAIN || errno == EINTR)) return;
        list_close();
        // What cannot be read counts as a list of nothing, which is refused once and not asked for again.
        if (got != 0) {
            note("the list of a drag could not be read");
            hover.size = 0;
        }
        break;
    }
    hover.list[hover.size] = 0;
    hover.complete = true;
    if (hover.dropped) {
        hover_deliver();
    } else if (hover.inside) {
        hover.told = true;
        edge_reached(hover.list, hover.size);
    }
}

// Does what a drag that is inside the edge calls for.
static void hover_take(void) {
    struct offer *offer = hover.offer;
    if (!offer || !offer->uris || !hover.inside || hover.told || hover.fd >= 0) return;
    if (offer->own) {
        // Every drag of ours begins on the edge, and must not count as coming back.
        if (!drag.source || !drag.left) return;
        // An odd stream came from the Mac: it goes back. An even one is the Host's, on its way again like any other.
        if (drag.stream & 1) {
            edge_reached_back(drag.stream);
            return;
        }
    }
    if (hover.complete) {
        hover.told = true;
        edge_reached(hover.list, hover.size);
        return;
    }
    int ends[2];
    if (pipe2(ends, O_CLOEXEC)) return;
    wl_data_offer_accept(offer->proxy, hover.serial, URIS);
    wl_data_offer_set_actions(offer->proxy, WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY,
                              WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY);
    wl_data_offer_receive(offer->proxy, URIS, ends[1]);
    close(ends[1]);
    fcntl(ends[0], F_SETFL, O_NONBLOCK);
    hover.fd = ends[0];
    hover.size = 0;
    epoll_ctl(poller, EPOLL_CTL_ADD, ends[0], &(struct epoll_event){.events = EPOLLIN, .data.fd = ends[0]});
}

static void list_overdue(void *data) {
    (void)data;
    note("the list of a dropped drag did not arrive");
    hover_abandon();
}

// ---------------------------------------------------------------- the data device

static void offered_type(void *data, struct wl_data_offer *proxy, const char *type) {
    (void)proxy;
    struct offer *offer = data;
    if (!strcmp(type, URIS)) offer->uris = true;
    if (!strcmp(type, OWN)) offer->own = true;
}
static void offered_actions(void *data, struct wl_data_offer *proxy, uint32_t actions) { (void)data, (void)proxy, (void)actions; }
static void offered_action(void *data, struct wl_data_offer *proxy, uint32_t action) { (void)data, (void)proxy, (void)action; }
static const struct wl_data_offer_listener offer_listener = {offered_type, offered_actions, offered_action};

static void device_offer(void *data, struct wl_data_device *from, struct wl_data_offer *proxy) {
    (void)data, (void)from;
    struct offer *offer = calloc(1, sizeof *offer);
    if (!offer) die("out of memory");
    offer->proxy = proxy;
    wl_data_offer_add_listener(proxy, &offer_listener, offer);
}

static void device_enter(void *data, struct wl_data_device *from, uint32_t serial, struct wl_surface *surface,
                         wl_fixed_t x, wl_fixed_t y, struct wl_data_offer *proxy) {
    // Hyprland gives the middle of the surface here, not the pointer.
    (void)data, (void)from, (void)x, (void)y;
    if (hover.offer) {
        if (hover.dropped) hover_abandon();
        else hover_reset();
    }
    if (entered) offer_destroy(entered);
    entered = proxy ? wl_data_offer_get_user_data(proxy) : NULL;
    if (!entered || !strip.surface || surface != strip.surface) return;
    hover.offer = entered;
    hover.serial = serial;
    hover.inside = true;
    hover_take();
}

static void device_leave(void *data, struct wl_data_device *from) {
    (void)data, (void)from;
    if (hover.offer && hover.offer == entered) {
        // After a drop Hyprland leaves too; the offer is then needed until the list is here.
        if (!hover.dropped) hover_abandon();
        else entered = NULL;
    } else if (entered) {
        offer_destroy(entered);
    }
}

static void device_motion(void *data, struct wl_data_device *from, uint32_t time, wl_fixed_t x, wl_fixed_t y) {
    (void)data, (void)from, (void)time;
    if (!hover.offer || hover.dropped) return;
    // Hyprland keeps a drag on the last surface while there is nothing else under the pointer, so only the coordinates
    // tell whether it is still on the edge.
    double at_x = wl_fixed_to_double(x), at_y = wl_fixed_to_double(y);
    hover.inside = at_x >= 0 && at_y >= 0 && at_x < strip.width && at_y < strip.height;
    if (!hover.inside && hover.told) {
        hover.told = false;
        edge_left();
        return;
    }
    hover_take();
}

static void device_drop(void *data, struct wl_data_device *from) {
    (void)data, (void)from;
    if (!hover.offer) {
        if (entered) offer_destroy(entered);
        return;
    }
    // Nothing was asked of it, or it was let go elsewhere while Hyprland still had it here.
    if (!hover.inside || (hover.fd < 0 && !hover.complete)) {
        hover_abandon();
        return;
    }
    hover.dropped = true;
    if (hover.complete) {
        hover_deliver();
    } else {
        hover.patience.fire = list_overdue;
        timer_start(&hover.patience, LIST_WAIT_MS);
    }
}

static void device_selection(void *data, struct wl_data_device *from, struct wl_data_offer *proxy) {
    (void)data, (void)from;
    if (proxy) offer_destroy(wl_data_offer_get_user_data(proxy));
}

static const struct wl_data_device_listener device_listener = {device_offer, device_enter,  device_leave,
                                                               device_motion, device_drop, device_selection};

// ---------------------------------------------------------------- the edge

static void strip_destroy(void) {
    if (!strip.surface) return;
    if (hover.offer) {
        struct offer *offer = hover.offer;
        bool dropped = hover.dropped;
        hover_reset();
        // A dropped drag is over and waits to hear it: until then the compositor gives no window the pointer.
        if (dropped) offer_destroy(offer);
    }
    zwlr_layer_surface_v1_destroy(strip.layer);
    wl_surface_destroy(strip.surface);
    if (strip.buffer) wl_buffer_destroy(strip.buffer);
    strip.layer = NULL;
    strip.surface = NULL;
    strip.buffer = NULL;
    strip.output = NULL;
    strip.width = strip.height = 0;
}

static void strip_configure(void *data, struct zwlr_layer_surface_v1 *layer, uint32_t serial, uint32_t width,
                            uint32_t height) {
    (void)data;
    zwlr_layer_surface_v1_ack_configure(layer, serial);
    if (strip.buffer && strip.width == (int)width && strip.height == (int)height) return;
    if (strip.buffer) wl_buffer_destroy(strip.buffer);
    strip.width = width;
    strip.height = height;
    strip.buffer = buffer_of(width, height, width * 4, NULL); // transparent
    wl_surface_attach(strip.surface, strip.buffer, 0, 0);
    wl_surface_damage_buffer(strip.surface, 0, 0, width, height);
    wl_surface_commit(strip.surface);
}
static void strip_closed(void *data, struct zwlr_layer_surface_v1 *layer) {
    (void)data, (void)layer;
    strip_destroy();
}
static const struct zwlr_layer_surface_v1_listener strip_listener = {strip_configure, strip_closed};

// The real output that lies furthest towards `edge`.
static struct output *outermost(enum edge edge) {
    struct output *found = NULL;
    int furthest = 0, longest = 0;
    for (struct output *each = outputs; each; each = each->next) {
        if (!each->known || !strncmp(each->name, "DIARCHY-W", 9)) continue;
        int reach = edge == EDGE_LEFT ? -each->x : edge == EDGE_RIGHT ? each->x + each->width
                  : edge == EDGE_TOP  ? -each->y
                                      : each->y + each->height;
        int length = edge == EDGE_LEFT || edge == EDGE_RIGHT ? each->height : each->width;
        if (found && (reach < furthest || (reach == furthest && length <= longest))) continue;
        found = each, furthest = reach, longest = length;
    }
    return found;
}

static void strip_refresh(void) {
    struct output *output = strip.reach != REACH_NONE ? outermost(strip.edge) : NULL;
    if (strip.surface && (output != strip.output || strip.edge != strip.made_edge || strip.reach != strip.made_reach))
        strip_destroy();
    if (strip.surface || !output) return;

    static const uint32_t sides[] = {
        [EDGE_LEFT] = ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT, [EDGE_RIGHT] = ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT,
        [EDGE_TOP] = ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP, [EDGE_BOTTOM] = ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM,
    };
    bool upright = strip.edge == EDGE_LEFT || strip.edge == EDGE_RIGHT;
    bool whole = strip.reach == REACH_WHOLE;
    int length = whole ? 0 : MIDDLE;
    uint32_t anchor = sides[strip.edge];
    if (whole)
        anchor |= upright ? ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM
                          : ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT;
    strip.output = output;
    strip.made_edge = strip.edge;
    strip.made_reach = strip.reach;
    strip.surface = wl_compositor_create_surface(compositor);
    // Above the strip with which Lan Mouse takes the pointer back: it is mapped later, in the same layer.
    strip.layer = zwlr_layer_shell_v1_get_layer_surface(layer_shell, strip.surface, output->proxy,
                                                        ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, "diarchy-files");
    zwlr_layer_surface_v1_add_listener(strip.layer, &strip_listener, NULL);
    zwlr_layer_surface_v1_set_size(strip.layer, upright ? STRIP : length, upright ? length : STRIP);
    zwlr_layer_surface_v1_set_anchor(strip.layer, anchor);
    zwlr_layer_surface_v1_set_exclusive_zone(strip.layer, -1);
    wl_surface_commit(strip.surface);
}

void desk_edge(enum edge edge, enum reach reach) {
    strip.edge = edge;
    strip.reach = reach;
    strip_refresh();
    wl_display_flush(display);
}

// ---------------------------------------------------------------- our drag

static void drag_clear(void) {
    timer_stop(&drag.look);
    wl_data_source_destroy(drag.source);
    wl_surface_destroy(drag.icon);
    free(drag.uris);
    drag.source = NULL;
    drag.icon = NULL;
    drag.uris = NULL;
    drag.stream = 0;
}

struct delivery {
    int fd;
    size_t size;
    char bytes[];
};

static void *deliver(void *data) {
    struct delivery *delivery = data;
    for (size_t done = 0; done < delivery->size;) {
        ssize_t wrote = write(delivery->fd, delivery->bytes + done, delivery->size - done);
        if (wrote > 0) done += wrote;
        else if (errno != EINTR) break;
    }
    close(delivery->fd);
    free(delivery);
    return NULL;
}

// Writes in a thread of its own: the program that asks may take its time, and may be this one.
static void source_send(void *data, struct wl_data_source *source, const char *type, int32_t fd) {
    (void)data, (void)source;
    char number[16];
    snprintf(number, sizeof number, "%u", drag.stream);
    bool list = !strcmp(type, URIS);
    const char *text = list ? drag.uris : number;
    if (list) drag.read_ms = now_ms();
    size_t size = strlen(text);
    struct delivery *delivery = malloc(sizeof *delivery + size);
    if (!delivery) die("out of memory");
    delivery->fd = fd;
    delivery->size = size;
    memcpy(delivery->bytes, text, size);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK);
    pthread_t thread;
    if (pthread_create(&thread, NULL, deliver, delivery)) die("cannot start a thread");
    pthread_detach(thread);
}

static void source_cancelled(void *data, struct wl_data_source *source) {
    (void)data, (void)source;
    uint32_t stream = drag.stream;
    drag_clear();
    drag_cancelled(stream);
}

static void source_finished(void *data, struct wl_data_source *source) {
    (void)data, (void)source;
    uint32_t stream = drag.stream;
    drag_clear();
    drag_dropped(stream);
}

static void source_target(void *data, struct wl_data_source *source, const char *type) { (void)data, (void)source, (void)type; }
static void source_performed(void *data, struct wl_data_source *source) { (void)data, (void)source; }
static void source_action(void *data, struct wl_data_source *source, uint32_t action) { (void)data, (void)source, (void)action; }
static const struct wl_data_source_listener source_listener = {
    source_target, source_send, source_cancelled, source_performed, source_finished, source_action,
};

// Watches for the drag to leave the edge.
static void look(void *data) {
    (void)data;
    char reply[64];
    int x, y;
    struct output *output = outermost(strip.edge);
    if (output && hypr_request("cursorpos", reply, sizeof reply) && sscanf(reply, "%d, %d", &x, &y) == 2) {
        int away = strip.edge == EDGE_LEFT    ? x - output->x
                   : strip.edge == EDGE_RIGHT ? output->x + output->width - 1 - x
                   : strip.edge == EDGE_TOP   ? y - output->y
                                              : output->y + output->height - 1 - y;
        if (away >= AWAY) {
            drag.left = true;
            return;
        }
    }
    timer_start(&drag.look, LOOK_EVERY_MS);
}

void desk_drag(uint32_t stream, const char *uris) {
    if (drag.source) drag_clear();
    drag.stream = stream;
    if (!(drag.uris = strdup(uris))) die("out of memory");
    drag.left = false;
    drag.read_ms = 0;
    drag.source = wl_data_device_manager_create_data_source(manager);
    wl_data_source_add_listener(drag.source, &source_listener, NULL);
    wl_data_source_offer(drag.source, URIS);
    wl_data_source_offer(drag.source, OWN);
    wl_data_source_set_actions(drag.source, WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY);
    drag.icon = wl_compositor_create_surface(compositor);
    // Hyprland asks neither for a press nor for a surface that is shown.
    wl_data_device_start_drag(device, drag.source, origin, drag.icon, 0);
    drag.look.fire = look;
    timer_start(&drag.look, LOOK_EVERY_MS);
    wl_display_flush(display);
}

void desk_picture(uint32_t stream, const struct message *picture) {
    if (!drag.source || drag.stream != stream || picture->size < 5) return;
    int width = get_u16(picture->data), height = get_u16(picture->data + 2);
    int scale = picture->data[4] ? picture->data[4] : 1;
    if (picture->size - 5 != (uint64_t)width * height * 4) {
        note("a picture of the wrong size");
        return;
    }
    // A buffer's size is a multiple of its scale.
    int shown_width = width - width % scale, shown_height = height - height % scale;
    if (!shown_width || !shown_height) return;
    struct wl_buffer *buffer = buffer_of(shown_width, shown_height, width * 4, picture->data + 5);
    wl_buffer_add_listener(buffer, &release_listener, NULL);
    wl_surface_set_buffer_scale(drag.icon, scale);
    wl_surface_offset(drag.icon, -shown_width / scale / 2, -shown_height / scale / 2);
    wl_surface_attach(drag.icon, buffer, 0, 0);
    wl_surface_damage_buffer(drag.icon, 0, 0, shown_width, shown_height);
    wl_surface_commit(drag.icon);
    wl_display_flush(display);
}

void desk_end_drag(uint32_t stream) {
    if (!drag.source || drag.stream != stream) return;
    drag_clear(); // Hyprland ends a drag whose source is destroyed
    wl_display_flush(display);
}

bool desk_dragging(uint32_t stream) { return drag.source && drag.stream == stream; }

int64_t desk_read_ms(uint32_t stream) { return desk_dragging(stream) ? drag.read_ms : 0; }

// ---------------------------------------------------------------- outputs and globals

static void output_geometry(void *data, struct wl_output *proxy, int32_t x, int32_t y, int32_t width, int32_t height,
                            int32_t subpixel, const char *make, const char *model, int32_t transform) {
    (void)data, (void)proxy, (void)x, (void)y, (void)width, (void)height, (void)subpixel, (void)make, (void)model,
        (void)transform;
}
static void output_mode(void *data, struct wl_output *proxy, uint32_t flags, int32_t width, int32_t height,
                        int32_t refresh) {
    (void)data, (void)proxy, (void)flags, (void)width, (void)height, (void)refresh;
}
static void output_done(void *data, struct wl_output *proxy) {
    (void)proxy;
    struct output *output = data;
    output->known = output->width > 0 && output->height > 0;
    strip_refresh();
}
static void output_scale(void *data, struct wl_output *proxy, int32_t scale) { (void)data, (void)proxy, (void)scale; }
static void output_name(void *data, struct wl_output *proxy, const char *name) {
    (void)proxy;
    snprintf(((struct output *)data)->name, sizeof((struct output *)0)->name, "%s", name);
}
static void output_description(void *data, struct wl_output *proxy, const char *text) { (void)data, (void)proxy, (void)text; }
static const struct wl_output_listener output_listener = {
    output_geometry, output_mode, output_done, output_scale, output_name, output_description,
};

static void logical_position(void *data, struct zxdg_output_v1 *logical, int32_t x, int32_t y) {
    (void)logical;
    struct output *output = data;
    output->x = x, output->y = y;
}
static void logical_size(void *data, struct zxdg_output_v1 *logical, int32_t width, int32_t height) {
    (void)logical;
    struct output *output = data;
    output->width = width, output->height = height;
}
static void logical_done(void *data, struct zxdg_output_v1 *logical) { (void)data, (void)logical; }
static void logical_text(void *data, struct zxdg_output_v1 *logical, const char *text) { (void)data, (void)logical, (void)text; }
static const struct zxdg_output_v1_listener logical_listener = {
    logical_position, logical_size, logical_done, logical_text, logical_text,
};

static void watch_output(struct output *output) {
    output->logical = zxdg_output_manager_v1_get_xdg_output(output_manager, output->proxy);
    zxdg_output_v1_add_listener(output->logical, &logical_listener, output);
}

static void global_added(void *data, struct wl_registry *registry, uint32_t id, const char *interface, uint32_t version) {
    (void)data;
    static const struct needed {
        const struct wl_interface *interface;
        void *proxy;
        uint32_t least, most;
    } needed[] = {
        {&wl_compositor_interface, &compositor, 5, 5},
        {&wl_shm_interface, &shm, 1, 1},
        {&wl_seat_interface, &seat, 1, 1},
        {&wl_data_device_manager_interface, &manager, 3, 3},
        {&zwlr_layer_shell_v1_interface, &layer_shell, 3, 4},
        {&zxdg_output_manager_v1_interface, &output_manager, 2, 3},
    };
    for (size_t i = 0; i < LENGTH(needed); i++) {
        if (strcmp(interface, needed[i].interface->name) || version < needed[i].least || *(void **)needed[i].proxy) continue;
        *(void **)needed[i].proxy =
            wl_registry_bind(registry, id, needed[i].interface, version < needed[i].most ? version : needed[i].most);
    }
    if (strcmp(interface, wl_output_interface.name) || version < 4) return;
    struct output *output = calloc(1, sizeof *output);
    if (!output) die("out of memory");
    output->global = id;
    output->proxy = wl_registry_bind(registry, id, &wl_output_interface, 4);
    wl_output_add_listener(output->proxy, &output_listener, output);
    output->next = outputs;
    outputs = output;
    if (output_manager) watch_output(output);
}

static void global_removed(void *data, struct wl_registry *registry, uint32_t id) {
    (void)data, (void)registry;
    for (struct output **at = &outputs; *at; at = &(*at)->next) {
        struct output *gone = *at;
        if (gone->global != id) continue;
        *at = gone->next;
        if (strip.output == gone) strip_destroy();
        if (gone->logical) zxdg_output_v1_destroy(gone->logical);
        wl_output_release(gone->proxy);
        free(gone);
        strip_refresh();
        return;
    }
}
static const struct wl_registry_listener registry_listener = {global_added, global_removed};

void desk_start(void) {
    if (!(display = wl_display_connect(NULL))) die("no Wayland session");
    wl_registry_add_listener(wl_display_get_registry(display), &registry_listener, NULL);
    wl_display_roundtrip(display);
    if (!compositor || !shm || !seat || !manager || !layer_shell || !output_manager)
        die("this compositor has no layer shell, output descriptions or drag of version 3");
    for (struct output *each = outputs; each; each = each->next)
        if (!each->logical) watch_output(each);
    device = wl_data_device_manager_get_data_device(manager, seat);
    wl_data_device_add_listener(device, &device_listener, NULL);
    origin = wl_compositor_create_surface(compositor);
    wl_display_roundtrip(display);
    poller = epoll_create1(EPOLL_CLOEXEC);
    int fd = wl_display_get_fd(display);
    if (poller < 0 || epoll_ctl(poller, EPOLL_CTL_ADD, fd, &(struct epoll_event){.events = EPOLLIN, .data.fd = fd}))
        die("cannot wait for the compositor");
}

int desk_descriptor(void) { return poller; }

void desk_read(void) {
    struct epoll_event events[2];
    int count = epoll_wait(poller, events, LENGTH(events), 0);
    for (int i = 0; i < count; i++) {
        if (events[i].data.fd == hover.fd) list_read();
        else if (events[i].data.fd == wl_display_get_fd(display) && wl_display_dispatch(display) < 0)
            die("the compositor is gone");
    }
}

void desk_flush(void) {
    if (wl_display_dispatch_pending(display) < 0 || (wl_display_flush(display) < 0 && errno != EAGAIN))
        die("the compositor is gone");
}
