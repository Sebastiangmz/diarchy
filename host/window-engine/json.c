#include "engine.h"

#include <stdlib.h>
#include <string.h>

struct text {
    const char *at, *end;
};

static void skip_space(struct text *t) {
    while (t->at < t->end && strchr(" \t\r\n", *t->at)) t->at++;
}

static bool take(struct text *t, char c) {
    skip_space(t);
    if (t->at >= t->end || *t->at != c) return false;
    t->at++;
    return true;
}

static int hex4(struct text *t) {
    int value = 0;
    for (int i = 0; i < 4; i++) {
        if (t->at >= t->end) return -1;
        const char *digits = "0123456789abcdef", *digit = strchr(digits, *t->at++ | 0x20);
        if (!digit) return -1;
        value = value << 4 | (int)(digit - digits);
    }
    return value;
}

static size_t utf8(uint32_t c, char out[4]) {
    if (c < 0x80) return out[0] = c, 1;
    if (c < 0x800) return out[0] = 0xC0 | c >> 6, out[1] = 0x80 | (c & 63), 2;
    if (c < 0x10000) return out[0] = 0xE0 | c >> 12, out[1] = 0x80 | (c >> 6 & 63), out[2] = 0x80 | (c & 63), 3;
    return out[0] = 0xF0 | c >> 18, out[1] = 0x80 | (c >> 12 & 63), out[2] = 0x80 | (c >> 6 & 63), out[3] = 0x80 | (c & 63), 4;
}

// Reads a string after its opening quote. `out` may be NULL.
static bool read_string(struct text *t, char *out, size_t size) {
    size_t used = 0;
    bool full = false;
    while (t->at < t->end && *t->at != '"') {
        char piece[4];
        size_t length = 1;
        piece[0] = *t->at++;
        if (piece[0] == '\\') {
            if (t->at >= t->end) return false;
            char escape = *t->at++;
            const char *plain = strchr("n\nt\tr\rb\bf\f", escape);
            if (escape == 'u') {
                int unit = hex4(t);
                if (unit < 0) return false;
                uint32_t c = unit;
                if (c >> 10 == 0x36 && t->end - t->at >= 6 && t->at[0] == '\\' && t->at[1] == 'u') {
                    t->at += 2;
                    int low = hex4(t);
                    if (low < 0) return false;
                    c = 0x10000 + ((c & 0x3FF) << 10 | (low & 0x3FF));
                }
                length = utf8(c, piece);
            } else {
                piece[0] = plain && escape >= 'a' ? plain[1] : escape;
            }
        } else {
            while (t->at < t->end && (*t->at & 0xC0) == 0x80 && length < 4) piece[length++] = *t->at++;
        }
        if (!out || full) continue;
        if (used + length >= size) {
            full = true;
            continue;
        }
        memcpy(out + used, piece, length);
        used += length;
    }
    if (out && size) out[used] = 0;
    return take(t, '"');
}

static bool skip_value(struct text *t) {
    skip_space(t);
    int depth = 0;
    do {
        if (t->at >= t->end) return false;
        char c = *t->at++;
        if (c == '"') {
            if (!read_string(t, NULL, 0)) return false;
        } else if (c == '{' || c == '[') {
            depth++;
        } else if (c == '}' || c == ']') {
            depth--;
        } else if (!depth) {
            while (t->at < t->end && !strchr(",}] \t\r\n", *t->at)) t->at++;
        }
    } while (depth > 0);
    return true;
}

// Moves to the value of `name`.
static bool find(const struct message *message, const char *name, struct text *t) {
    *t = (struct text){(const char *)message->data, (const char *)message->data + message->size};
    if (!take(t, '{')) return false;
    while (take(t, '"')) {
        char key[64];
        if (!read_string(t, key, sizeof key) || !take(t, ':')) return false;
        if (!strcmp(key, name)) return skip_space(t), t->at < t->end;
        if (!skip_value(t) || !take(t, ',')) return false;
    }
    return false;
}

bool json_string(const struct message *message, const char *name, char *out, size_t size) {
    struct text t;
    return find(message, name, &t) && take(&t, '"') && read_string(&t, out, size);
}

bool json_int(const struct message *message, const char *name, int *out) {
    struct text t;
    char number[24];
    size_t length = 0;
    if (!find(message, name, &t)) return false;
    while (t.at < t.end && length + 1 < sizeof number && strchr("-0123456789", *t.at)) number[length++] = *t.at++;
    number[length] = 0;
    char *end;
    long value = strtol(number, &end, 10);
    if (!length || *end || value != (int)value) return false;
    *out = value;
    return true;
}

static bool read_number(struct text *t, double *out) {
    char number[32];
    size_t length = 0;
    skip_space(t);
    while (t->at < t->end && length + 1 < sizeof number && *t->at && strchr("+-.0123456789eE", *t->at))
        number[length++] = *t->at++;
    number[length] = 0;
    char *end;
    double value = strtod(number, &end);
    if (!length || *end) return false;
    *out = value;
    return true;
}

bool json_number(const struct message *message, const char *name, double *out) {
    struct text t;
    return find(message, name, &t) && read_number(&t, out);
}

bool json_pair(const struct message *message, const char *name, int *first, int *second) {
    struct text t;
    double a, b;
    if (!find(message, name, &t) || !take(&t, '[') || !read_number(&t, &a) || !take(&t, ',') || !read_number(&t, &b))
        return false;
    *first = a, *second = b;
    return true;
}

bool json_bool(const struct message *message, const char *name, bool *out) {
    struct text t;
    if (!find(message, name, &t)) return false;
    if (t.end - t.at >= 4 && !memcmp(t.at, "true", 4)) return *out = true, true;
    if (t.end - t.at >= 5 && !memcmp(t.at, "false", 5)) return *out = false, true;
    return false;
}

size_t json_quote(const char *text, char *out, size_t size) {
    size_t used = 0;
    out[used++] = '"';
    for (const char *c = text; *c && used + 8 < size; c++) {
        if (*c == '"' || *c == '\\') out[used++] = '\\', out[used++] = *c;
        else if ((unsigned char)*c >= 0x20) out[used++] = *c;
    }
    out[used++] = '"';
    out[used] = 0;
    return used;
}
