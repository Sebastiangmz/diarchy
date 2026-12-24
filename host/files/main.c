// diarchy-files daemon: the Host's side of dragging files. diarchy-files channel: what the Mac runs over SSH, joining its
// stdin and stdout to the daemon.
#include "daemon.h"

#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#ifndef FILES_VERSION
#define FILES_VERSION "development"
#endif

enum { PING_EVERY_MS = 3000, SILENCE_LIMIT_MS = 12000, NOT_RUNNING = 69 };

struct call {
    struct call *next;
    void (*run)(void *data);
    void *data;
};

static struct timer *timers;
static pthread_mutex_t calls_lock = PTHREAD_MUTEX_INITIALIZER;
static struct call *calls, **calls_end = &calls;
static int wake = -1;
static bool mounted;

static int channel = -1;
static bool greeted, broken;

void note(const char *format, ...) {
    char line[512] = "diarchy-files: ";
    size_t used = strlen(line);
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(line + used, sizeof line - used - 1, format, arguments);
    va_end(arguments);
    strcat(line, "\n");
    // One write, so lines of different threads do not mix.
    if (write(STDERR_FILENO, line, strlen(line)) < 0) return;
}

_Noreturn void die(const char *format, ...) {
    char text[400];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(text, sizeof text, format, arguments);
    va_end(arguments);
    note("%s", text);
    if (__atomic_exchange_n(&mounted, false, __ATOMIC_SEQ_CST)) store_stop();
    _exit(1);
}

int64_t now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

void timer_stop(struct timer *timer) {
    for (struct timer **at = &timers; *at; at = &(*at)->next) {
        if (*at != timer) continue;
        *at = timer->next;
        break;
    }
    timer->due_ms = 0;
}

void timer_start(struct timer *timer, int delay_ms) {
    timer_stop(timer);
    timer->due_ms = now_ms() + delay_ms;
    timer->next = timers;
    timers = timer;
}

// Runs what is due and returns how long the next one is off, or -1.
static int fire_timers(void) {
    for (;;) {
        int64_t now = now_ms(), soonest = INT64_MAX;
        struct timer *due = NULL;
        for (struct timer *each = timers; each && !due; each = each->next) {
            if (each->due_ms <= now) due = each;
            else if (each->due_ms < soonest) soonest = each->due_ms;
        }
        if (!due) return soonest == INT64_MAX ? -1 : (int)(soonest - now);
        timer_stop(due);
        due->fire(due->data);
    }
}

void on_main(void (*run)(void *data), void *data) {
    struct call *call = malloc(sizeof *call);
    if (!call) die("out of memory");
    *call = (struct call){NULL, run, data};
    pthread_mutex_lock(&calls_lock);
    *calls_end = call;
    calls_end = &call->next;
    pthread_mutex_unlock(&calls_lock);
    if (write(wake, &(uint64_t){1}, 8) < 0) die("cannot wake the main thread");
}

static void run_calls(void) {
    uint64_t count;
    if (read(wake, &count, sizeof count) < 0) return;
    pthread_mutex_lock(&calls_lock);
    struct call *call = calls;
    calls = NULL;
    calls_end = &calls;
    pthread_mutex_unlock(&calls_lock);
    while (call) {
        struct call *next = call->next;
        call->run(call->data);
        free(call);
        call = next;
    }
}

// ---------------------------------------------------------------- the channel

static struct timer heartbeat, silence;

static void end_channel(const char *reason) {
    if (channel < 0) return;
    note("the channel ends: %s", reason);
    timer_stop(&heartbeat);
    timer_stop(&silence);
    wire_detach();
    channel = -1;
    if (greeted) {
        greeted = false;
        transfers_lost();
    }
}

static void beat(void *data) {
    (void)data;
    uint8_t token[8];
    put_u64(token, now_ms());
    wire_send('P', 0, token, sizeof token, NULL, 0);
    timer_start(&heartbeat, PING_EVERY_MS);
}

static void fell_silent(void *data) {
    (void)data;
    end_channel("nothing was heard for 12 s");
}

static void accept_channel(int server) {
    int fd = accept4(server, NULL, NULL, SOCK_CLOEXEC);
    if (fd < 0) return;
    end_channel("a new one replaces it");
    channel = fd;
    broken = false;
    wire_attach(fd);
    uint8_t protocol[2];
    put_u16(protocol, FILES_PROTOCOL);
    wire_send('H', 0, protocol, sizeof protocol, FILES_VERSION, strlen(FILES_VERSION));
    heartbeat.fire = beat;
    silence.fire = fell_silent;
    timer_start(&heartbeat, PING_EVERY_MS);
    timer_start(&silence, SILENCE_LIMIT_MS);
}

static void handle(const struct message *message) {
    if (broken) return;
    if (!greeted) {
        if (message->type == 'H' && message->size >= 2 && get_u16(message->data) == FILES_PROTOCOL) {
            greeted = true;
            transfers_connected();
        } else {
            broken = true;
        }
        return;
    }
    if (message->type == 'P') wire_send('p', 0, message->data, message->size, NULL, 0);
    else if (message->type != 'p' && message->type != 'H') transfers_message(message);
}

static void read_channel(void) {
    if (!wire_read(handle)) end_channel("the Mac closed it");
    else if (broken) end_channel("the Mac speaks another protocol");
    else timer_start(&silence, SILENCE_LIMIT_MS);
}

// ---------------------------------------------------------------- daemon

static bool socket_address(struct sockaddr_un *address) {
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    *address = (struct sockaddr_un){.sun_family = AF_UNIX};
    return runtime && snprintf(address->sun_path, sizeof address->sun_path, "%s/diarchy/files.sock", runtime) <
                          (int)sizeof address->sun_path;
}

static int connected_socket(const struct sockaddr_un *address) {
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd >= 0 && !connect(fd, (const struct sockaddr *)address, sizeof *address)) return fd;
    if (fd >= 0) close(fd);
    return -1;
}

static int listen_socket(const struct sockaddr_un *address) {
    unlink(address->sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    mode_t before = umask(0177);
    if (fd < 0 || bind(fd, (const struct sockaddr *)address, sizeof *address) || listen(fd, 2))
        die("cannot listen on the socket: %s", strerror(errno));
    umask(before);
    return fd;
}

static int daemon_main(void) {
    // Before any thread exists, so that all of them inherit the mask and only the descriptor sees these signals.
    sigset_t ends;
    sigemptyset(&ends);
    sigaddset(&ends, SIGTERM);
    sigaddset(&ends, SIGINT);
    sigaddset(&ends, SIGHUP);
    sigprocmask(SIG_BLOCK, &ends, NULL);
    signal(SIGPIPE, SIG_IGN);
    int end_signal = signalfd(-1, &ends, SFD_CLOEXEC);

    struct sockaddr_un address;
    if (!socket_address(&address)) die("no runtime directory");
    char folder[sizeof address.sun_path];
    snprintf(folder, sizeof folder, "%s/diarchy", getenv("XDG_RUNTIME_DIR"));
    if ((mkdir(folder, 0700) && errno != EEXIST) || chmod(folder, 0700)) die("cannot use the runtime directory");
    int other = connected_socket(&address);
    if (other >= 0) die("another file service runs already");

    wake = eventfd(0, EFD_CLOEXEC);
    if (end_signal < 0 || wake < 0) die("cannot wait for signals");
    desk_start();
    const char *reason = "cannot mount the files";
    if (!store_start(&reason)) die("%s", reason);
    mounted = true;
    wire_start();
    int server = listen_socket(&address);

    for (;;) {
        int wait_ms = fire_timers();
        desk_flush();
        struct pollfd polled[] = {
            {end_signal, POLLIN, 0}, {server, POLLIN, 0}, {wake, POLLIN, 0}, {desk_descriptor(), POLLIN, 0},
            {channel, POLLIN, 0},
        };
        if (poll(polled, LENGTH(polled), wait_ms) < 0) {
            if (errno == EINTR) continue;
            die("cannot wait: %s", strerror(errno));
        }
        if (polled[0].revents) break;
        if (polled[2].revents) run_calls();
        if (polled[3].revents) desk_read();
        // What came before may have ended this channel.
        if (polled[4].revents && polled[4].fd == channel) read_channel();
        if (polled[1].revents) accept_channel(server);
    }

    end_channel("the service stops");
    desk_flush();
    unlink(address.sun_path);
    mounted = false;
    store_stop();
    return 0;
}

// ---------------------------------------------------------------- channel

static void copy(int from, int to) {
    static __thread uint8_t piece[1 << 16];
    for (;;) {
        ssize_t got = read(from, piece, sizeof piece);
        if (got < 0 && errno == EAGAIN) poll(&(struct pollfd){from, POLLIN, 0}, 1, -1);
        else if (got == 0 || (got < 0 && errno != EINTR)) return;
        for (ssize_t done = 0; done < got;) {
            ssize_t wrote = write(to, piece + done, got - done);
            if (wrote > 0) done += wrote;
            else if (errno == EAGAIN) poll(&(struct pollfd){to, POLLOUT, 0}, 1, -1);
            else if (errno != EINTR) return;
        }
    }
}

static void *copy_to_stdout(void *data) {
    copy(*(int *)data, STDOUT_FILENO);
    _exit(0);
}

static int channel_main(void) {
    signal(SIGPIPE, SIG_IGN);
    struct sockaddr_un address;
    int service = socket_address(&address) ? connected_socket(&address) : -1;
    if (service < 0) {
        fprintf(stderr, "The file service is not running on the host.\n");
        return NOT_RUNNING;
    }
    pthread_t thread;
    if (pthread_create(&thread, NULL, copy_to_stdout, &service)) return 1;
    copy(STDIN_FILENO, service);
    _exit(0);
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "daemon")) return daemon_main();
    if (argc == 2 && !strcmp(argv[1], "channel")) return channel_main();
    fprintf(stderr, "usage: diarchy-files daemon | channel\n");
    return 64;
}
