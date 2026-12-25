// What arrives from the Mac: each transfer a tree in memory and on the disk, under one lock. The main thread is the only
// one that changes a tree; it takes the lock to do so, and the threads of the mount take it to look.
#include "internal.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>

enum {
    WAIT_MS = 50,      // how soon a waiting call notices that it was interrupted
    DEPTH = 512,       // folders in folders; a path on the Mac has at most 1024 bytes
    PIECE_HEAD = 12,   // of a `D`: entry and offset
};
#define STAGE ".diarchy-arriving-" // the hidden folders in ~/Drop/from-mac
#define BROKEN "The Mac sent something that is not a list of files"
#define NO_SPACE "Not enough space on the host: 512 MB must stay free"

struct node {
    uint32_t number, parent;    // `parent` is an index; that of an item is 0, the root
    uint32_t first, last, next; // what a folder holds, as indices; 0 ends the list
    uint16_t depth;
    bool is_folder, executable, done; // `done`: the file is complete
    uint64_t size, have;
    int64_t modified_ns;
    char *name; // as on the disk
};

struct slot {
    uint32_t hash, node; // node 0: empty, the root is in no table
};

struct table {
    struct slot *slots;
    size_t mask, used;
};

struct arrival {
    struct arrival *next;
    uint32_t id;   // the name of its folder in the mount and in the store
    int directory; // the folder on the disk that holds the items
    char *place;   // its path
    bool to_drop, listed, failed, moved;
    uint32_t left_out, unfinished; // files whose `F` did not come
    uint64_t total, taken;         // bytes of the files listed and received
    struct node *nodes;            // [0] is the root, the rest in the order of arrival
    size_t count, room;
    struct table numbers, names;
    int writing, folder; // open: the file of the last `D` and the folder of the last new entry
    uint32_t writing_node, folder_node;
    char *uris;
    struct timer timer;
};

struct open_file {
    uint32_t id, node;
    int descriptor;
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed; // more bytes, the complete list, or an end
static struct arrival *arrivals;
static uint32_t last_id;
static char *mount_path, *data_path, *drop_path;
static time_t started;

static void *allocate(size_t size) {
    void *memory = calloc(1, size);
    if (!memory) die("out of memory");
    return memory;
}

__attribute__((format(printf, 1, 2))) static char *format(const char *pattern, ...) {
    char *text;
    va_list arguments;
    va_start(arguments, pattern);
    if (vasprintf(&text, pattern, arguments) < 0) die("out of memory");
    va_end(arguments);
    return text;
}

static uint64_t add(uint64_t a, uint64_t b) { return a + b < a ? UINT64_MAX : a + b; }

static bool refuse(const char **reason, const char *why) {
    *reason = why;
    return false;
}

// ---------------------------------------------------------------- the tree

static uint32_t hash_number(uint32_t number) { return number * 2654435761u; }

static uint32_t hash_name(uint32_t parent, const char *name, size_t length) {
    uint32_t hash = 2166136261u ^ hash_number(parent);
    for (size_t i = 0; i < length; i++) hash = (hash ^ (uint8_t)name[i]) * 16777619u;
    return hash;
}

static void table_put(struct slot *slots, size_t mask, uint32_t hash, uint32_t node) {
    size_t i = hash & mask;
    while (slots[i].node) i = (i + 1) & mask;
    slots[i] = (struct slot){hash, node};
}

// Makes room for one more.
static void table_reserve(struct table *table) {
    if (table->slots && 2 * (table->used + 1) <= table->mask + 1) return;
    size_t size = table->slots ? 2 * (table->mask + 1) : 64;
    struct slot *slots = allocate(size * sizeof *slots), *old = table->slots;
    for (size_t i = 0; old && i <= table->mask; i++) {
        if (old[i].node) table_put(slots, size - 1, old[i].hash, old[i].node);
    }
    pthread_mutex_lock(&lock);
    table->slots = slots;
    table->mask = size - 1;
    pthread_mutex_unlock(&lock);
    free(old);
}

// The index of an entry, or 0.
static uint32_t find_number(const struct arrival *arrival, uint32_t number) {
    const struct table *table = &arrival->numbers;
    uint32_t hash = hash_number(number);
    for (size_t i = hash & table->mask; table->slots && table->slots[i].node; i = (i + 1) & table->mask) {
        if (arrival->nodes[table->slots[i].node].number == number) return table->slots[i].node;
    }
    return 0;
}

static uint32_t find_child(const struct arrival *arrival, uint32_t parent, const char *name, size_t length) {
    const struct table *table = &arrival->names;
    uint32_t hash = hash_name(parent, name, length);
    for (size_t i = hash & table->mask; table->slots && table->slots[i].node; i = (i + 1) & table->mask) {
        const struct node *node = &arrival->nodes[table->slots[i].node];
        if (table->slots[i].hash == hash && node->parent == parent && !strncmp(node->name, name, length) &&
            !node->name[length])
            return table->slots[i].node;
    }
    return 0;
}

// ---------------------------------------------------------------- the disk

// Everything on the disk is reached one name at a time below an open folder, and no link is followed.
static int open_folder(int root, const struct arrival *arrival, uint32_t node) {
    if (!node) return fcntl(root, F_DUPFD_CLOEXEC, 0);
    int parent = open_folder(root, arrival, arrival->nodes[node].parent);
    if (parent < 0) return -1;
    int folder = openat(parent, arrival->nodes[node].name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    close(parent);
    return folder;
}

static int open_entry(int root, const struct arrival *arrival, uint32_t node, int flags) {
    int parent = open_folder(root, arrival, arrival->nodes[node].parent);
    if (parent < 0) return -1;
    int file = openat(parent, arrival->nodes[node].name, flags | O_NOFOLLOW | O_CLOEXEC, 0600);
    close(parent);
    return file;
}

static void close_cached(struct arrival *arrival) {
    if (arrival->writing >= 0) close(arrival->writing);
    if (arrival->folder >= 0) close(arrival->folder);
    arrival->writing = arrival->folder = -1;
}

// The mode and time that a copy of the entry should have.
static void seal(int descriptor, const struct node *node) {
    int64_t seconds = node->modified_ns / 1000000000, rest = node->modified_ns % 1000000000;
    if (rest < 0) seconds--, rest += 1000000000;
    struct timespec times[2] = {{seconds, rest}, {seconds, rest}};
    fchmod(descriptor, node->is_folder || node->executable ? 0755 : 0644);
    futimens(descriptor, times);
}

static void remove_at(int parent, const char *name) {
    if (!unlinkat(parent, name, 0) || errno == ENOENT) return;
    int descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    DIR *folder = descriptor < 0 ? NULL : fdopendir(descriptor);
    if (folder) {
        for (struct dirent *entry; (entry = readdir(folder));) {
            if (strcmp(entry->d_name, ".") && strcmp(entry->d_name, "..")) remove_at(descriptor, entry->d_name);
        }
        closedir(folder);
    }
    unlinkat(parent, name, AT_REMOVEDIR);
}

// Whether what every transfer still expects fits, with 512 MB to spare.
static bool has_space(const struct arrival *subject) {
    uint64_t wanted = subject->total - subject->taken;
    for (const struct arrival *arrival = arrivals; arrival; arrival = arrival->next) {
        if (arrival != subject && !arrival->failed) wanted = add(wanted, arrival->total - arrival->taken);
    }
    struct statvfs disk;
    if (fstatvfs(subject->directory, &disk)) return true; // then a full disk shows when writing
    uint64_t available = (uint64_t)disk.f_bavail * disk.f_frsize;
    return available >= KEEP_FREE && wanted <= available - KEEP_FREE;
}

// A new hidden folder in ~/Drop/from-mac. Allocated, or NULL.
static char *make_stage(void) {
    char *drop = format("%s", drop_path), *slash = strrchr(drop, '/');
    *slash = 0;
    mkdir(drop, 0755);
    mkdir(drop_path, 0700);
    free(drop);
    char *stage = format("%s/" STAGE "XXXXXX", drop_path);
    if (mkdtemp(stage)) return stage;
    note("cannot make a folder in Drop: %s", strerror(errno));
    free(stage);
    return NULL;
}

// The items of a complete arrival leave their hidden folder, each under a free name.
static bool move_items(struct arrival *arrival, const char **reason) {
    int drop = open(drop_path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    bool moved = drop >= 0;
    for (uint32_t i = arrival->nodes[0].first; moved && i; i = arrival->nodes[i].next) {
        const char *item = arrival->nodes[i].name;
        char name[256];
        int result;
        do {
            free_name(drop, item, name);
            result = renameat2(arrival->directory, item, drop, name, RENAME_NOREPLACE);
        } while (result && errno == EEXIST);
        moved = !result;
    }
    if (!moved) note("cannot move into Drop: %s", strerror(errno));
    if (drop >= 0) close(drop);
    if (!moved) return refuse(reason, "The files could not be moved into Drop on the host");
    rmdir(arrival->place);
    arrival->moved = true;
    return true;
}

// Everything is there: the folders get their mode and time, the deepest first, and what is for Drop moves there.
static bool finish(struct arrival *arrival, const char **reason) {
    close_cached(arrival);
    for (size_t i = arrival->count - 1; i; i--) {
        if (!arrival->nodes[i].is_folder) continue;
        int folder = open_folder(arrival->directory, arrival, i);
        if (folder < 0) continue;
        seal(folder, &arrival->nodes[i]);
        close(folder);
    }
    return !arrival->to_drop || move_items(arrival, reason);
}

// Copies what is there of every entry below `into`, for a Drop on another file system.
static bool copy_tree(const struct arrival *arrival, int into) {
    static char buffer[DATA_PIECE];
    for (uint32_t i = 1; i < arrival->count; i++) {
        const struct node *node = &arrival->nodes[i];
        if (node->is_folder) {
            int parent = open_folder(into, arrival, node->parent);
            bool made = parent >= 0 && !mkdirat(parent, node->name, 0700);
            if (parent >= 0) close(parent);
            if (!made) return false;
            continue;
        }
        int from = open_entry(arrival->directory, arrival, i, O_RDONLY);
        int to = open_entry(into, arrival, i, O_WRONLY | O_CREAT | O_EXCL);
        uint64_t done = 0;
        while (from >= 0 && to >= 0 && done < node->have) {
            ssize_t got = read(from, buffer, sizeof buffer);
            if (got <= 0 || write(to, buffer, got) != got) break;
            done += got;
        }
        bool copied = from >= 0 && to >= 0 && done == node->have;
        if (copied && node->done) seal(to, node);
        if (from >= 0) close(from);
        if (to >= 0) close(to);
        if (!copied) return false;
    }
    return true;
}

// Takes an arrival out of the mount and puts what it has into a hidden folder of Drop.
static bool turn_to_drop(struct arrival *arrival, const char **reason) {
    char *stage = make_stage();
    if (!stage) return refuse(reason, "The host cannot write to its Drop folder");
    close_cached(arrival);
    pthread_mutex_lock(&lock);
    arrival->to_drop = true;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    if (rename(arrival->place, stage)) { // over the empty folder; the open descriptor moves with it
        int into = errno == EXDEV ? open(stage, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1;
        if (into < 0 || !copy_tree(arrival, into)) {
            note("cannot copy into Drop: %s", strerror(errno));
            if (into >= 0) close(into);
            remove_at(AT_FDCWD, stage);
            free(stage);
            return refuse(reason, "The files could not be moved into Drop on the host");
        }
        remove_at(AT_FDCWD, arrival->place);
        close(arrival->directory);
        arrival->directory = into;
    }
    free(arrival->place);
    arrival->place = stage;
    return true;
}

// ---------------------------------------------------------------- arrivals

// Adds one entry to the folder at `parent`, on the disk and then in the tree.
static bool add_node(struct arrival *arrival, const struct entry *entry, uint32_t parent, const char **reason) {
    if (!entry->number || find_number(arrival, entry->number)) return refuse(reason, BROKEN);
    if (arrival->count > MAX_ENTRIES) return refuse(reason, "Too many files: at most 100000 at once");
    uint16_t depth = arrival->nodes[parent].depth + 1;
    if (depth > DEPTH) return refuse(reason, "Folders are nested too deeply");

    if (arrival->folder < 0 || arrival->folder_node != parent) {
        if (arrival->folder >= 0) close(arrival->folder);
        arrival->folder = open_folder(arrival->directory, arrival, parent);
        arrival->folder_node = parent;
    }
    char name[256];
    strcpy(name, entry->name);
    int made;
    for (;;) {
        made = entry->is_folder ? mkdirat(arrival->folder, name, 0700)
                                : openat(arrival->folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (made >= 0 || errno != EEXIST) break;
        free_name(arrival->folder, entry->name, name); // two of the same name arrive side by side
    }
    if (made < 0) {
        note("cannot create an arriving file: %s", strerror(errno));
        return refuse(reason, errno == ENOSPC ? NO_SPACE : "The host could not create a file");
    }
    if (!entry->is_folder) close(made);

    struct node node = {
        .number = entry->number,
        .parent = parent,
        .depth = depth,
        .is_folder = entry->is_folder,
        .executable = entry->executable,
        .size = entry->is_folder ? 0 : entry->size,
        .modified_ns = entry->modified_ns,
        .name = strdup(name),
    };
    if (!node.name) die("out of memory");
    struct node *old = NULL, *nodes = arrival->nodes;
    if (arrival->count == arrival->room) {
        arrival->room *= 2;
        nodes = allocate(arrival->room * sizeof *nodes);
        memcpy(nodes, arrival->nodes, arrival->count * sizeof *nodes);
        old = arrival->nodes;
    }
    table_reserve(&arrival->numbers);
    table_reserve(&arrival->names);
    uint32_t index = arrival->count;

    pthread_mutex_lock(&lock);
    arrival->nodes = nodes;
    nodes[index] = node;
    if (nodes[parent].last) nodes[nodes[parent].last].next = index;
    else nodes[parent].first = index;
    nodes[parent].last = index;
    table_put(arrival->numbers.slots, arrival->numbers.mask, hash_number(node.number), index);
    table_put(arrival->names.slots, arrival->names.mask, hash_name(parent, name, strlen(name)), index);
    arrival->numbers.used++;
    arrival->names.used++;
    arrival->count++;
    pthread_mutex_unlock(&lock);
    free(old);

    arrival->total = add(arrival->total, node.size);
    if (!node.is_folder) arrival->unfinished++;
    return true;
}

static void destroy(struct arrival *arrival) {
    close_cached(arrival);
    if (arrival->directory >= 0) close(arrival->directory);
    if (arrival->place && !arrival->moved) remove_at(AT_FDCWD, arrival->place);
    for (size_t i = 1; i < arrival->count; i++) free(arrival->nodes[i].name);
    free(arrival->nodes);
    free(arrival->numbers.slots);
    free(arrival->names.slots);
    free(arrival->place);
    free(arrival->uris);
    free(arrival);
}

// `text/uri-list` of the items in the mount.
static char *item_uris(const struct arrival *arrival) {
    char *text = NULL;
    size_t size = 0;
    FILE *list = open_memstream(&text, &size);
    if (!list) die("out of memory");
    for (uint32_t i = arrival->nodes[0].first; i; i = arrival->nodes[i].next) {
        char *path = format("%s/%u/%s", mount_path, arrival->id, arrival->nodes[i].name), *uri = uri_of(path);
        fprintf(list, "%s\r\n", uri);
        free(uri);
        free(path);
    }
    if (fclose(list)) die("out of memory");
    return text;
}

struct arrival *arrival_new(const struct message *offer, bool to_drop, const char **reason) {
    struct arrival *arrival = allocate(sizeof *arrival);
    arrival->id = ++last_id;
    arrival->directory = arrival->writing = arrival->folder = -1;
    arrival->to_drop = to_drop;
    arrival->room = 16;
    arrival->nodes = allocate(arrival->room * sizeof *arrival->nodes);
    arrival->nodes[0].is_folder = true;
    arrival->count = 1;
    if (to_drop) {
        arrival->place = make_stage();
    } else {
        arrival->place = format("%s/%u", data_path, arrival->id);
        if (mkdir(arrival->place, 0700)) {
            free(arrival->place);
            arrival->place = NULL;
        }
    }
    if (arrival->place) arrival->directory = open(arrival->place, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (arrival->directory < 0) {
        *reason = "The host cannot write to its disk";
        goto refused;
    }

    const uint8_t *at = offer->data + 1, *end = offer->data + offer->size;
    for (*reason = BROKEN; offer->size && at < end;) {
        struct entry entry;
        if (!entry_read(&at, end, &entry) || entry.folder) goto refused;
        if (arrival->count > MAX_ITEMS) {
            *reason = "Too many items: at most 1000 at once";
            goto refused;
        }
        if (!add_node(arrival, &entry, 0, reason)) goto refused;
    }
    if (arrival->count == 1) goto refused;
    if (!has_space(arrival)) {
        *reason = NO_SPACE;
        goto refused;
    }
    arrival->uris = item_uris(arrival);
    pthread_mutex_lock(&lock);
    arrival->next = arrivals;
    arrivals = arrival;
    pthread_mutex_unlock(&lock);
    return arrival;

refused:
    destroy(arrival);
    return NULL;
}

static bool take_entries(struct arrival *arrival, const struct message *message, const char **reason) {
    if (arrival->listed) return refuse(reason, BROKEN);
    const uint8_t *at = message->data, *end = at + message->size;
    while (at < end) {
        struct entry entry;
        if (!entry_read(&at, end, &entry)) return refuse(reason, BROKEN);
        uint32_t parent = find_number(arrival, entry.folder);
        if (!parent || !arrival->nodes[parent].is_folder) return refuse(reason, BROKEN);
        if (!add_node(arrival, &entry, parent, reason)) return false;
    }
    return has_space(arrival) || refuse(reason, NO_SPACE);
}

// The index of the unfinished file that a `D` or an `F` is about, or 0.
static uint32_t unfinished_file(const struct arrival *arrival, const struct message *message, uint32_t size) {
    if (message->size < size) return 0;
    uint32_t index = find_number(arrival, get_u32(message->data));
    return index && !arrival->nodes[index].is_folder && !arrival->nodes[index].done ? index : 0;
}

static bool take_data(struct arrival *arrival, const struct message *message, const char **reason) {
    uint32_t index = unfinished_file(arrival, message, PIECE_HEAD);
    if (!index) return refuse(reason, BROKEN);
    struct node *node = &arrival->nodes[index];
    const uint8_t *bytes = message->data + PIECE_HEAD;
    uint64_t offset = get_u64(message->data + 4);
    size_t size = message->size - PIECE_HEAD;
    if (size > DATA_PIECE || offset != node->have || size > node->size - node->have) return refuse(reason, BROKEN);
    if (arrival->writing < 0 || arrival->writing_node != index) {
        if (arrival->writing >= 0) close(arrival->writing);
        arrival->writing = open_entry(arrival->directory, arrival, index, O_WRONLY);
        arrival->writing_node = index;
    }
    for (size_t done = 0; done < size;) {
        ssize_t wrote = pwrite(arrival->writing, bytes + done, size - done, offset + done);
        if (wrote > 0) {
            done += wrote;
        } else if (errno != EINTR) {
            note("cannot write an arriving file: %s", strerror(errno));
            return refuse(reason, errno == ENOSPC ? NO_SPACE : "The host could not write a file");
        }
    }
    pthread_mutex_lock(&lock);
    node->have += size;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    arrival->taken += size;
    return true;
}

static bool take_end(struct arrival *arrival, const struct message *message, const char **reason) {
    uint32_t index = unfinished_file(arrival, message, 5);
    if (!index) return refuse(reason, BROKEN);
    struct node *node = &arrival->nodes[index];
    if (!message->data[4]) return refuse(reason, "A file could not be read on the Mac, or it changed meanwhile");
    if (node->have != node->size) return refuse(reason, BROKEN);
    int file = open_entry(arrival->directory, arrival, index, O_WRONLY);
    if (file < 0) return refuse(reason, "The host could not write a file");
    seal(file, node);
    close(file);
    if (arrival->writing >= 0 && arrival->writing_node == index) {
        close(arrival->writing);
        arrival->writing = -1;
    }
    pthread_mutex_lock(&lock);
    node->done = true;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    arrival->unfinished--;
    return true;
}

bool arrival_message(struct arrival *arrival, const struct message *message, const char **reason) {
    if (arrival->failed) return refuse(reason, "The transfer failed");
    bool taken;
    switch (message->type) {
    case 'E': return take_entries(arrival, message, reason);
    case 'D': return take_data(arrival, message, reason);
    case 'F': taken = take_end(arrival, message, reason); break;
    case 'Y':
        if (arrival->listed || message->size < 16) return refuse(reason, BROKEN);
        pthread_mutex_lock(&lock);
        arrival->listed = true;
        arrival->left_out = get_u32(message->data + 12);
        pthread_cond_broadcast(&changed);
        pthread_mutex_unlock(&lock);
        taken = true;
        break;
    default: return true;
    }
    return taken && (!arrival_complete(arrival) || finish(arrival, reason));
}

uint64_t arrival_taken(const struct arrival *arrival) { return arrival->taken; }

bool arrival_complete(const struct arrival *arrival) {
    return arrival->listed && !arrival->unfinished && !arrival->failed;
}

uint32_t arrival_left_out(const struct arrival *arrival) { return arrival->left_out; }

const char *arrival_uris(const struct arrival *arrival) { return arrival->uris; }

bool arrival_to_drop(struct arrival *arrival, const char **reason) {
    if (arrival->failed) return refuse(reason, "The transfer failed");
    if (!arrival->to_drop && !turn_to_drop(arrival, reason)) return false;
    return !arrival_complete(arrival) || arrival->moved || finish(arrival, reason);
}

void arrival_fail(struct arrival *arrival) {
    if (arrival->failed) return;
    pthread_mutex_lock(&lock);
    arrival->failed = true;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    close_cached(arrival);
    // Nothing half done stays in Drop.
    if (arrival->to_drop && !arrival->moved) remove_at(AT_FDCWD, arrival->place);
}

static void expire(void *data) {
    struct arrival *arrival = data;
    // While data still arrives, whoever feeds it still holds the pointer.
    if (!arrival->failed && !arrival_complete(arrival)) timer_start(&arrival->timer, KEEP_HOURS * 3600 * 1000);
    else arrival_discard(arrival);
}

void arrival_keep(struct arrival *arrival) {
    arrival->timer.fire = expire;
    arrival->timer.data = arrival;
    timer_start(&arrival->timer, KEEP_HOURS * 3600 * 1000);
}

void arrival_discard(struct arrival *arrival) {
    timer_stop(&arrival->timer);
    pthread_mutex_lock(&lock);
    struct arrival **at = &arrivals;
    while (*at != arrival) at = &(*at)->next;
    *at = arrival->next;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    destroy(arrival);
}

// ---------------------------------------------------------------- start and stop

// What a killed run left in Drop, half done.
static void sweep_drop(void) {
    DIR *drop = opendir(drop_path);
    if (!drop) return;
    for (struct dirent *entry; (entry = readdir(drop));) {
        if (!strncmp(entry->d_name, STAGE, strlen(STAGE))) remove_at(dirfd(drop), entry->d_name);
    }
    closedir(drop);
}

bool store_start(const char **reason) {
    const char *home = getenv("HOME");
    if (!home || home[0] != '/') return refuse(reason, "The host has no home folder");
    pthread_condattr_t clock;
    pthread_condattr_init(&clock);
    pthread_condattr_setclock(&clock, CLOCK_MONOTONIC);
    pthread_cond_init(&changed, &clock);
    pthread_condattr_destroy(&clock);
    started = time(NULL);
    mount_path = format("%s/.cache/diarchy/files", home);
    data_path = format("%s/.cache/diarchy/files.data", home);
    drop_path = format("%s/Drop/from-mac", home);

    char *cache = format("%s/.cache", home), *ours = format("%s/diarchy", cache);
    mkdir(cache, 0700);
    mkdir(ours, 0700);
    free(cache);
    free(ours);
    remove_at(AT_FDCWD, data_path);
    sweep_drop();
    if (mkdir(data_path, 0700)) return refuse(reason, "The host cannot write to ~/.cache");
    if (!mount_start(mount_path))
        return refuse(reason, "The host cannot mount arriving files: check that fuse3 is installed");
    return true;
}

void store_stop(void) {
    pthread_mutex_lock(&lock);
    for (struct arrival *arrival = arrivals; arrival; arrival = arrival->next) arrival->failed = true;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    mount_stop();
    while (arrivals) arrival_discard(arrivals);
}

// ---------------------------------------------------------------- what the mount asks

// The arrival that the mount shows under this number.
static struct arrival *shown(uint32_t id) {
    struct arrival *arrival = arrivals;
    while (arrival && (arrival->id != id || arrival->to_drop)) arrival = arrival->next;
    return arrival;
}

// The entry of `/<id>/<name>/…` as it is now: 0, -ENOENT, -EIO, or 1 while the list that may have it is not complete.
static int look_up(const char *path, struct arrival **found, uint32_t *node) {
    char *at;
    unsigned long id = strtoul(path + 1, &at, 10);
    struct arrival *arrival = shown(id);
    if (!arrival || at == path + 1 || (*at && *at != '/')) return -ENOENT;
    uint32_t index = 0;
    while (*at == '/') {
        const char *name = at + 1;
        size_t length = strcspn(name, "/");
        at = (char *)name + length;
        if (!arrival->nodes[index].is_folder) return -ENOTDIR;
        uint32_t child = find_child(arrival, index, name, length);
        // The items are all there from the start.
        if (!child) return !index || arrival->listed ? -ENOENT : arrival->failed ? -EIO : 1;
        index = child;
    }
    *found = arrival;
    *node = index;
    return 0;
}

// Waits for a change, with the lock held. False when the caller was interrupted.
static bool wait_change(bool (*interrupted)(void)) {
    if (interrupted()) return false;
    struct timespec until;
    clock_gettime(CLOCK_MONOTONIC, &until);
    until.tv_nsec += WAIT_MS * 1000000;
    if (until.tv_nsec >= 1000000000) until.tv_sec++, until.tv_nsec -= 1000000000;
    pthread_cond_timedwait(&changed, &lock, &until);
    return true;
}

static int resolve(const char *path, struct arrival **arrival, uint32_t *node, bool (*interrupted)(void)) {
    int result;
    while ((result = look_up(path, arrival, node)) > 0) {
        if (!wait_change(interrupted)) return -EINTR;
    }
    return result;
}

int store_attributes(const char *path, struct stat *status, bool (*interrupted)(void)) {
    memset(status, 0, sizeof *status);
    status->st_uid = getuid();
    status->st_gid = getgid();
    status->st_mode = S_IFDIR | 0755;
    status->st_nlink = 2;
    status->st_mtim.tv_sec = status->st_ctim.tv_sec = status->st_atim.tv_sec = started;
    if (!strcmp(path, "/")) return 0;

    struct arrival *arrival;
    uint32_t index;
    pthread_mutex_lock(&lock);
    int result = resolve(path, &arrival, &index, interrupted);
    if (!result && index) {
        const struct node *node = &arrival->nodes[index];
        if (!node->is_folder) {
            status->st_mode = S_IFREG | (node->executable ? 0755 : 0644);
            status->st_nlink = 1;
            status->st_size = node->size;
            status->st_blocks = (node->size + 511) / 512; // or `cp` takes it for a file with holes
        }
        int64_t seconds = node->modified_ns / 1000000000, rest = node->modified_ns % 1000000000;
        if (rest < 0) seconds--, rest += 1000000000;
        status->st_mtim = status->st_ctim = status->st_atim = (struct timespec){seconds, rest};
    }
    pthread_mutex_unlock(&lock);
    return result;
}

static bool give_up(void) { return true; }

int store_lstat(const char *path, struct stat *status) {
    size_t length = strlen(mount_path);
    if (strncmp(path, mount_path, length) || path[length] != '/') return lstat(path, status);
    return store_attributes(path + length, status, give_up);
}

int store_list(const char *path, bool (*interrupted)(void), store_name_handler name, void *into) {
    struct arrival *arrival;
    uint32_t index;
    int result = 0;
    pthread_mutex_lock(&lock);
    if (!strcmp(path, "/")) {
        for (arrival = arrivals; arrival; arrival = arrival->next) {
            char number[16];
            snprintf(number, sizeof number, "%u", arrival->id);
            if (!arrival->to_drop) name(into, number, true);
        }
    } else {
        while (!(result = resolve(path, &arrival, &index, interrupted)) && index && !arrival->listed) {
            if (arrival->failed) result = -EIO;
            else if (!wait_change(interrupted)) result = -EINTR;
            if (result) break;
        }
        for (uint32_t i = result ? 0 : arrival->nodes[index].first; i; i = arrival->nodes[i].next)
            name(into, arrival->nodes[i].name, arrival->nodes[i].is_folder);
    }
    pthread_mutex_unlock(&lock);
    return result;
}

int store_open(const char *path, struct open_file **file, bool (*interrupted)(void)) {
    struct arrival *arrival;
    uint32_t index;
    pthread_mutex_lock(&lock);
    int result = resolve(path, &arrival, &index, interrupted);
    if (!result) {
        int descriptor = open_entry(arrival->directory, arrival, index, O_RDONLY);
        if (descriptor < 0) {
            result = -EIO;
        } else {
            *file = allocate(sizeof **file);
            **file = (struct open_file){arrival->id, index, descriptor};
        }
    }
    pthread_mutex_unlock(&lock);
    return result;
}

int store_read(const struct open_file *file, char *into, size_t size, off_t offset, bool (*interrupted)(void)) {
    uint64_t end;
    int result = 0;
    pthread_mutex_lock(&lock);
    for (;;) {
        const struct arrival *arrival = shown(file->id);
        if (!arrival) {
            result = -EIO;
            break;
        }
        const struct node *node = &arrival->nodes[file->node];
        end = (uint64_t)offset + size < node->size ? (uint64_t)offset + size : node->size;
        // A short read would be taken for the end of the file, so all of it has to be there.
        if (end <= (uint64_t)offset || node->have >= end) break;
        if (arrival->failed) result = -EIO;
        else if (!wait_change(interrupted)) result = -EINTR;
        if (result) break;
    }
    pthread_mutex_unlock(&lock);
    if (result) return result;
    size_t done = 0;
    while ((uint64_t)offset + done < end) {
        ssize_t got = pread(file->descriptor, into + done, end - offset - done, offset + done);
        if (got > 0) done += got;
        else if (got == 0 || errno != EINTR) return -EIO;
    }
    return done;
}

void store_close(struct open_file *file) {
    close(file->descriptor);
    free(file);
}
