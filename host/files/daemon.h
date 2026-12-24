// What main.c and wire.c, and desk.c and transfers.c, share beyond the contracts of files.h.
#pragma once

#include "files.h"

// ---------------------------------------------------------------- wire.c, for main.c

void wire_start(void);    // the thread that writes
void wire_attach(int fd); // the socket of a new channel
void wire_detach(void);   // closes it and throws away what still waits
// Hands every whole message that the channel has to `handle`. False when it is over or breaks the format.
bool wire_read(void (*handle)(const struct message *message));

// ---------------------------------------------------------------- desk.c, for transfers.c

// When a program last asked the drag of `stream` for its list, or 0.
int64_t desk_read_ms(uint32_t stream);
