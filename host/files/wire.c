#include "daemon.h"

#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

enum { HEADER = 9 };

struct outgoing {
    struct outgoing *next;
    size_t size;
    uint8_t bytes[];
};

struct queue {
    struct outgoing *first, **last;
};

// `D` and `F` wait behind everything else, so a message that matters to the hand overtakes the files. They share a queue
// because an `F` that overtook its data would call half a file complete.
static struct queue urgent = {NULL, &urgent.first}, data = {NULL, &data.first};
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int channel = -1;
static bool writing; // the writer uses `channel` outside the lock

static uint8_t *input;
static size_t input_size, input_room;

static void append(struct queue *queue, struct outgoing *item) {
    item->next = NULL;
    *queue->last = item;
    queue->last = &item->next;
}

static struct outgoing *take(struct queue *queue) {
    struct outgoing *item = queue->first;
    if (item && !(queue->first = item->next)) queue->last = &queue->first;
    return item;
}

// Throws away what waits in `queue` for `stream`, or everything with stream 0.
static void purge(struct queue *queue, uint32_t stream) {
    struct outgoing **at = &queue->first;
    while (*at) {
        struct outgoing *item = *at;
        if (stream && get_u32(item->bytes + 5) != stream) {
            at = &item->next;
            continue;
        }
        *at = item->next;
        free(item);
    }
    queue->last = at;
}

void wire_send(uint8_t type, uint32_t stream, const void *head, size_t head_size, const void *body, size_t body_size) {
    if (head_size + body_size > MAX_PAYLOAD) die("a message of %zu bytes", head_size + body_size);
    struct outgoing *item = malloc(sizeof *item + HEADER + head_size + body_size);
    if (!item) die("out of memory");
    item->size = HEADER + head_size + body_size;
    put_u32(item->bytes, head_size + body_size);
    item->bytes[4] = type;
    put_u32(item->bytes + 5, stream);
    if (head_size) memcpy(item->bytes + HEADER, head, head_size);
    if (body_size) memcpy(item->bytes + HEADER + head_size, body, body_size);

    pthread_mutex_lock(&lock);
    if (channel < 0) {
        free(item);
    } else {
        // The transfer is over: its data is of no use to anyone.
        if (type == 'X' && stream) purge(&data, stream);
        append(type == 'D' || type == 'F' ? &data : &urgent, item);
        pthread_cond_broadcast(&changed);
    }
    pthread_mutex_unlock(&lock);
}

static void *write_queues(void *unused) {
    (void)unused;
    pthread_mutex_lock(&lock);
    for (;;) {
        struct outgoing *item = channel < 0 ? NULL : take(urgent.first ? &urgent : &data);
        if (!item) {
            pthread_cond_wait(&changed, &lock);
            continue;
        }
        int fd = channel;
        writing = true;
        pthread_mutex_unlock(&lock);
        for (size_t done = 0; done < item->size;) {
            ssize_t wrote = write(fd, item->bytes + done, item->size - done);
            if (wrote > 0) done += wrote;
            // The channel is gone. Reading it tells the main thread.
            else if (errno != EINTR) break;
        }
        free(item);
        pthread_mutex_lock(&lock);
        writing = false;
        pthread_cond_broadcast(&changed);
    }
    return NULL;
}

void wire_start(void) {
    pthread_t thread;
    if (pthread_create(&thread, NULL, write_queues, NULL)) die("cannot start the writer");
    pthread_detach(thread);
}

void wire_attach(int fd) {
    pthread_mutex_lock(&lock);
    channel = fd;
    pthread_mutex_unlock(&lock);
    input_size = 0;
}

void wire_detach(void) {
    pthread_mutex_lock(&lock);
    int fd = channel;
    channel = -1;
    if (fd >= 0) shutdown(fd, SHUT_RDWR); // ends a write that waits for a peer which no longer reads
    while (writing) pthread_cond_wait(&changed, &lock);
    purge(&urgent, 0);
    purge(&data, 0);
    pthread_mutex_unlock(&lock);
    if (fd >= 0) close(fd);
}

bool wire_read(void (*handle)(const struct message *message)) {
    if (input_room - input_size < 1 << 16) {
        input_room = input_room ? input_room * 2 : 1 << 18;
        if (!(input = realloc(input, input_room))) die("out of memory");
    }
    ssize_t got = recv(channel, input + input_size, input_room - input_size, MSG_DONTWAIT);
    if (got < 0) return errno == EINTR || errno == EAGAIN;
    if (got == 0) return false;
    input_size += got;

    size_t start = 0;
    while (input_size - start >= HEADER) {
        const uint8_t *header = input + start;
        uint32_t size = get_u32(header);
        if (size > MAX_PAYLOAD) return false;
        if (input_size - start < HEADER + (size_t)size) break;
        handle(&(struct message){header[4], get_u32(header + 5), header + HEADER, size});
        start += HEADER + size;
    }
    input_size -= start;
    memmove(input, input + start, input_size);
    return true;
}
