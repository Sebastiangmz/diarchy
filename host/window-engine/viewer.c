// A Mac window on the Host.
#include "engine.h"

static void viewer_message(void *self, const struct message *message) { (void)self, (void)message; }
static void viewer_destroy(void *self) { (void)self; }
const struct stream_kind viewer_kind = {viewer_message, viewer_destroy};

void *viewer_open(uint32_t stream, const struct message *message, const char **reason) {
    (void)stream, (void)message;
    *reason = "not built yet";
    return NULL;
}
