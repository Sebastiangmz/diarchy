// Drives names.c of host/files without Wayland, for test_files_store.py. Frames of the files channel go in on stdin and
// out on stdout; a frame of type `?` is a command (its name, a zero byte, its arguments) and one of type `=` answers it.
#include "internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { HEADER = 9 };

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
    write_all(header, HEADER);
    write_all(head, head_size);
    write_all(body, body_size);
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
    } else {
        die("unknown command");
    }
    free(copy);
    free(text);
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
    reply(0, "ready");
    while (read_exact(header, HEADER)) {
        uint32_t size = get_u32(header), stream = get_u32(header + 5);
        if (size > MAX_PAYLOAD || !read_exact(payload, size)) die("a bad frame");
        payload[size] = 0;
        if (header[4] == '?') {
            size_t named = strlen((char *)payload) + 1;
            command(stream, (char *)payload, payload + named, size - named);
        }
    }
    return 0;
}
