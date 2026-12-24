// What names.c, store.c, mount.c and reader.c share beyond files.h.
#pragma once

#include "files.h"

// Whether these bytes can name a file here and on the Mac: UTF-8, at most 255 of them, no `/`, not `.` or `..`.
bool name_is_valid(const char *name, size_t length);
