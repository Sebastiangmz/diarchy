// What goes to the Mac. A thread for each transfer lists what is inside the folders and then reads file after file. It
// never follows a link, and it outlives its owner when a read holds it: then nothing more of it is sent.
#include "internal.h"

#include <dirent.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Records go out in `E`s of about DATA_PIECE bytes, so that the list does not hold up what matters to the hand.
enum { RECORD_ROOM = 284 };

struct source {
    uint32_t folder; // the number of the folder that holds it; 0: an item
    bool is_folder, executable;
    uint64_t size;
    int64_t modified_ns;
    char *name; // of an item its whole path
};

struct sending {
    uint32_t stream;
    pthread_mutex_t lock;
    pthread_cond_t confirmed; // an `A`, or the end
    atomic_bool stopped;      // by sending_free
    bool queued;              // `Y` and every `F` are on their way
    int owners;               // the caller and the thread
    uint64_t sent, arrived;   // bytes of `D`
    char *uris;
    struct source *entries; // entry n is entries[n - 1]
    uint32_t count, room, left_out;
    int folder; // open: that of the last file read
    uint32_t folder_number;
};

static void release(struct sending *sending) {
    pthread_mutex_lock(&sending->lock);
    bool last = !--sending->owners;
    pthread_mutex_unlock(&sending->lock);
    if (!last) return;
    for (uint32_t i = 0; i < sending->count; i++) free(sending->entries[i].name);
    free(sending->entries);
    free(sending->uris);
    if (sending->folder >= 0) close(sending->folder);
    pthread_cond_destroy(&sending->confirmed);
    pthread_mutex_destroy(&sending->lock);
    free(sending);
}

// Takes over `name`.
static void add_source(struct sending *sending, uint32_t folder, char *name, const struct stat *status) {
    if (sending->count == sending->room) {
        sending->room = sending->room ? 2 * sending->room : 16;
        sending->entries = realloc(sending->entries, sending->room * sizeof *sending->entries);
        if (!sending->entries) die("out of memory");
    }
    if (!name) die("out of memory");
    sending->entries[sending->count++] = (struct source){
        .folder = folder,
        .is_folder = S_ISDIR(status->st_mode),
        .executable = !S_ISDIR(status->st_mode) && status->st_mode & 0111,
        .size = S_ISDIR(status->st_mode) ? 0 : status->st_size,
        .modified_ns = status->st_mtim.tv_sec * 1000000000LL + status->st_mtim.tv_nsec,
        .name = name,
    };
}

static size_t record(const struct sending *sending, uint32_t number, uint8_t *out) {
    const struct source *source = &sending->entries[number - 1];
    struct entry entry = {
        .number = number,
        .folder = source->folder,
        .is_folder = source->is_folder,
        .executable = source->executable,
        .size = source->size,
        .modified_ns = source->modified_ns,
    };
    strcpy(entry.name, source->folder ? source->name : strrchr(source->name, '/') + 1);
    return entry_write(&entry, out);
}

// Opens an entry below its item, one name at a time and following no link.
static int open_source(const struct sending *sending, uint32_t number, int flags) {
    const struct source *source = &sending->entries[number - 1];
    flags |= O_NOFOLLOW | O_CLOEXEC;
    if (!source->folder) return open(source->name, flags);
    int folder = open_source(sending, source->folder, O_RDONLY | O_DIRECTORY);
    if (folder < 0) return -1;
    int opened = openat(folder, source->name, flags);
    close(folder);
    return opened;
}

// Nothing more leaves once the owner let go. `last`: with this message everything is on its way.
static void send_message(struct sending *sending, uint8_t type, const void *head, size_t head_size, const void *body,
                         size_t body_size, bool last) {
    pthread_mutex_lock(&sending->lock);
    if (!sending->stopped) {
        wire_send(type, sending->stream, head, head_size, body, body_size);
        if (type == 'D') sending->sent += body_size;
        if (last) sending->queued = true;
    }
    pthread_mutex_unlock(&sending->lock);
}

// ---------------------------------------------------------------- the thread

// The list, a level at a time, so that a folder comes before what it holds. It ends one entry past the limit.
static void walk(struct sending *sending, uint8_t *list) {
    size_t size = 0;
    for (uint32_t number = 1; number <= sending->count && sending->count <= MAX_ENTRIES && !sending->stopped; number++) {
        if (!sending->entries[number - 1].is_folder) continue;
        int descriptor = open_source(sending, number, O_RDONLY | O_DIRECTORY);
        DIR *folder = descriptor < 0 ? NULL : fdopendir(descriptor);
        if (!folder) { // it arrives empty, and the user has to hear of it
            if (descriptor >= 0) close(descriptor);
            sending->left_out++;
            continue;
        }
        for (struct dirent *found; sending->count <= MAX_ENTRIES && !sending->stopped && (found = readdir(folder));) {
            const char *name = found->d_name;
            if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
            struct stat status;
            if (!name_is_valid(name, strlen(name)) || fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) ||
                !(S_ISREG(status.st_mode) || S_ISDIR(status.st_mode))) {
                sending->left_out++;
                continue;
            }
            add_source(sending, number, strdup(name), &status);
            size += record(sending, sending->count, list + size);
            if (size >= DATA_PIECE) {
                send_message(sending, 'E', list, size, NULL, 0, false);
                size = 0;
            }
        }
        closedir(folder);
    }
    if (size) send_message(sending, 'E', list, size, NULL, 0, false);
}

// Waits until `piece` more bytes may be on the way. False when the sending is over.
static bool wait_for_window(struct sending *sending, size_t piece) {
    pthread_mutex_lock(&sending->lock);
    while (!sending->stopped && sending->sent + piece > sending->arrived + WINDOW)
        pthread_cond_wait(&sending->confirmed, &sending->lock);
    bool going = !sending->stopped;
    pthread_mutex_unlock(&sending->lock);
    return going;
}

static bool unchanged(int file, const struct source *source) {
    struct stat status;
    return !fstat(file, &status) && S_ISREG(status.st_mode) && (uint64_t)status.st_size == source->size &&
           status.st_mtim.tv_sec * 1000000000LL + status.st_mtim.tv_nsec == source->modified_ns;
}

static bool read_piece(int file, uint8_t *into, size_t size, uint64_t offset) {
    for (size_t done = 0; done < size;) {
        ssize_t got = pread(file, into + done, size - done, offset + done);
        if (got <= 0) return false;
        done += got;
    }
    return true;
}

static void send_file(struct sending *sending, uint32_t number, uint8_t *buffer, bool last) {
    const struct source *source = &sending->entries[number - 1];
    // A FIFO that took the file's place must not hold the thread.
    int flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, file;
    if (!source->folder) {
        file = open(source->name, flags);
    } else {
        if (sending->folder_number != source->folder) {
            if (sending->folder >= 0) close(sending->folder);
            sending->folder = open_source(sending, source->folder, O_RDONLY | O_DIRECTORY);
            sending->folder_number = source->folder;
        }
        file = openat(sending->folder, source->name, flags);
    }
    bool whole = file >= 0 && unchanged(file, source);
    uint8_t head[12];
    put_u32(head, number);
    for (uint64_t offset = 0; whole && offset < source->size;) {
        size_t piece = source->size - offset < DATA_PIECE ? source->size - offset : DATA_PIECE;
        if (!wait_for_window(sending, piece)) break;
        whole = read_piece(file, buffer, piece, offset);
        if (!whole) break;
        put_u64(head + 4, offset);
        send_message(sending, 'D', head, sizeof head, buffer, piece, false);
        offset += piece;
    }
    whole = whole && unchanged(file, source); // or it changed while it was read
    if (file >= 0) close(file);
    head[4] = whole;
    send_message(sending, 'F', head, 5, NULL, 0, last);
}

static void *read_files(void *data) {
    struct sending *sending = data;
    uint8_t *buffer = malloc(DATA_PIECE + RECORD_ROOM); // for the records and then for the data
    if (!buffer) die("out of memory");
    walk(sending, buffer);
    // With more than may be sent, the sink refuses what it has and ends the transfer.
    if (sending->count <= MAX_ENTRIES) {
        uint64_t bytes = 0;
        uint32_t last = 0;
        for (uint32_t number = 1; number <= sending->count; number++) {
            bytes += sending->entries[number - 1].size;
            if (!sending->entries[number - 1].is_folder) last = number;
        }
        uint8_t listed[16];
        put_u32(listed, sending->count);
        put_u64(listed + 4, bytes);
        put_u32(listed + 12, sending->left_out);
        send_message(sending, 'Y', listed, sizeof listed, NULL, 0, !last);
        for (uint32_t number = 1; number <= last && !sending->stopped; number++) {
            if (!sending->entries[number - 1].is_folder) send_file(sending, number, buffer, number == last);
        }
    }
    free(buffer);
    release(sending);
    return NULL;
}

// ---------------------------------------------------------------- the owner

// Adds the item of one line of the list, if it can be sent.
static bool add_item(struct sending *sending, const char *uri, size_t size) {
    char *path = path_of(uri, size);
    if (!path) return false;
    for (size_t end = strlen(path); end > 1 && path[end - 1] == '/';) path[--end] = 0;
    const char *name = strrchr(path, '/') + 1;
    struct stat status;
    if (!name_is_valid(name, strlen(name)) || store_lstat(path, &status) ||
        !(S_ISREG(status.st_mode) || S_ISDIR(status.st_mode))) {
        free(path);
        return false;
    }
    add_source(sending, 0, path, &status);
    return true;
}

struct sending *sending_new(uint32_t stream, const char *uris, size_t size, bool carry, const char **reason) {
    struct sending *sending = calloc(1, sizeof *sending);
    if (!sending || !(sending->uris = strndup(uris, size))) die("out of memory");
    sending->stream = stream;
    sending->folder = -1;
    sending->owners = 1;
    pthread_mutex_init(&sending->lock, NULL);
    pthread_cond_init(&sending->confirmed, NULL);

    for (const char *line = uris, *end = uris + size; line < end && sending->count <= MAX_ITEMS;) {
        const char *next = memchr(line, '\n', end - line);
        size_t length = (next ? next : end) - line;
        if (length && line[length - 1] == '\r') length--;
        if (length && line[0] != '#' && !add_item(sending, line, length)) sending->left_out++;
        line = next ? next + 1 : end;
    }
    if (!sending->count || sending->count > MAX_ITEMS) {
        *reason = sending->count ? "Too many items: at most 1000 at once"
                                 : "Nothing here can be sent: links and special files stay behind";
        release(sending);
        return NULL;
    }

    uint8_t *offer = malloc(1 + (size_t)sending->count * RECORD_ROOM);
    if (!offer) die("out of memory");
    offer[0] = carry ? 0 : 1;
    size_t length = 1;
    for (uint32_t number = 1; number <= sending->count; number++) length += record(sending, number, offer + length);
    wire_send('O', stream, offer, length, NULL, 0);
    free(offer);

    pthread_t thread;
    sending->owners = 2;
    if (pthread_create(&thread, NULL, read_files, sending)) die("cannot start reading files");
    pthread_detach(thread);
    return sending;
}

bool sending_arrived(struct sending *sending, uint64_t bytes) {
    pthread_mutex_lock(&sending->lock);
    if (bytes > sending->arrived) sending->arrived = bytes;
    bool done = sending->queued && bytes == sending->sent;
    pthread_cond_signal(&sending->confirmed);
    pthread_mutex_unlock(&sending->lock);
    return done;
}

const char *sending_uris(const struct sending *sending) { return sending->uris; }

void sending_free(struct sending *sending) {
    pthread_mutex_lock(&sending->lock);
    sending->stopped = true;
    pthread_cond_signal(&sending->confirmed);
    pthread_mutex_unlock(&sending->lock);
    release(sending);
}
