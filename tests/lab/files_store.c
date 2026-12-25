// Drives names.c, store.c, mount.c and reader.c of host/files without Wayland, for test_files_store.py. Frames of the files
// channel go in on stdin and out on stdout; a frame of type `?` is a command (its name, a zero byte, its arguments) and
// one of type `=` answers it.
#include "internal.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { HEADER = 9, STREAMS = 64 };

static struct arrival *arrivals[STREAMS];
static struct sending *sendings[STREAMS];
static pthread_mutex_t output = PTHREAD_MUTEX_INITIALIZER;
static struct timer *timers;

static void write_all(const void *data, size_t size) {
    for (const char *at = data; size;) {
        ssize_t wrote = write(STDOUT_FILENO, at, size);
        if (wrote < 0 && errno != EINTR) exit(1);
        if (wrote > 0) at += wrote, size -= wrote;
    }
}

static void emit(uint8_t type, uint32_t stream, const void *head, size_t head_size, const void *body, size_t body_size) {
    uint8_t header[HEADER];
    put_u32(header, head_size + body_size);
    header[4] = type;
    put_u32(header + 5, stream);
    pthread_mutex_lock(&output);
    write_all(header, HEADER);
    write_all(head, head_size);
    write_all(body, body_size);
    pthread_mutex_unlock(&output);
}

__attribute__((format(printf, 2, 3))) static void reply(uint32_t stream, const char *format, ...) {
    char *text;
    va_list arguments;
    va_start(arguments, format);
    int length = vasprintf(&text, format, arguments);
    va_end(arguments);
    if (length < 0) exit(1);
    emit('=', stream, text, length, NULL, 0);
    free(text);
}

_Noreturn void die(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    vfprintf(stderr, format, arguments);
    va_end(arguments);
    fputc('\n', stderr);
    exit(1);
}

void note(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    vfprintf(stderr, format, arguments);
    va_end(arguments);
    fputc('\n', stderr);
}

void wire_send(uint8_t type, uint32_t stream, const void *head, size_t head_size, const void *body, size_t body_size) {
    emit(type, stream, head, head_size, body, body_size);
}

int64_t now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1000LL + now.tv_nsec / 1000000;
}

void timer_stop(struct timer *timer) {
    for (struct timer **at = &timers; *at; at = &(*at)->next) {
        if (*at == timer) {
            *at = timer->next;
            break;
        }
    }
    timer->due_ms = 0;
}

void timer_start(struct timer *timer, int delay_ms) {
    timer_stop(timer);
    timer->due_ms = now_ms() + delay_ms;
    timer->next = timers;
    timers = timer;
}

// As if every timer were due: replies how long each still had, then fires them.
static void fire_timers(uint32_t stream) {
    struct timer *due[STREAMS];
    size_t count = 0, length = 0;
    char text[STREAMS * 16] = "";
    for (struct timer *timer = timers; timer && count < STREAMS; timer = timer->next) {
        length += snprintf(text + length, sizeof text - length, "%lld ", (long long)(timer->due_ms - now_ms()));
        due[count++] = timer;
    }
    for (size_t i = 0; i < count; i++) {
        timer_stop(due[i]);
        due[i]->fire(due[i]->data);
    }
    reply(stream, "%s", text);
}

// The records, one line each, then how many bytes were taken. Each record is written again and must come out the same.
static void entries(uint32_t stream, const uint8_t *data, size_t size) {
    char *text = NULL;
    size_t length = 0;
    FILE *out = open_memstream(&text, &length);
    const uint8_t *at = data, *end = data + size;
    struct entry entry;
    for (const uint8_t *start = at; at < end && entry_read(&at, end, &entry); start = at) {
        uint8_t again[284];
        bool same = entry_write(&entry, again) == (size_t)(at - start) && !memcmp(again, start, at - start);
        fprintf(out, "%u %u %d %d %llu %lld %s%s\n", entry.number, entry.folder, entry.is_folder, entry.executable,
                (unsigned long long)entry.size, (long long)entry.modified_ns, entry.name, same ? "" : " CHANGED");
    }
    fprintf(out, "%zu", (size_t)(at - data));
    fclose(out);
    reply(stream, "%s", text);
    free(text);
}

static void command(uint32_t stream, const char *name, const uint8_t *data, size_t size) {
    // An exact copy, so that a read past the end is caught.
    uint8_t *copy = malloc(size ? size : 1);
    char *text = malloc(size + 1);
    memcpy(copy, data, size);
    memcpy(text, data, size);
    text[size] = 0;
    if (!strcmp(name, "entries")) {
        entries(stream, copy, size);
    } else if (!strcmp(name, "uri")) {
        char *uri = uri_of(text);
        reply(stream, "%s", uri);
        free(uri);
    } else if (!strcmp(name, "path")) {
        char *path = path_of((const char *)copy, size);
        reply(stream, "%s%s", path ? "=" : "", path ? path : "NULL");
        free(path);
    } else if (!strcmp(name, "free")) {
        int directory = open(text, O_RDONLY | O_DIRECTORY);
        char out[256];
        free_name(directory, text + strlen(text) + 1, out);
        close(directory);
        reply(stream, "%s", out);
    } else if (!strcmp(name, "to_drop")) {
        const char *reason = NULL;
        bool moved = arrival_to_drop(arrivals[stream], &reason);
        reply(stream, moved ? "ok" : "err %s", reason);
    } else if (!strcmp(name, "fail")) {
        arrival_fail(arrivals[stream]);
        reply(stream, "ok");
    } else if (!strcmp(name, "keep")) {
        arrival_keep(arrivals[stream]);
        reply(stream, "ok");
    } else if (!strcmp(name, "discard")) {
        arrival_discard(arrivals[stream]);
        reply(stream, "ok");
    } else if (!strcmp(name, "state")) {
        const struct arrival *arrival = arrivals[stream];
        reply(stream, "%llu %d %u", (unsigned long long)arrival_taken(arrival), arrival_complete(arrival),
              arrival_left_out(arrival));
    } else if (!strcmp(name, "uris")) {
        reply(stream, "%s", arrival_uris(arrivals[stream]));
    } else if (!strcmp(name, "timers")) {
        fire_timers(stream);
    } else if (!strcmp(name, "send")) {
        const char *reason = NULL;
        sendings[stream] = sending_new(stream, text + 1, size - 1, text[0], &reason);
        reply(stream, sendings[stream] ? "ok" : "err %s", reason);
    } else if (!strcmp(name, "originals")) {
        reply(stream, "%s", sending_uris(sendings[stream]));
    } else if (!strcmp(name, "unsend")) {
        int64_t started = now_ms();
        sending_free(sendings[stream]);
        reply(stream, "%lld", (long long)(now_ms() - started));
    } else if (!strcmp(name, "stop")) {
        store_stop();
        reply(stream, "ok");
    } else {
        die("unknown command");
    }
    free(copy);
    free(text);
}

// A message of the files channel to the arrival of its stream, as transfers.c does it.
static void channel(const struct message *message) {
    const char *reason = NULL;
    bool taken;
    if (message->stream >= STREAMS) die("a bad stream");
    if (message->type == 'A') {
        reply(message->stream, "%d", sending_arrived(sendings[message->stream], get_u64(message->data)));
        return;
    }
    if (message->type == 'O') {
        arrivals[message->stream] = arrival_new(message, message->size && message->data[0] == 1, &reason);
        taken = arrivals[message->stream];
    } else {
        taken = arrival_message(arrivals[message->stream], message, &reason);
        if (!taken) arrival_fail(arrivals[message->stream]);
    }
    reply(message->stream, taken ? "ok" : "err %s", reason);
}

static bool read_exact(void *into, size_t size) {
    for (uint8_t *at = into; size;) {
        ssize_t got = read(STDIN_FILENO, at, size);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return false;
        at += got, size -= got;
    }
    return true;
}

int main(void) {
    static uint8_t payload[MAX_PAYLOAD + 1];
    uint8_t header[HEADER];
    const char *reason = NULL;
    if (store_start(&reason)) reply(0, "ready");
    else reply(0, "%s", reason);
    while (read_exact(header, HEADER)) {
        uint32_t size = get_u32(header), stream = get_u32(header + 5);
        if (size > MAX_PAYLOAD || !read_exact(payload, size)) die("a bad frame");
        payload[size] = 0;
        if (header[4] == '?') {
            size_t named = strlen((char *)payload) + 1;
            command(stream, (char *)payload, payload + named, size - named);
        } else {
            channel(&(struct message){header[4], stream, payload, size});
        }
    }
    store_stop();
    return 0;
}
