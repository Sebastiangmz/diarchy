// The read-only mount over what arrives: FUSE in threads of its own, the answers from store.c.
#define FUSE_USE_VERSION 312
#include "internal.h"

#include <errno.h>
#include <fuse.h>
#include <pthread.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

// Reads that may wait for bytes at the same time. The kernel sends only `max_background` reads ahead at once, so with
// few of them the reads of one unfinished file would hold up those of a complete one.
enum { REQUESTS = 256 };

static struct fuse *mounted; // never destroyed: its loop may still run when the service ends
static char *mounted_at;

// Nor may the main thread wait, whose id is the process's: all that is waited for arrives through it. It gets an error
// instead when it comes here by a path that store_lstat does not know for the mount's, such as through a link.
static bool interrupted(void) { return fuse_interrupted() || fuse_get_context()->pid == getpid(); }

static void unmount(const char *path) {
    extern char **environ;
    char *arguments[] = {"fusermount3", "-u", "-z", "-q", "--", (char *)path, NULL};
    pid_t child;
    if (posix_spawnp(&child, arguments[0], NULL, NULL, arguments, environ)) return;
    while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {
    }
}

static void *on_init(struct fuse_conn_info *connection, struct fuse_config *config) {
    // Nothing is cached: a name that is not there yet may come with the list.
    config->entry_timeout = config->attr_timeout = config->negative_timeout = 0;
    // Without this libfuse tells the kernel to send no interrupts, and a killed program would hang on what it waits
    // for. libfuse uses SIGUSR1 for it.
    config->intr = 1;
    // Or the kernel lets one call at a time into a folder, and a listing that waits would hold every other one there.
    fuse_set_feature_flag(connection, FUSE_CAP_PARALLEL_DIROPS);
    connection->max_background = REQUESTS;
    connection->congestion_threshold = REQUESTS;
    return NULL;
}

static int on_getattr(const char *path, struct stat *status, struct fuse_file_info *info) {
    (void)info;
    return store_attributes(path, status, interrupted);
}

struct listing {
    void *buffer;
    fuse_fill_dir_t fill;
};

static void add_name(void *into, const char *name, bool is_folder) {
    const struct listing *listing = into;
    struct stat status = {.st_mode = is_folder ? S_IFDIR : S_IFREG};
    listing->fill(listing->buffer, name, &status, 0, 0);
}

static int on_readdir(const char *path, void *buffer, fuse_fill_dir_t fill, off_t offset, struct fuse_file_info *info,
                      enum fuse_readdir_flags flags) {
    (void)offset, (void)info, (void)flags;
    fill(buffer, ".", NULL, 0, 0);
    fill(buffer, "..", NULL, 0, 0);
    return store_list(path, interrupted, add_name, &(struct listing){buffer, fill});
}

static int on_open(const char *path, struct fuse_file_info *info) {
    struct open_file *file;
    int error = store_open(path, &file, interrupted);
    if (!error) info->fh = (uintptr_t)file;
    return error;
}

static int on_read(const char *path, char *into, size_t size, off_t offset, struct fuse_file_info *info) {
    (void)path;
    return store_read((const struct open_file *)(uintptr_t)info->fh, into, size, offset, interrupted);
}

static int on_release(const char *path, struct fuse_file_info *info) {
    (void)path;
    store_close((struct open_file *)(uintptr_t)info->fh);
    return 0;
}

static const struct fuse_operations operations = {
    .init = on_init,
    .getattr = on_getattr,
    .readdir = on_readdir,
    .open = on_open,
    .read = on_read,
    .release = on_release,
};

static void *serve(void *fuse) {
    struct fuse_loop_config *config = fuse_loop_cfg_create();
    if (!config) die("out of memory");
    // Each read that waits holds a thread, and one must be left to take its interrupt.
    fuse_loop_cfg_set_max_threads(config, 2 * REQUESTS);
    fuse_loop_cfg_set_idle_threads(config, 10);
    fuse_loop_mt(fuse, config);
    fuse_loop_cfg_destroy(config);
    return NULL;
}

bool mount_start(const char *path) {
    unmount(path);
    if (mkdir(path, 0700) && errno != EEXIST) return false;
    char *arguments[] = {"diarchy-files", "-o", "ro,nosuid,nodev,fsname=diarchy,subtype=diarchy"};
    struct fuse_args args = FUSE_ARGS_INIT(LENGTH(arguments), arguments);
    mounted = fuse_new(&args, &operations, sizeof operations, NULL);
    fuse_opt_free_args(&args);
    if (!mounted) return false;
    if (fuse_mount(mounted, path)) {
        fuse_destroy(mounted);
        return false;
    }
    pthread_t thread;
    if (pthread_create(&thread, NULL, serve, mounted)) {
        unmount(path);
        return false;
    }
    pthread_detach(thread);
    mounted_at = strdup(path);
    return true;
}

// The loop is left to end by itself: a program that still has a file open keeps it until the service is gone.
void mount_stop(void) {
    if (!mounted_at) return;
    unmount(mounted_at);
    free(mounted_at);
    mounted_at = NULL;
}
