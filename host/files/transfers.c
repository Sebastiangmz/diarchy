// What the Host does with each transfer: sections 6.2, 6.3 and 6.4 of the design.
#include "daemon.h"

#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

enum {
    AT_EDGE_MS = 1000,     // let go so soon after a drag began and taken by nothing, it was let go at the edge
    STUCK_MS = 400,        // after the release a drag that still hangs is ended
    RELEASE_LEAD_MS = 200, // how much earlier than its `B` 0 a release can reach the compositor
    FINISH_MS = 10000,     // for a program that has the list to say that it is done
};

enum result { DROPPED, CANCELLED, TO_DROP, FAILED };

// A transfer from the Mac. Neither `dropped` nor `to_drop` while its drag is open.
struct incoming {
    struct incoming *next;
    uint32_t stream, items;
    struct arrival *arrival;
    uint64_t confirmed;
    bool last_confirmed; // the `A` that says that everything is there went out
    bool dropped, to_drop;
};

// A transfer to the Mac. A small one has arrived long before the hand lets go, and can still come back with `V`: it
// ends when everything has arrived and an `R` said where it went.
struct outgoing {
    struct outgoing *next;
    uint32_t stream;
    struct sending *sending;
    bool arrived, dropped;
};

static bool connected, configured, carry;
static enum edge side;
static bool hand_down; // `B` 1: the hand holds a button on the Host
static bool let_go;    // `B` 0 came after the last `B` 1
static bool edge_used; // a drag ended at the edge: it stays away until the hand does something new

static struct incoming *incoming;
static struct outgoing *outgoing;
static uint32_t next_stream = 2;

// The one drag that hangs on the Host's pointer: an incoming transfer, or (even) files that came back to the Host.
static struct {
    uint32_t stream;
    int64_t began_ms, released_ms;
    struct timer stuck;
} drag;
static struct {
    uint32_t stream;
    struct timer timer;
} finishing;

static struct outgoing *hanging; // the drag held at the edge, in a carry
static struct timer hanging_stuck;
static char *waiting; // without KVM: the list of a drag held at the edge
static size_t waiting_size;

// ---------------------------------------------------------------- notices

static void *reap(void *data) {
    waitpid((pid_t)(intptr_t)data, NULL, 0);
    return NULL;
}

static void notice(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void notice(const char *format, ...) {
    char text[512];
    va_list arguments;
    va_start(arguments, format);
    int length = vsnprintf(text, sizeof text, format, arguments);
    va_end(arguments);
    // Cut at a word, not inside a character.
    if (length >= (int)sizeof text) {
        char *space = strrchr(text, ' ');
        if (space) *space = 0;
    }
    // Printable characters only, and nothing that a notification server reads as markup.
    for (unsigned char *at = (unsigned char *)text; *at; at++) {
        if (at[0] == 0xc2 && at[1] >= 0x80 && at[1] < 0xa0) at[0] = at[1] = ' ';
        else if (*at < 0x20 || *at == 0x7f || *at == '<' || *at == '&') *at = ' ';
    }
    char *arguments_of[] = {"notify-send", "-a", "Diarchy", "--", "Diarchy", text, NULL};
    posix_spawnattr_t attributes;
    sigset_t none;
    sigemptyset(&none);
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setsigmask(&attributes, &none);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGMASK);
    pid_t child;
    extern char **environ;
    pthread_t thread;
    if (posix_spawnp(&child, "notify-send", NULL, &attributes, arguments_of, environ)) note("cannot run notify-send");
    else if (!pthread_create(&thread, NULL, reap, (void *)(intptr_t)child)) pthread_detach(thread);
    posix_spawnattr_destroy(&attributes);
}

// ---------------------------------------------------------------- the edge

static void edge_update(void) {
    enum reach reach = REACH_NONE;
    if (connected && configured) {
        // Without KVM there is no `B` and no strip of Lan Mouse: the Host's own mouse uses the middle of the edge.
        if (!carry) reach = REACH_MIDDLE;
        else if (drag.stream || hanging || (hand_down && !edge_used)) reach = REACH_WHOLE;
    }
    desk_edge(side, reach);
}

// ---------------------------------------------------------------- from the Mac

static void send_result(uint32_t stream, enum result result, const char *reason) {
    uint8_t code = result;
    wire_send('R', stream, &code, 1, reason, strlen(reason));
}

static struct incoming *incoming_with(uint32_t stream) {
    struct incoming *each = incoming;
    while (each && each->stream != stream) each = each->next;
    return each;
}

static void incoming_free(struct incoming *transfer) {
    struct incoming **at = &incoming;
    while (*at != transfer) at = &(*at)->next;
    *at = transfer->next;
    free(transfer);
}

static void incoming_discard(struct incoming *transfer) {
    arrival_discard(transfer->arrival);
    incoming_free(transfer);
}

// Everything has arrived and it is decided where it goes.
static void incoming_done(struct incoming *transfer) {
    if (transfer->to_drop) {
        notice(transfer->items == 1 ? "%u item from the Mac is in Drop/from-mac." : "%u items from the Mac are in Drop/from-mac.",
               transfer->items);
        arrival_keep(transfer->arrival);
    }
    uint32_t left_out = arrival_left_out(transfer->arrival);
    if (left_out)
        notice("Left out of what came from the Mac: %u (links, special files or names that are not text).", left_out);
    incoming_free(transfer);
}

static void drag_stop(void) {
    desk_end_drag(drag.stream);
    drag.stream = 0;
    timer_stop(&drag.stuck);
}

// Ends a transfer that cannot go on. What a program already has the address of stays for what is complete.
static void incoming_fail(struct incoming *transfer) {
    if (drag.stream == transfer->stream) drag_stop();
    arrival_fail(transfer->arrival);
    if (transfer->dropped) incoming_free(transfer);
    else incoming_discard(transfer);
    edge_update();
}

static void incoming_broke(struct incoming *transfer, const char *reason) {
    send_result(transfer->stream, FAILED, reason);
    notice("The files from the Mac did not arrive: %s", reason);
    incoming_fail(transfer);
}

static void into_drop(struct incoming *transfer) {
    const char *reason = "They could not be put into Drop";
    if (!arrival_to_drop(transfer->arrival, &reason)) {
        incoming_broke(transfer, reason);
        return;
    }
    transfer->to_drop = true;
    send_result(transfer->stream, TO_DROP, "");
    if (arrival_complete(transfer->arrival)) incoming_done(transfer);
}

// The drag is over: a program took the files, or the hand let go where nothing does.
static void drag_over(bool taken) {
    int64_t released_ms = drag.released_ms ? drag.released_ms : now_ms();
    bool at_edge = released_ms - drag.began_ms <= AT_EDGE_MS;
    struct incoming *transfer = incoming_with(drag.stream);
    drag.stream = 0;
    timer_stop(&drag.stuck);
    if (transfer && taken) {
        transfer->dropped = true;
        arrival_keep(transfer->arrival);
        send_result(transfer->stream, DROPPED, "");
        if (arrival_complete(transfer->arrival)) incoming_done(transfer);
    } else if (transfer && at_edge) {
        into_drop(transfer);
    } else if (transfer) {
        send_result(transfer->stream, CANCELLED, "");
        incoming_discard(transfer);
    }
    edge_update();
}

// Whether a program asked for the list after the hand let go.
static bool drag_taken(void) {
    return drag.released_ms && desk_read_ms(drag.stream) >= drag.released_ms - RELEASE_LEAD_MS;
}

static void unfinished(void *data) {
    (void)data;
    desk_end_drag(finishing.stream);
}

static void still_hanging(void *data) {
    (void)data;
    if (drag_taken()) {
        // It has the list and has not said that it is done; an X11 program never does.
        finishing.stream = drag.stream;
        finishing.timer.fire = unfinished;
        timer_start(&finishing.timer, FINISH_MS);
        drag_over(true);
    } else {
        desk_end_drag(drag.stream);
        drag_over(false);
    }
}

static void drag_begin(uint32_t stream, const char *uris) {
    if (drag.stream) drag_over(drag_taken());
    timer_stop(&finishing.timer); // it was for a drag that the new one replaces
    drag.stream = stream;
    drag.began_ms = now_ms();
    drag.released_ms = 0;
    desk_drag(stream, uris);
    edge_update();
}

static void offered(const struct message *message) {
    // The Mac's transfers have odd numbers; the mode is 0 to carry and 1 for Drop.
    if (!(message->stream & 1) || !message->size || message->data[0] > 1 || incoming_with(message->stream)) {
        note("an offer that is not one");
        return;
    }
    bool to_folder = message->data[0] == 1;
    if (!to_folder && desk_locked()) {
        send_result(message->stream, FAILED, "Unlock the host first");
        return;
    }
    const char *reason = "They could not be taken";
    struct arrival *arrival = arrival_new(message, to_folder, &reason);
    if (!arrival) {
        send_result(message->stream, FAILED, reason);
        notice("The files from the Mac were refused: %s", reason);
        return;
    }
    struct incoming *transfer = calloc(1, sizeof *transfer);
    if (!transfer) die("out of memory");
    transfer->stream = message->stream;
    transfer->arrival = arrival;
    struct entry entry;
    for (const uint8_t *at = message->data + 1; entry_read(&at, message->data + message->size, &entry);)
        transfer->items += !entry.folder;
    transfer->next = incoming;
    incoming = transfer;

    if (to_folder) {
        transfer->to_drop = true;
        send_result(transfer->stream, TO_DROP, "");
    } else if (let_go) {
        into_drop(transfer);
    } else {
        drag_begin(transfer->stream, arrival_uris(arrival));
    }
}

static void arriving(struct incoming *transfer, const struct message *message) {
    const char *reason = "The transfer was broken";
    if (!arrival_message(transfer->arrival, message, &reason)) {
        incoming_broke(transfer, reason);
        return;
    }
    uint64_t taken = arrival_taken(transfer->arrival);
    bool complete = arrival_complete(transfer->arrival);
    // Once more when everything is there, also after 0 bytes: by that the Mac knows that it is done.
    if (taken - transfer->confirmed >= CONFIRM_EVERY || (complete && !transfer->last_confirmed)) {
        uint8_t bytes[8];
        put_u64(bytes, taken);
        wire_send('A', transfer->stream, bytes, sizeof bytes, NULL, 0);
        transfer->confirmed = taken;
        transfer->last_confirmed = complete;
    }
    if (complete && (transfer->dropped || transfer->to_drop)) incoming_done(transfer);
}

// ---------------------------------------------------------------- to the Mac

static struct outgoing *outgoing_with(uint32_t stream) {
    struct outgoing *each = outgoing;
    while (each && each->stream != stream) each = each->next;
    return each;
}

static void outgoing_free(struct outgoing *transfer) {
    struct outgoing **at = &outgoing;
    while (*at != transfer) at = &(*at)->next;
    *at = transfer->next;
    if (hanging == transfer) {
        hanging = NULL;
        timer_stop(&hanging_stuck);
    }
    sending_free(transfer->sending);
    free(transfer);
}

// Stops it on both ends. Its thread ends first, so that the `X` throws away all of its data that waits.
static void outgoing_stop(struct outgoing *transfer, const char *reason) {
    uint32_t stream = transfer->stream;
    outgoing_free(transfer);
    wire_send('X', stream, reason, strlen(reason), NULL, 0);
}

static struct outgoing *send_off(const char *uris, size_t size, bool carried) {
    uint32_t stream = next_stream;
    next_stream += 2;
    const char *reason = "Nothing in the drag can be read";
    struct sending *sending = sending_new(stream, uris, size, carried, &reason);
    if (!sending) {
        notice("Not sent to the Mac: %s", reason);
        return NULL;
    }
    struct outgoing *transfer = calloc(1, sizeof *transfer);
    if (!transfer) die("out of memory");
    transfer->stream = stream;
    transfer->sending = sending;
    transfer->next = outgoing;
    outgoing = transfer;
    return transfer;
}

static void end_if_over(struct outgoing *transfer) {
    if (!transfer->arrived || !transfer->dropped) return;
    outgoing_free(transfer);
    edge_update();
}

static void answered(struct outgoing *transfer, const struct message *message) {
    if (!message->size || (message->data[0] != DROPPED && message->data[0] != TO_DROP)) {
        outgoing_free(transfer);
        edge_update();
        return;
    }
    transfer->dropped = true;
    end_if_over(transfer);
}

// ---------------------------------------------------------------- what desk.c sees

static void forget_waiting(void) {
    free(waiting);
    waiting = NULL;
}

void edge_reached(const char *uris, size_t size) {
    if (!connected || !configured) return;
    if (!carry) {
        // Sent only when it is let go here.
        forget_waiting();
        if (!(waiting = malloc(size + 1))) die("out of memory");
        memcpy(waiting, uris, size);
        waiting[size] = 0;
        waiting_size = size;
        return;
    }
    if (hanging) outgoing_stop(hanging, "Another drag took its place");
    hanging = send_off(uris, size, true);
    edge_update();
}

void edge_left(void) {
    forget_waiting();
    if (!hanging) return;
    outgoing_stop(hanging, "The drag left the edge");
    edge_update();
}

void edge_released(void) {
    // Files that had come back to the Host and are dropped here are on their way again.
    if (drag.stream && !(drag.stream & 1)) {
        drag.stream = 0;
        timer_stop(&drag.stuck);
    }
    if (hanging) {
        uint32_t stream = hanging->stream;
        hanging = NULL;
        timer_stop(&hanging_stuck);
        edge_used = true;
        edge_update();
        wire_send('T', stream, NULL, 0, NULL, 0); // after the edge is gone: now the pointer can cross
    } else if (waiting) {
        send_off(waiting, waiting_size, false);
        forget_waiting();
    }
}

void edge_reached_back(uint32_t stream) {
    struct incoming *transfer = incoming_with(stream);
    if (drag.stream != stream || !transfer) return;
    drag_stop();
    edge_used = true;
    edge_update();
    wire_send('V', stream, NULL, 0, NULL, 0);
    incoming_discard(transfer);
}

void drag_dropped(uint32_t stream) {
    if (stream && stream == drag.stream) drag_over(true);
}

void drag_cancelled(uint32_t stream) {
    if (stream && stream == drag.stream) drag_over(false);
}

// ---------------------------------------------------------------- what the Mac says

// The hand let go: a drag that stays after this never ends by itself.
static void release_overdue(void *data) {
    (void)data;
    if (!hanging) return;
    outgoing_stop(hanging, "The drag was let go");
    edge_update();
}

static void hand(bool down) {
    hand_down = down;
    let_go = !down;
    edge_used = false;
    if (!down && drag.stream && !drag.released_ms) {
        drag.released_ms = now_ms();
        drag.stuck.fire = still_hanging;
        timer_start(&drag.stuck, STUCK_MS);
    }
    if (!down && hanging) {
        hanging_stuck.fire = release_overdue;
        timer_start(&hanging_stuck, STUCK_MS);
    }
    edge_update();
}

static void settings(enum edge edge, bool carries) {
    bool switched_off = carry && !carries;
    side = edge;
    carry = carries;
    configured = true;
    if (switched_off) {
        // Nothing can be carried any more; a drag that waits for it ends.
        struct incoming *transfer = incoming_with(drag.stream);
        if (drag.stream) drag_stop();
        if (transfer) {
            send_result(transfer->stream, CANCELLED, "");
            incoming_discard(transfer);
        }
        if (hanging) outgoing_stop(hanging, "KVM was switched off");
    }
    if (carries) forget_waiting();
    edge_update();
}

static void stopped(uint32_t stream, const char *reason, int length) {
    struct incoming *transfer = incoming_with(stream);
    struct outgoing *sent = outgoing_with(stream);
    if (transfer) {
        // Only who already counts on the files is told.
        if (transfer->dropped || transfer->to_drop)
            notice("The files from the Mac did not arrive: %.*s", length, reason);
        incoming_fail(transfer);
    } else if (sent) {
        outgoing_free(sent);
        edge_update();
    } else if (stream == drag.stream && stream) {
        drag_stop();
        edge_update();
    }
}

void transfers_message(const struct message *message) {
    struct incoming *transfer = incoming_with(message->stream);
    struct outgoing *sent = outgoing_with(message->stream);
    switch (message->type) {
    case 'K':
        if (message->size >= 2 && message->data[0] <= EDGE_BOTTOM) settings(message->data[0], message->data[1] == 1);
        break;
    case 'B':
        if (message->size >= 1) hand(message->data[0] == 1);
        break;
    case 'O': offered(message); break;
    case 'I': desk_picture(message->stream, message); break;
    case 'E':
    case 'Y':
    case 'D':
    case 'F':
        if (transfer) arriving(transfer, message);
        break;
    case 'A':
        if (sent && message->size >= 8 && sending_arrived(sent->sending, get_u64(message->data))) {
            sent->arrived = true;
            end_if_over(sent);
        }
        break;
    case 'R':
        if (sent) answered(sent, message);
        break;
    case 'V':
        if (!sent) break;
        // As if they had never left: the Host's programs drag the originals again, unless the hand let go already.
        if (carry && !let_go) {
            edge_used = false;
            drag_begin(sent->stream, sending_uris(sent->sending));
        }
        outgoing_free(sent);
        edge_update();
        break;
    case 'X': stopped(message->stream, (const char *)message->data, message->size < 256 ? message->size : 256); break;
    }
}

void transfers_connected(void) {
    connected = true;
    configured = carry = hand_down = let_go = edge_used = false;
    next_stream = 2;
    edge_update();
}

void transfers_lost(void) {
    connected = false;
    if (drag.stream) drag_stop();
    bool coming = incoming != NULL, going = false;
    while (incoming) incoming_fail(incoming);
    while (outgoing) {
        going |= !outgoing->arrived;
        outgoing_free(outgoing);
    }
    forget_waiting();
    if (coming) notice("The connection to the Mac was lost: not all of its files arrived.");
    if (going) notice("The connection to the Mac was lost while files were on their way to it.");
    edge_update();
}
