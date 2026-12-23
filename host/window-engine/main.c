// diarchy-window-engine: the media channel on stdin and stdout. Started by `diarchy-windows media`, which sets
// HYPRLAND_INSTANCE_SIGNATURE, WAYLAND_DISPLAY and DIARCHY_RENDER_NODE.
#include "engine.h"

#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/signalfd.h>
#include <time.h>
#include <unistd.h>

#ifndef ENGINE_VERSION
#define ENGINE_VERSION "development"
#endif

enum { PING_EVERY_MS = 2000, SILENCE_LIMIT_US = 10 * 1000 * 1000 };

struct stream {
    uint32_t id;
    const struct stream_kind *kind;
    void *self;
    bool over;
    struct stream *next;
};
static struct stream *streams;
static struct timer *timers;
static int64_t last_heard;

static void write_note(const char *format, va_list arguments) {
    char line[512];
    vsnprintf(line, sizeof line, format, arguments);
    fprintf(stderr, "diarchy-window-engine: %s\n", line);
}

void note(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    write_note(format, arguments);
    va_end(arguments);
}

static _Noreturn void finish(int status) {
    static bool finishing;
    if (!finishing) {
        finishing = true;
        for (struct stream *at = streams; at; at = at->next)
            if (at->self) at->kind->destroy(at->self);
        if (wayland.display) {
            input_stop();
            wl_display_roundtrip(wayland.display);
        }
    }
    _exit(status);
}

void die(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    write_note(format, arguments);
    va_end(arguments);
    finish(1);
}

static int64_t clock_us(clockid_t clock) {
    struct timespec time;
    clock_gettime(clock, &time);
    return time.tv_sec * 1000000LL + time.tv_nsec / 1000;
}
int64_t now_us(void) { return clock_us(CLOCK_MONOTONIC); }
uint64_t wall_us(void) { return clock_us(CLOCK_REALTIME); }
int64_t heard_us(void) { return last_heard; }

void send_ping(void) {
    uint8_t token[8];
    put_u64(token, now_us());
    wire_send('P', 0, token, sizeof token, NULL, 0);
}

void timer_stop(struct timer *timer) {
    if (!timer->due_us) return;
    struct timer **at = &timers;
    while (*at != timer) at = &(*at)->next;
    *at = timer->next;
    timer->due_us = 0;
}

void timer_start(struct timer *timer, int delay_ms) {
    timer_stop(timer);
    timer->due_us = now_us() + delay_ms * 1000LL;
    struct timer **at = &timers;
    while (*at && (*at)->due_us <= timer->due_us) at = &(*at)->next;
    timer->next = *at;
    *at = timer;
}

static int fire_timers(void) {
    while (timers && timers->due_us <= now_us()) {
        struct timer *due = timers;
        timer_stop(due);
        due->fire(due->data);
    }
    if (!timers) return -1;
    int64_t left = timers->due_us - now_us();
    return left <= 0 ? 0 : (int)((left + 999) / 1000);
}

// The address goes into a command for Hyprland: only what it calls a window.
static bool is_address(const char *text) {
    return !strncmp(text, "0x", 2) && text[2] && !text[2 + strspn(text + 2, "0123456789abcdefABCDEF")];
}

bool placement_read(const struct message *message, struct placement *out) {
    return json_string(message, "address", out->address, sizeof out->address) && is_address(out->address) &&
           json_string(message, "toplevel", out->toplevel, sizeof out->toplevel) &&
           json_string(message, "output", out->output, sizeof out->output) && json_int(message, "x", &out->x) &&
           json_int(message, "y", &out->y) && json_int(message, "width", &out->width) &&
           json_int(message, "height", &out->height) && json_int(message, "scale", &out->scale) && out->width > 0 &&
           out->height > 0 && out->scale > 0;
}

static void send_close(uint32_t stream, const char *reason) {
    char body[512] = "{\"reason\":";
    size_t length = strlen(body);
    length += json_quote(reason, body + length, sizeof body - length - 1);
    body[length++] = '}';
    wire_send('X', stream, body, length, NULL, 0);
}

static struct stream *stream_with(uint32_t id) {
    struct stream *at = streams;
    while (at && at->id != id) at = at->next;
    return at;
}

void stream_end(uint32_t id, const char *reason) {
    struct stream *stream = stream_with(id);
    if (!stream || stream->over) return;
    stream->over = true;
    send_close(id, reason);
}

static void remove_ended_streams(void) {
    for (struct stream **at = &streams; *at;) {
        struct stream *stream = *at;
        if (!stream->over) {
            at = &stream->next;
            continue;
        }
        *at = stream->next;
        if (stream->self) stream->kind->destroy(stream->self);
        free(stream);
    }
}

static void open_stream(const struct message *message) {
    if (!message->stream || stream_with(message->stream)) return;
    struct stream *stream = calloc(1, sizeof *stream);
    if (!stream) die("out of memory");
    bool capture = message->type == 'C';
    stream->id = message->stream;
    stream->kind = capture ? &capture_kind : &viewer_kind;
    stream->next = streams;
    streams = stream;
    const char *reason = "internal";
    stream->self = (capture ? capture_open : viewer_open)(stream->id, message, &reason);
    if (!stream->self) stream_end(stream->id, reason);
}

static void handle(const struct message *message) {
    if (message->type == 'C' || message->type == 'S') return open_stream(message);
    if (!message->stream) {
        if (message->type == 'P' && message->size >= 8) {
            uint8_t answer[16];
            memcpy(answer, message->data, 8);
            put_u64(answer + 8, wall_us());
            wire_send('p', 0, answer, sizeof answer, NULL, 0);
        }
        return;
    }
    struct stream *stream = stream_with(message->stream);
    if (!stream || stream->over) return;
    if (message->type == 'X') stream->over = true;
    else stream->kind->message(stream->self, message);
}

static struct timer heartbeat;
static void beat(void *data) {
    (void)data;
    if (now_us() - last_heard > SILENCE_LIMIT_US) die("the Mac is silent");
    send_ping();
    timer_start(&heartbeat, PING_EVERY_MS);
}

// The signals that end the engine, as something to poll: none of them can slip in between a check and the wait.
static int end_signals(void) {
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGTERM);
    sigaddset(&set, SIGINT);
    sigaddset(&set, SIGHUP);
    // Before the writer thread starts, which inherits the mask.
    sigprocmask(SIG_BLOCK, &set, NULL);
    int fd = signalfd(-1, &set, SFD_CLOEXEC);
    if (fd < 0) die("signalfd: %s", strerror(errno));
    return fd;
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    int signals = end_signals();
    wayland_connect();
    wire_start();
    input_start();
    static const char hello[] = "{\"protocol\":1,\"version\":\"" ENGINE_VERSION "\"}";
    _Static_assert(ENGINE_PROTOCOL == 1, "the greeting names the protocol");
    wire_send('H', 0, hello, sizeof hello - 1, NULL, 0);
    last_heard = now_us();
    heartbeat.fire = beat;
    timer_start(&heartbeat, PING_EVERY_MS);

    for (;;) {
        int wait = fire_timers();
        remove_ended_streams();
        while (wl_display_prepare_read(wayland.display)) {
            wl_display_dispatch_pending(wayland.display);
            remove_ended_streams();
        }
        wl_display_flush(wayland.display);
        struct pollfd ready[] = {
            {wl_display_get_fd(wayland.display), POLLIN, 0}, {STDIN_FILENO, POLLIN, 0}, {signals, POLLIN, 0}};
        int count = poll(ready, LENGTH(ready), wait);
        if (count > 0 && ready[0].revents & POLLIN) {
            if (wl_display_read_events(wayland.display) < 0) die("Hyprland closed the connection: %s", strerror(errno));
        } else {
            wl_display_cancel_read(wayland.display);
            if (count > 0 && ready[0].revents) die("Hyprland is gone");
        }
        if (count < 0 && errno != EINTR) die("poll: %s", strerror(errno));
        wl_display_dispatch_pending(wayland.display);
        if (count <= 0) continue;
        if (ready[2].revents) break;
        if (ready[1].revents) {
            // A large message can take long: its parts count as news from the Mac too.
            last_heard = now_us();
            if (!wire_read(handle)) break;
        }
    }
    finish(0);
}
