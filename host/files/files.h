// Contracts between the parts of diarchy-files, the Host's side of dragging files. What travels is section 5 of
// docs/superpowers/specs/2026-12-23-file-drag-design.md; what each part does is sections 6 and 7.
//
// Threads: the main thread runs Wayland, the socket, the timers and transfers.c. FUSE answers in threads of its own and one
// thread per `sending` reads files. Only what says "any thread" may be called from those.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define FILES_PROTOCOL 1
#define LENGTH(array) (sizeof(array) / sizeof *(array))

enum {
    MAX_PAYLOAD = 1 << 20,
    DATA_PIECE = 64 << 10,        // bytes of a file in one `D`
    WINDOW = 2 << 20,             // bytes on the way that `A` did not confirm
    CONFIRM_EVERY = 256 << 10,
    MAX_ITEMS = 1000,
    MAX_ENTRIES = 100000,
    KEEP_FREE = 512 << 20,        // bytes that stay free on the disk
    KEEP_HOURS = 24,
};

// ---------------------------------------------------------------- main.c

// One line on stderr. Never a name, a path or any content. Any thread.
void note(const char *format, ...) __attribute__((format(printf, 1, 2)));
// `note`, then the service ends: the mount goes, transfers fail.
_Noreturn void die(const char *format, ...) __attribute__((format(printf, 1, 2)));
int64_t now_ms(void); // monotonic. Any thread

struct timer {
    void (*fire)(void *data);
    void *data;
    int64_t due_ms; // 0: stopped
    struct timer *next;
};
void timer_start(struct timer *timer, int delay_ms); // again when it already runs
void timer_stop(struct timer *timer);                // before its memory goes away

// Runs `call(data)` on the main thread soon. Any thread.
void on_main(void (*call)(void *data), void *data);

// ---------------------------------------------------------------- wire.c

struct message {
    uint8_t type;
    uint32_t stream;
    const uint8_t *data; // valid until the handler returns
    uint32_t size;
};
// Queues a message for the Mac; the memory is copied. Without a channel it is thrown away. Any thread.
void wire_send(uint8_t type, uint32_t stream, const void *head, size_t head_size, const void *body, size_t body_size);

static inline uint16_t get_u16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static inline uint32_t get_u32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static inline uint64_t get_u64(const uint8_t *p) { return (uint64_t)get_u32(p) << 32 | get_u32(p + 4); }
static inline void put_u16(uint8_t *p, uint16_t v) { p[0] = v >> 8, p[1] = v; }
static inline void put_u32(uint8_t *p, uint32_t v) { put_u16(p, v >> 16), put_u16(p + 2, v); }
static inline void put_u64(uint8_t *p, uint64_t v) { put_u32(p, v >> 32), put_u32(p + 4, v); }

// ---------------------------------------------------------------- names.c

struct entry {
    uint32_t number, folder; // `folder` 0: an item
    bool is_folder, executable;
    uint64_t size;
    int64_t modified_ns;
    char name[256]; // terminated; a name has at most 255 bytes
};
// Reads the entry record at `*at` and moves it on. False when it is cut off or its name is not one: empty, `.`, `..`, too
// long, not UTF-8, or with a `/` or a zero byte.
bool entry_read(const uint8_t **at, const uint8_t *end, struct entry *out);
// Writes the record; `room` must be 284 bytes. Returns its length.
size_t entry_write(const struct entry *entry, uint8_t *out);
// The `file://` address of an absolute path, percent-encoded. Allocated.
char *uri_of(const char *path);
// The absolute path of a `file://` address without a host, with `localhost` or with the name of this one. Allocated, or
// NULL for anything else.
char *path_of(const char *uri, size_t size);
// A name in `directory` (an open descriptor) that does not exist: `name`, then `name 2`, `name 3`, before the extension.
void free_name(int directory, const char *name, char out[256]);

// ---------------------------------------------------------------- store.c, mount.c: what arrives from the Mac

// Empties what an earlier run left and mounts ~/.cache/diarchy/files. False with a reason for the user.
bool store_start(const char **reason);
void store_stop(void);

struct arrival;
// A transfer from the Mac: `offer` is its `O`. The items exist in the mount when this returns. `to_drop`: for
// ~/Drop/from-mac and not for the mount. NULL with a reason for the user on failure.
struct arrival *arrival_new(const struct message *offer, bool to_drop, const char **reason);
// `E`, `Y`, `D` and `F`. False with a reason for the user when the transfer cannot go on (space, broken peer, a file that
// the Mac could not read); then call `arrival_fail`.
bool arrival_message(struct arrival *arrival, const struct message *message, const char **reason);
uint64_t arrival_taken(const struct arrival *arrival);  // bytes of data so far, for `A`
bool arrival_complete(const struct arrival *arrival);   // everything listed is there
uint32_t arrival_left_out(const struct arrival *arrival);
// `text/uri-list` with the items' addresses in the mount. Valid as long as the arrival.
const char *arrival_uris(const struct arrival *arrival);
// From now on for ~/Drop/from-mac: moved there under free names when it is complete, or at once when it already is.
bool arrival_to_drop(struct arrival *arrival, const char **reason);
void arrival_fail(struct arrival *arrival);    // waiting reads answer EIO; what is complete stays readable
void arrival_keep(struct arrival *arrival);    // dropped: goes KEEP_HOURS from now. Data may still arrive
void arrival_discard(struct arrival *arrival); // goes now, from the mount and the disk. The pointer is invalid after it

// ---------------------------------------------------------------- reader.c: what goes to the Mac

struct sending;
// Looks at each item of the list, sends `O`, and starts a thread for `E`, `Y`, `D` and `F`. NULL with a reason for the user
// when nothing in the list can be sent.
struct sending *sending_new(uint32_t stream, const char *uris, size_t size, bool carry, const char **reason);
// An `A`. True when everything was queued and `bytes` is all the data that was sent for it: what `D` carried, which is less
// than `Y` announced when a file could not be read. The sending stays, because its list may still be needed.
bool sending_arrived(struct sending *sending, uint64_t bytes);
// Its list, to give the originals back to a drag. Valid as long as the sending.
const char *sending_uris(const struct sending *sending);
void sending_free(struct sending *sending); // stops it when it still runs

// ---------------------------------------------------------------- desk.c: Wayland

enum edge { EDGE_LEFT, EDGE_RIGHT, EDGE_TOP, EDGE_BOTTOM }; // as in `K`
enum reach { REACH_NONE, REACH_MIDDLE, REACH_WHOLE };

void desk_start(void);          // dies without a compositor or a protocol that it needs
int desk_descriptor(void);      // to poll
void desk_read(void);           // when the descriptor is ready
void desk_flush(void);          // before each poll
// How much of the edge takes files.
void desk_edge(enum edge edge, enum reach reach);
// Starts a drag of `uris` for a transfer. A drag that hangs on the pointer already is ended first.
void desk_drag(uint32_t stream, const char *uris);
void desk_picture(uint32_t stream, const struct message *picture); // an `I`
void desk_end_drag(uint32_t stream);                               // without a drop. Nothing when it is over
bool desk_dragging(uint32_t stream);
bool desk_locked(void); // asks Hyprland

// ---------------------------------------------------------------- transfers.c: the decisions of section 6

void transfers_connected(void);                          // a Mac greeted
void transfers_lost(void);                               // its channel is over
void transfers_message(const struct message *message);   // everything but `H`, `P` and `p`

// Called by desk.c.
void edge_reached(const char *uris, size_t size); // a drag of files hangs on the edge, and this is its list
void edge_reached_back(uint32_t stream);          // a drag that `desk_drag` started is back at the edge
void edge_left(void);                             // it went away from the edge, still held
void edge_released(void);                         // it was let go on the edge and is over
void drag_dropped(uint32_t stream);               // a program took the files
void drag_cancelled(uint32_t stream);             // let go where nothing takes files, or ended by Hyprland
