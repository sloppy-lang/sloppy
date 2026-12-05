/* The C half of `import std/dbus`: a Unix socket on the reactor, read and written whole, with no protocol on top; that's in lib/dbus.slop. */
#include "sl_dbus.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS, which has SO_NOSIGPIPE on each socket */
#endif

enum { READ_SIZE = 64 * 1024 };

typedef struct Wire {
    int fd;
    int refs;
    bool ended;
    char *bytes;
    size_t from, to, capacity; /* what's unread is from..to */
    SlString *failure;
} Wire;

/* Every thread shares the table, as a connection's number can go anywhere. Work on a socket is done outside the lock, by whoever holds a reference. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static Wire **wires;
static uint32_t *generations;
static int64_t wire_count;

static Wire *held(int64_t id) {
    const int64_t at = id & 0xFFFFFFFF;
    Wire *w = NULL;
    pthread_mutex_lock(&lock);
    if (id >= 0 && at < wire_count && generations[at] == (uint32_t)(id >> 32) && wires[at] && wires[at]->refs > 0) w = wires[at];
    pthread_mutex_unlock(&lock);
    return w;
}

__attribute__((format(printf, 2, 3))) static void fail(Wire *w, const char *format, ...) {
    if (w->failure) return;
    char text[512];
    va_list args;
    va_start(args, format);
    vsnprintf(text, sizeof text, format, args);
    va_end(args);
    w->failure = sl_string_copy_valid(text, (int64_t)strlen(text));
}

static int64_t add(Wire *w) {
    pthread_mutex_lock(&lock);
    int64_t at = 0;
    while (at < wire_count && wires[at]) at++;
    if (at == wire_count) {
        Wire **more = realloc(wires, (size_t)(wire_count + 1) * sizeof *more);
        uint32_t *gens = more ? realloc(generations, (size_t)(wire_count + 1) * sizeof *gens) : NULL;
        if (more) wires = more;
        if (gens) generations = gens;
        if (!more || !gens) {
            pthread_mutex_unlock(&lock);
            sl_panic("dbus", "out of memory");
        }
        generations[wire_count++] = 0;
    }
    generations[at]++;
    wires[at] = w;
    const int64_t id = (int64_t)generations[at] << 32 | at;
    pthread_mutex_unlock(&lock);
    return id;
}

int64_t sl_dbus_open(const SlString *path, bool abstract) {
    Wire *w = calloc(1, sizeof *w);
    if (!w) sl_panic("dbus", "out of memory");
    w->fd = -1;
    w->refs = 1;
    const int64_t id = add(w);
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    const size_t room = sizeof a.sun_path - (abstract ? 1 : 0) - (abstract ? 0 : 1); /* a path ends with a NUL, and an abstract name starts with one */
    if (path->len == 0 || (size_t)path->len > room) {
        fail(w, "`%.200s` can't be a socket's %s: it has to be from 1 to %zu bytes", path->bytes, abstract ? "abstract name" : "path", room);
        return id;
    }
    memcpy(a.sun_path + (abstract ? 1 : 0), path->bytes, (size_t)path->len);
    const socklen_t length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)path->len); /* an abstract name is only as long as it is */
    const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        fail(w, "can't make a socket: %s", strerror(errno));
        return id;
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    /* A Unix socket connects at once or not at all. EAGAIN means the listener's queue is full, which is as good as not there. */
    int r;
    do r = connect(fd, (struct sockaddr *)&a, abstract ? length : (socklen_t)sizeof a);
    while (r != 0 && errno == EINTR);
    if (r != 0) {
        fail(w, "can't connect to %s`%.200s`: %s", abstract ? "the abstract socket " : "", path->bytes, strerror(errno));
        close(fd);
        return id;
    }
    sl_fd_register(fd);
    w->fd = fd;
    return id;
}

void sl_dbus_retain(int64_t id) {
    pthread_mutex_lock(&lock);
    const int64_t at = id & 0xFFFFFFFF;
    if (id >= 0 && at < wire_count && generations[at] == (uint32_t)(id >> 32) && wires[at]) wires[at]->refs++;
    pthread_mutex_unlock(&lock);
}

/* Only the thread that opened it releases it for the last time: it's registered there, with the tasks that read and write it. */
void sl_dbus_release(int64_t id) {
    Wire *gone = NULL;
    pthread_mutex_lock(&lock);
    const int64_t at = id & 0xFFFFFFFF;
    if (id >= 0 && at < wire_count && generations[at] == (uint32_t)(id >> 32) && wires[at] && --wires[at]->refs == 0) {
        gone = wires[at];
        wires[at] = NULL;
        if (gone->fd >= 0) {
            sl_fd_forget(gone->fd);
            close(gone->fd);
        }
    }
    pthread_mutex_unlock(&lock);
    if (!gone) return;
    sl_release(gone->failure);
    free(gone->bytes);
    free(gone);
}

SlString *sl_dbus_failure(int64_t id) {
    Wire *w = held(id);
    if (!w) return sl_string_copy("this connection is closed", 25);
    if (w->failure) sl_retain(w->failure);
    return w->failure;
}

void sl_dbus_shutdown(int64_t id) {
    pthread_mutex_lock(&lock);
    const int64_t at = id & 0xFFFFFFFF;
    if (id >= 0 && at < wire_count && generations[at] == (uint32_t)(id >> 32) && wires[at] && wires[at]->fd >= 0) shutdown(wires[at]->fd, SHUT_RDWR);
    pthread_mutex_unlock(&lock);
}

/* Parks until it may be ready, and says whether it is. Only saying who this is has a deadline, since a bus that never answers would hold `connect` forever. */
static bool wait_for(Wire *w, bool write, uint64_t deadline) {
    const SlFdWait waited = sl_fd_wait(w->fd, write, deadline);
    if (waited == SL_FD_TIMEOUT) fail(w, "the bus didn't answer in time");
    return waited == SL_FD_READY;
}

/* Reads once more into the buffer, parking until there's something, and says whether it got anything. */
static bool fill(Wire *w, uint64_t deadline) {
    if (w->fd < 0 || w->ended || w->failure) return false;
    if (w->capacity - w->to < READ_SIZE) {
        if (w->from > 0) {
            memmove(w->bytes, w->bytes + w->from, w->to - w->from);
            w->to -= w->from;
            w->from = 0;
        }
        if (w->capacity - w->to < READ_SIZE) {
            const size_t capacity = w->capacity ? w->capacity * 2 : READ_SIZE * 2;
            char *more = realloc(w->bytes, capacity);
            if (!more) sl_panic("dbus", "out of memory");
            w->bytes = more;
            w->capacity = capacity;
        }
    }
    for (;;) {
        const ssize_t got = read(w->fd, w->bytes + w->to, w->capacity - w->to);
        if (got > 0) {
            w->to += (size_t)got;
            return true;
        }
        if (got == 0) {
            w->ended = true;
            return false;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_for(w, false, deadline)) return false;
            continue;
        }
        if (errno == ECONNRESET) {
            w->ended = true;
            return false;
        }
        fail(w, "the connection broke: %s", strerror(errno));
        return false;
    }
}

/* Frees what a buffer grew for a line: a message's body goes around the buffer, and a long-lived connection shouldn't keep a large one. */
static void shrink(Wire *w) {
    if (w->capacity > READ_SIZE * 2 && w->to - w->from <= READ_SIZE) {
        memmove(w->bytes, w->bytes + w->from, w->to - w->from);
        w->to -= w->from;
        w->from = 0;
        char *less = realloc(w->bytes, READ_SIZE * 2);
        if (less) {
            w->bytes = less;
            w->capacity = READ_SIZE * 2;
        }
    }
}

SlString *sl_dbus_read(int64_t id, int64_t count) {
    Wire *w = held(id);
    if (!w || count < 0) return NULL;
    if (count <= READ_SIZE) {
        while ((int64_t)(w->to - w->from) < count) {
            if (!fill(w, 0)) return NULL;
        }
        SlString *some = sl_string_copy(count ? w->bytes + w->from : "", count);
        w->from += (size_t)count;
        return some;
    }
    /* A large one goes straight into what's handed back, so it's copied once. */
    char *into = malloc((size_t)count + 1);
    if (!into) sl_panic("dbus", "out of memory");
    size_t have = w->to - w->from;
    if (have > (size_t)count) have = (size_t)count;
    memcpy(into, w->bytes + w->from, have);
    w->from += have;
    while (have < (size_t)count) {
        if (w->fd < 0 || w->ended || w->failure) {
            free(into);
            return NULL;
        }
        const ssize_t got = read(w->fd, into + have, (size_t)count - have);
        if (got > 0) {
            have += (size_t)got;
            continue;
        }
        if (got == 0 || (got < 0 && errno == ECONNRESET)) {
            w->ended = true;
            continue;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_for(w, false, 0)) {
                free(into);
                return NULL;
            }
            continue;
        }
        fail(w, "the connection broke: %s", strerror(errno));
    }
    into[count] = 0;
    shrink(w);
    return sl_string_take(into, count);
}

bool sl_dbus_skip(int64_t id, int64_t count) {
    Wire *w = held(id);
    if (!w || count < 0) return false;
    while (count > 0) {
        if (w->to == w->from && !fill(w, 0)) return false;
        size_t some = w->to - w->from;
        if (some > (size_t)count) some = (size_t)count;
        w->from += some;
        count -= (int64_t)some;
    }
    shrink(w);
    return true;
}

SlString *sl_dbus_read_line(int64_t id, int64_t max, int64_t ns) {
    Wire *w = held(id);
    if (!w) return NULL;
    const uint64_t deadline = sl_deadline_ns(ns);
    size_t looked = 0;
    for (;;) {
        const size_t have = w->to - w->from;
        const char *end = have > looked ? memchr(w->bytes + w->from + looked, '\n', have - looked) : NULL;
        if (end) {
            size_t length = (size_t)(end - (w->bytes + w->from));
            const size_t used = length + 1;
            if (length > 0 && w->bytes[w->from + length - 1] == '\r') length--;
            SlString *line = sl_string_copy_valid(w->bytes + w->from, (int64_t)length);
            w->from += used;
            return line;
        }
        looked = have;
        if ((int64_t)have > max) {
            fail(w, "the bus sent a line of more than %lld bytes while saying who this is", (long long)max);
            return NULL;
        }
        if (!fill(w, deadline)) return NULL;
    }
}

bool sl_dbus_write(int64_t id, const SlString *data) {
    Wire *w = held(id);
    if (!w) return false;
    int64_t done = 0;
    while (done < data->len) {
        if (w->fd < 0 || w->failure) return false;
        const ssize_t wrote = send(w->fd, data->bytes + done, (size_t)(data->len - done), MSG_NOSIGNAL);
        if (wrote > 0) {
            done += wrote;
        } else if (wrote < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (!wait_for(w, true, 0)) return false;
        } else if (wrote < 0 && errno != EINTR) {
            if (errno != EPIPE && errno != ECONNRESET) fail(w, "the connection broke: %s", strerror(errno));
            return false;
        }
    }
    return true;
}
