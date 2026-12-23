#include "engine.h"

#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { HEADER = 9, MAX_PAYLOAD = 32 << 20 };

struct outgoing {
    struct outgoing *next;
    size_t size;
    uint8_t bytes[];
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t filled = PTHREAD_COND_INITIALIZER;
static struct outgoing *first, **last = &first;

static uint8_t *input;
static size_t input_size, input_room;

bool wire_read(void (*handle)(const struct message *)) {
    if (input_room - input_size < 65536) {
        input_room = input_room ? input_room * 2 : 1 << 18;
        if (!(input = realloc(input, input_room))) die("out of memory");
    }
    ssize_t got = read(STDIN_FILENO, input + input_size, input_room - input_size);
    if (got < 0) return errno == EINTR || errno == EAGAIN;
    if (got == 0) return false;
    input_size += got;

    size_t start = 0;
    while (input_size - start >= HEADER) {
        const uint8_t *header = input + start;
        uint32_t size = get_u32(header);
        if (size > MAX_PAYLOAD) die("a message of %u bytes", size);
        if (input_size - start < HEADER + (size_t)size) break;
        handle(&(struct message){header[4], get_u32(header + 5), header + HEADER, size});
        start += HEADER + size;
    }
    input_size -= start;
    memmove(input, input + start, input_size);
    return true;
}

void wire_send(uint8_t type, uint32_t stream, const void *head, size_t head_size, const void *body, size_t body_size) {
    struct outgoing *item = malloc(sizeof *item + HEADER + head_size + body_size);
    if (!item) die("out of memory");
    item->next = NULL;
    item->size = HEADER + head_size + body_size;
    put_u32(item->bytes, head_size + body_size);
    item->bytes[4] = type;
    put_u32(item->bytes + 5, stream);
    if (head_size) memcpy(item->bytes + HEADER, head, head_size);
    if (body_size) memcpy(item->bytes + HEADER + head_size, body, body_size);
    pthread_mutex_lock(&lock);
    *last = item;
    last = &item->next;
    pthread_cond_signal(&filled);
    pthread_mutex_unlock(&lock);
}

static void *write_queue(void *unused) {
    (void)unused;
    for (;;) {
        pthread_mutex_lock(&lock);
        while (!first) pthread_cond_wait(&filled, &lock);
        struct outgoing *item = first;
        if (!(first = item->next)) last = &first;
        pthread_mutex_unlock(&lock);
        for (size_t done = 0; done < item->size;) {
            ssize_t wrote = write(STDOUT_FILENO, item->bytes + done, item->size - done);
            if (wrote > 0) done += wrote;
            // The Mac is gone. Its end of stdin closes too, and that ends the engine.
            else if (errno != EINTR) return NULL;
        }
        free(item);
    }
}

void wire_start(void) {
    pthread_t thread;
    if (pthread_create(&thread, NULL, write_queue, NULL)) die("cannot start the writer");
    pthread_detach(thread);
}
