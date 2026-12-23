#include "engine.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

bool hypr_request(const char *request, char *reply, size_t size) {
    if (reply && size) *reply = 0;
    const char *runtime = getenv("XDG_RUNTIME_DIR"), *signature = getenv("HYPRLAND_INSTANCE_SIGNATURE");
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (!runtime || !signature ||
        snprintf(address.sun_path, sizeof address.sun_path, "%s/hypr/%s/.socket.sock", runtime, signature) >=
            (int)sizeof address.sun_path)
        return false;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    // Hyprland answers in well under a millisecond. The limit only keeps a hung one from hanging the engine.
    struct timeval limit = {.tv_usec = 200000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof limit);
    size_t length = strlen(request), used = 0;
    bool ok = !connect(fd, (struct sockaddr *)&address, sizeof address) && write(fd, request, length) == (ssize_t)length;
    char rest[256];
    while (ok) {
        bool keep = reply && used + 1 < size;
        ssize_t got = keep ? read(fd, reply + used, size - 1 - used) : read(fd, rest, sizeof rest);
        if (got < 0) ok = false;
        if (got <= 0) break;
        if (keep) reply[used += got] = 0;
    }
    close(fd);
    return ok;
}

static bool accepted(const char *prefix, const char *dispatcher, const char *suffix) {
    char request[256], reply[64];
    snprintf(request, sizeof request, "%s%s%s", prefix, dispatcher, suffix);
    return hypr_request(request, reply, sizeof reply) && !strncmp(reply, "ok", 2);
}

bool hypr_dispatch(const char *lua, const char *legacy) {
    static bool legacy_syntax;
    if (!legacy_syntax && accepted("eval hl.dispatch(", lua, ")")) return true;
    if (!accepted("dispatch ", legacy, "")) return false;
    legacy_syntax = true;
    return true;
}
