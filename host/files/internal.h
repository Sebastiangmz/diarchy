// What names.c, store.c, mount.c and reader.c share beyond files.h.
#pragma once

#include "files.h"

#include <sys/stat.h>
#include <sys/types.h>

// Whether these bytes can name a file here and on the Mac: UTF-8, at most 255 of them, no `/`, not `.` or `..`.
bool name_is_valid(const char *name, size_t length);

// `lstat` for the main thread, which must not wait for anything in the mount: what is below the mount is asked of the tree,
// because a system call there can wait in the kernel behind another program's. Nonzero when there is nothing to be had now.
int store_lstat(const char *path, struct stat *status);

// store.c for mount.c, any thread. A call that has to wait ends with -EINTR once `interrupted` says so, and with -EIO
// when what it waits for will not come.
struct open_file;
int store_attributes(const char *path, struct stat *status, bool (*interrupted)(void));
typedef void (*store_name_handler)(void *into, const char *name, bool is_folder);
int store_list(const char *path, bool (*interrupted)(void), store_name_handler add, void *into);
int store_open(const char *path, struct open_file **file, bool (*interrupted)(void));
int store_read(const struct open_file *file, char *into, size_t size, off_t offset, bool (*interrupted)(void));
void store_close(struct open_file *file);

// mount.c for store.c. A mount that a killed run left at `path` is taken away first.
bool mount_start(const char *path);
void mount_stop(void);
