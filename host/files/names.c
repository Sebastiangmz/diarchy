// Entry records, `file://` addresses and names that are free.
#include "internal.h"

#include <ctype.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

enum { RECORD = 28, NAME_BYTES = 255, FOLDER_KIND = 1, EXECUTABLE_FLAG = 1 };

static bool is_utf8(const uint8_t *text, size_t size) {
    for (size_t i = 0; i < size;) {
        uint8_t lead = text[i];
        uint32_t code, least;
        size_t more;
        if (lead < 0x80) {
            i++;
            continue;
        }
        if ((lead & 0xe0) == 0xc0) more = 1, code = lead & 0x1f, least = 0x80;
        else if ((lead & 0xf0) == 0xe0) more = 2, code = lead & 0x0f, least = 0x800;
        else if ((lead & 0xf8) == 0xf0) more = 3, code = lead & 0x07, least = 0x10000;
        else return false;
        if (size - i <= more) return false;
        for (size_t k = 1; k <= more; k++) {
            if ((text[i + k] & 0xc0) != 0x80) return false;
            code = code << 6 | (text[i + k] & 0x3f);
        }
        if (code < least || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) return false;
        i += more + 1;
    }
    return true;
}

bool name_is_valid(const char *name, size_t length) {
    if (!length || length > NAME_BYTES || memchr(name, '/', length) || memchr(name, 0, length)) return false;
    if (name[0] == '.' && (length == 1 || (length == 2 && name[1] == '.'))) return false;
    return is_utf8((const uint8_t *)name, length);
}

bool entry_read(const uint8_t **at, const uint8_t *end, struct entry *out) {
    const uint8_t *record = *at;
    if (end - record < RECORD) return false;
    size_t length = get_u16(record + 26);
    if (record[8] > FOLDER_KIND || (size_t)(end - record - RECORD) < length ||
        !name_is_valid((const char *)record + RECORD, length))
        return false;
    out->number = get_u32(record);
    out->folder = get_u32(record + 4);
    out->is_folder = record[8] == FOLDER_KIND;
    out->executable = record[9] & EXECUTABLE_FLAG;
    out->size = get_u64(record + 10);
    out->modified_ns = (int64_t)get_u64(record + 18);
    memcpy(out->name, record + RECORD, length);
    out->name[length] = 0;
    *at = record + RECORD + length;
    return true;
}

size_t entry_write(const struct entry *entry, uint8_t *out) {
    size_t length = strlen(entry->name);
    put_u32(out, entry->number);
    put_u32(out + 4, entry->folder);
    out[8] = entry->is_folder ? FOLDER_KIND : 0;
    out[9] = entry->executable ? EXECUTABLE_FLAG : 0;
    put_u64(out + 10, entry->size);
    put_u64(out + 18, (uint64_t)entry->modified_ns);
    put_u16(out + 26, length);
    memcpy(out + RECORD, entry->name, length);
    return RECORD + length;
}

char *uri_of(const char *path) {
    static const char hex[] = "0123456789ABCDEF";
    char *uri = malloc(sizeof "file://" + 3 * strlen(path));
    if (!uri) die("out of memory");
    char *out = stpcpy(uri, "file://");
    for (const uint8_t *at = (const uint8_t *)path; *at; at++) {
        // By code and not `isalnum`, which follows the locale.
        if ((*at >= 'a' && *at <= 'z') || (*at >= 'A' && *at <= 'Z') || (*at >= '0' && *at <= '9') || strchr("-._~/", *at)) {
            *out++ = *at;
        } else {
            *out++ = '%';
            *out++ = hex[*at >> 4];
            *out++ = hex[*at & 15];
        }
    }
    *out = 0;
    return uri;
}

static int hex_value(char digit) {
    if (digit >= '0' && digit <= '9') return digit - '0';
    digit |= 0x20;
    return digit >= 'a' && digit <= 'f' ? digit - 'a' + 10 : -1;
}

static bool is_this_host(const char *host, size_t size) {
    if (!size || (size == 9 && !strncasecmp(host, "localhost", size))) return true;
    char name[256] = {0};
    return !gethostname(name, sizeof name - 1) && strlen(name) == size && !strncasecmp(host, name, size);
}

char *path_of(const char *uri, size_t size) {
    if (size < 7 || strncasecmp(uri, "file://", 7)) return NULL;
    const char *host = uri + 7, *end = uri + size;
    const char *at = memchr(host, '/', end - host);
    if (!at || !is_this_host(host, at - host)) return NULL;
    char *path = malloc(end - at + 1), *out = path;
    if (!path) die("out of memory");
    for (; at < end; at++) {
        int byte = (uint8_t)*at;
        if (byte == '%') {
            int high = end - at > 2 ? hex_value(at[1]) : -1, low = high >= 0 ? hex_value(at[2]) : -1;
            byte = low >= 0 ? high << 4 | low : 0;
            // A slash inside a name cannot be: the address was made by something broken.
            if (byte == '/') byte = 0;
            at += 2;
        }
        if (!byte) {
            free(path);
            return NULL;
        }
        *out++ = byte;
    }
    *out = 0;
    return path;
}

void free_name(int directory, const char *name, char out[256]) {
    size_t length = strlen(name);
    // The extension starts at the last dot, not at the start of the name and with no space after it; `.tar` goes with it.
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name || !dot[1] || strchr(dot, ' ')) dot = name + length;
    else if (dot - name > 4 && !strncasecmp(dot - 4, ".tar", 4)) dot -= 4;
    size_t stem = dot - name;

    struct stat status;
    memcpy(out, name, length + 1);
    for (unsigned number = 2; !fstatat(directory, out, &status, AT_SYMLINK_NOFOLLOW); number++) {
        char suffix[16];
        size_t digits = snprintf(suffix, sizeof suffix, " %u", number);
        size_t extension = length - stem, keep = stem;
        // An extension that leaves no room for a name is part of the name.
        if (extension + digits >= NAME_BYTES) keep = length, extension = 0;
        if (keep > NAME_BYTES - extension - digits) keep = NAME_BYTES - extension - digits;
        while (keep < length && (name[keep] & 0xc0) == 0x80) keep--; // not in the middle of a character
        snprintf(out, 256, "%.*s%s%.*s", (int)keep, name, suffix, (int)extension, name + length - extension);
    }
}
