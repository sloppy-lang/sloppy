/* The C half of `import std/net`: sockets on the reactor, with no protocol on top. Name lookups run on the blocking pool, unless the name is already an address, as
 * sl_dial.h has it with `fetch`. A connection can go over to TLS, through `sl_net_tls_ops`, which sl_net_tls.c fills in only in a program that names what to trust. */
#include "sl_net.h"
#include "sl_dial.h"

#include <arpa/inet.h>
#include <stdarg.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS, which has SO_NOSIGPIPE on each socket */
#endif

enum { READ_SIZE = 64 * 1024, MAX_DATAGRAM = 65536 };

struct SlNet {
    int fd;
    bool ended;
    char *bytes;
    size_t from, to, capacity; /* what's unread is from..to */
    SlString *failure;
    char from_host[INET6_ADDRSTRLEN];
    int from_port;
    _Atomic int64_t timeout_ns; /* how long a read or write can wait for more, or negative for no limit */
    bool timed_out; /* `failure` is only a timeout, and says so once */
    void *tls; /* the session, once `sl_net_start_tls` has made one, through which everything is read and written from then on */
    bool cut; /* a write stopped with part of it sent, so the other end can't tell where the next would start */
    /* Only for a half of a connection that was split. Everything above is then only touched by the one task inside a call on this half. */
    struct Split *split;
    bool writes; /* which half */
    bool was_split; /* on the connection the halves came from */
    char *why; /* what went wrong, kept as C's text, as a string made on one thread can't be released on another */
    bool why_once; /* a timeout, which is said once */
    void *thread; /* whose reactor it last waited on */
    uint64_t looking_since; /* when it started looking again for what the other half is waiting for too */
};

/* What the two halves of a split connection share. Any task on any thread can be in a call on one half while another is in a call on the other, and either can be
 * closed or dropped from anywhere, so all of this is atomic or under `lock`. */
typedef struct Split {
    int fd;
    _Atomic int held; /* halves not yet dropped: this is freed with the last */
    _Atomic int using; /* calls that have the descriptor in hand, or FD_CLOSED once it's closed, which waits for there to be none */
    _Atomic bool closed[2], busy[2]; /* by direction, reading then writing: closed here, so calls are refused and one that's waiting is woken; a task is in a call on it */
    struct { void *thread; uint64_t epoch; } parked[2]; /* by side of the descriptor, reading then writing, under `lock`: the thread a task is parked on for it,
                                                        * as `sl_fd_thread` names it, or NULL, and that thread's `sl_fd_epoch` for the descriptor */
    _Atomic bool stopped; /* both halves were closed at once, which stops a write in flight where closing the writing half alone lets it finish */
    _Atomic bool shut; /* the other end has been told nothing more is coming, or as much of that as could be said */
    _Atomic bool cut; /* the writing half stopped part-way through a write, so there's no saying goodbye in TLS after it */
    pthread_mutex_t lock; /* held around each call into the TLS session, which isn't safe from two threads at once, and around `threads` and `parked` */
    void *tls;
    void **threads; /* whose reactors have the descriptor */
    int thread_count;
    int forks; /* `sl_forks` when it was split: a process forked since has the descriptor and none of the tasks or reactors, so it leaves all of this alone */
    SlNet *writer; /* until `sl_net_split_writer` takes it */
    /* How a half waits for the descriptor. Only `sl_net_split` names it, so a program that splits nothing links none of it, which a call from `wait_for` would. */
    bool (*wait)(SlNet *h, bool write);
    char peer[INET6_ADDRSTRLEN + 8];
} Split;
enum { FD_CLOSED = INT32_MIN };

/* Whether a direction is closed here. Closing both sets `stopped` before it closes each direction, and a call that's waiting gives up as soon as it sees
 * `stopped`. So a call that gave up has to find its direction closed too, or a read stopped that way would look like the other end hanging up. */
static bool side_closed(Split *sp, bool write) { return atomic_load(&sp->stopped) || atomic_load(&sp->closed[write]); }

const SlNetTlsOps *sl_net_tls_ops;

static SlNet *new_socket(void) {
    SlNet *s = calloc(1, sizeof *s);
    if (!s) sl_panic("net", "out of memory");
    s->fd = -1;
    s->timeout_ns = -1;
    return s;
}

__attribute__((format(printf, 2, 3))) static void fail(SlNet *s, const char *format, ...) {
    if (s->failure) return;
    char text[512];
    va_list args;
    va_start(args, format);
    vsnprintf(text, sizeof text, format, args);
    va_end(args);
    s->failure = sl_string_copy_valid(text, (int64_t)strlen(text));
}

SlString *sl_net_failure(SlNet *s) {
    SlString *failure = s->failure;
    if (s->timed_out) { /* said once, then handed over, as the connection is still fine */
        s->failure = NULL;
        s->timed_out = false;
        return failure;
    }
    if (failure) sl_retain(failure);
    return failure;
}

void sl_net_set_timeout(SlNet *s, int64_t ns) { s->timeout_ns = ns; }

/* Waits until it may be ready, and says whether it is. Past the timeout, `failure` says so. */
static bool wait_for(SlNet *s, int fd, bool write) {
    if (s->split) return s->split->wait(s, write);
    const SlFdWait waited = sl_fd_wait(fd, write, s->timeout_ns < 0 ? 0 : sl_deadline_ns(s->timeout_ns));
    if (waited == SL_FD_TIMEOUT) {
        fail(s, "timed out");
        s->timed_out = true;
    }
    return waited == SL_FD_READY;
}

/* Before a socket is closed. Closing one with something unread in it makes the system reset the connection, which can throw away what this end had queued to send,
 * its end included. A TLS 1.3 server's session tickets, which a client that never reads never takes, are enough. So what's there is read and dropped first, up to
 * 64 KiB: an end that's still sending more than that is reset. */
static void drop_unread(int fd) {
    char unread[4096];
    for (int i = 0; i < 16 && sl_io_read(fd, unread, sizeof unread) > 0; i++) {}
}

void sl_net_close(SlNet *s) {
    if (s->fd < 0) return;
    if (s->tls) sl_net_tls_ops->finish(s->tls);
    drop_unread(s->fd);
    sl_fd_forget(s->fd);
    sl_io_close(s->fd);
    s->fd = -1;
}

void sl_net_free(SlNet *s) {
    sl_net_close(s);
    if (s->tls) sl_net_tls_ops->close(s->tls);
    sl_release(s->failure);
    free(s->bytes);
    free(s);
}

static void make_ready(int fd) {
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
}

/* Where `host` is, by `deadline`, or with no limit if that's 0. NULL after saying why on `s`, or saying nothing if it's being cancelled. */
static struct addrinfo *resolve(SlNet *s, const SlString *host, int64_t port, int type, bool passive, uint64_t deadline) {
    if (port < 0 || port > 65535) {
        fail(s, "%lld isn't a port", (long long)port);
        return NULL;
    }
    char service[8];
    snprintf(service, sizeof service, "%d", (int)port);
    const struct addrinfo numeric = {.ai_socktype = type, .ai_flags = (passive ? AI_PASSIVE : 0) | AI_NUMERICHOST};
    struct addrinfo *found = NULL;
    if (getaddrinfo(host->len ? host->bytes : NULL, service, &numeric, &found) == 0) return found; /* an address needs no looking up, and doesn't wait for anything */
    SlFdWait waited;
    int error;
    found = sl_dial_lookup(host->len ? host->bytes : NULL, (int)port, type, passive, deadline, &waited, &error);
    if (found) return found;
    if (waited == SL_FD_TIMEOUT) {
        fail(s, "can't find `%s`: looking it up took longer than the timeout", host->bytes);
    } else if (waited == SL_FD_READY && error) {
        fail(s, "can't find `%s`: %s", host->bytes, gai_strerror(error));
    } else if (waited == SL_FD_READY) {
        fail(s, "can't look up `%s`: there are no descriptors or memory left to do it with", host->bytes);
    }
    return NULL;
}

/* The timeout is for all of it, looking the name up included, and the time that's left is shared out among the name's addresses. */
SlNet *sl_net_connect(const SlString *host, int64_t port, int64_t ns) {
    SlNet *s = new_socket();
    const uint64_t deadline = ns < 0 ? 0 : sl_deadline_ns(ns);
    struct addrinfo *found = resolve(s, host, port, SOCK_STREAM, false, deadline);
    if (!found) return s;
    int error = 0;
    s->fd = sl_dial(found, deadline, &error);
    freeaddrinfo(found);
    if (s->fd < 0 && !sl_unwinding) fail(s, "can't connect to %s:%lld: %s", host->bytes, (long long)port, strerror(error));
    return s;
}

SlNet *sl_net_connect_unix(const SlString *path, bool abstract) {
    SlNet *s = new_socket();
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    const size_t room = sizeof a.sun_path - 1; /* a path ends with a NUL, and an abstract name starts with one */
    if (path->len == 0 || (size_t)path->len > room) {
        fail(s, "`%.200s` can't be a socket's %s: it has to be from 1 to %zu bytes", path->bytes, abstract ? "abstract name" : "path", room);
        return s;
    }
    memcpy(a.sun_path + (abstract ? 1 : 0), path->bytes, (size_t)path->len);
    /* An abstract name is only as long as it is, where a path can be followed by the rest of the zeros. */
    const socklen_t length = abstract ? (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)path->len) : (socklen_t)sizeof a;
    const int fd = sl_io_socket(AF_UNIX, SOCK_STREAM);
    if (fd < 0) {
        fail(s, "can't make a socket: %s", strerror(errno));
        return s;
    }
    make_ready(fd);
    /* A Unix socket connects at once or not at all: EAGAIN is a listener whose queue is full. */
    int r;
    do r = sl_io_connect(fd, (struct sockaddr *)&a, length);
    while (r != 0 && errno == EINTR);
    if (r != 0) {
        fail(s, "can't connect to %s`%.200s`: %s", abstract ? "the abstract socket " : "", path->bytes, strerror(errno));
        sl_io_close(fd);
        return s;
    }
    sl_fd_register(fd);
    s->fd = fd;
    return s;
}

static SlNet *bound(const SlString *host, int64_t port, int type) {
    SlNet *s = new_socket();
    struct addrinfo *found = resolve(s, host, port, type, true, 0);
    if (!found) return s;
    int error = 0;
    for (const struct addrinfo *a = found; a && s->fd < 0; a = a->ai_next) {
        const int fd = sl_io_socket(a->ai_family, a->ai_socktype);
        if (fd < 0) {
            error = errno;
            continue;
        }
        make_ready(fd);
        /* A listener can start again on its port while the last one's connections wait out TIME_WAIT. For UDP, SO_REUSEADDR lets two sockets share a port,
         * and Linux then gives one asked to bind port 0 a port another such socket has: a lookup's socket got a fake name server's port in another
         * program, which heard the answers meant for it. */
        int on = 1;
        if (type == SOCK_STREAM) setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
        if (sl_io_bind(fd, a->ai_addr, a->ai_addrlen) != 0 || (type == SOCK_STREAM && sl_io_listen(fd, 128) != 0)) {
            error = errno;
            sl_io_close(fd);
            continue;
        }
        sl_fd_register(fd);
        s->fd = fd;
    }
    freeaddrinfo(found);
    if (s->fd < 0) fail(s, "can't listen on %s:%lld: %s", host->len ? host->bytes : "*", (long long)port, strerror(error));
    return s;
}

SlNet *sl_net_listen(const SlString *host, int64_t port) { return bound(host, port, SOCK_STREAM); }
SlNet *sl_net_udp(const SlString *host, int64_t port) { return bound(host, port, SOCK_DGRAM); }

SlNet *sl_net_accept(SlNet *listener) {
    SlNet *s = new_socket();
    for (;;) {
        if (listener->fd < 0) {
            fail(s, "this listener is closed");
            return s;
        }
        const int fd = sl_io_accept(listener->fd);
        if (fd >= 0) {
            make_ready(fd);
            int on = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
            sl_fd_register(fd);
            s->fd = fd;
            return s;
        }
        if (errno == EINTR || errno == ECONNABORTED) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_for(listener, listener->fd, false)) {
                if (listener->timed_out) {
                    listener->timed_out = false;
                    sl_release(listener->failure);
                    listener->failure = NULL;
                    fail(s, "timed out");
                }
                return s;
            }
            continue;
        }
        fail(s, "can't accept a connection: %s", strerror(errno));
        return s;
    }
}

static void named(const struct sockaddr_storage *a, char *host, size_t size, int *port) {
    if (a->ss_family == AF_INET6) {
        const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)a;
        inet_ntop(AF_INET6, &v6->sin6_addr, host, (socklen_t)size);
        *port = ntohs(v6->sin6_port);
    } else {
        const struct sockaddr_in *v4 = (const struct sockaddr_in *)a;
        inet_ntop(AF_INET, &v4->sin_addr, host, (socklen_t)size);
        *port = ntohs(v4->sin_port);
    }
}

int64_t sl_net_port(SlNet *s) {
    struct sockaddr_storage a;
    socklen_t size = sizeof a;
    if (s->fd < 0 || sl_io_getsockname(s->fd, (struct sockaddr *)&a, &size) != 0) return -1;
    char host[INET6_ADDRSTRLEN];
    int port = -1;
    named(&a, host, sizeof host, &port);
    return port;
}

SlString *sl_net_peer(SlNet *s) {
    struct sockaddr_storage a;
    socklen_t size = sizeof a;
    if (s->fd < 0 || sl_io_getpeername(s->fd, (struct sockaddr *)&a, &size) != 0 || (a.ss_family != AF_INET && a.ss_family != AF_INET6)) return sl_string_copy("", 0);
    char host[INET6_ADDRSTRLEN], text[INET6_ADDRSTRLEN + 8];
    int port = 0;
    named(&a, host, sizeof host, &port);
    snprintf(text, sizeof text, "%s:%d", host, port);
    return sl_string_copy(text, (int64_t)strlen(text));
}

/* Waits for what a TLS call said it needs, and says whether to call it again. */
static bool tls_wait(SlNet *s, int io, char *why) {
    switch (io) {
    case SL_NET_TLS_WANT_READ: return wait_for(s, s->fd, false);
    case SL_NET_TLS_WANT_WRITE: return wait_for(s, s->fd, true);
    case SL_NET_TLS_EOF: s->ended = true; return false;
    case SL_NET_TLS_CUT_SHORT:
        fail(s, "the connection ended without TLS saying so, so what came may be cut short");
        return false;
    default: fail(s, "%s", why); return false;
    }
}

/* The halves of a split connection call into one TLS session, each from its own thread, and OpenSSL's isn't safe from two at once. So each call is made under the lock,
 * and no wait is: a call says what it's waiting for and the lock is given up before the task parks. */
static void tls_lock(SlNet *s) {
    if (s->split) pthread_mutex_lock(&s->split->lock);
}

static void tls_unlock(SlNet *s) {
    if (s->split) pthread_mutex_unlock(&s->split->lock);
}

static bool fill_tls(SlNet *s) {
    for (;;) {
        char why[256] = "";
        size_t got = 0;
        tls_lock(s);
        const int io = sl_net_tls_ops->read(s->tls, s->bytes + s->to, s->capacity - s->to, &got, why, sizeof why);
        tls_unlock(s);
        if (io == SL_NET_TLS_DONE) {
            s->to += got;
            return true;
        }
        if (!tls_wait(s, io, why)) return false;
    }
}

/* Reads once more, parking until there's something, and says whether it got anything. */
static bool fill(SlNet *s) {
    if (s->fd < 0 || s->ended || s->failure) {
        if (s->fd < 0 && !s->ended) fail(s, "this connection is closed");
        return false;
    }
    if (s->capacity - s->to < READ_SIZE) {
        if (s->from > 0) {
            memmove(s->bytes, s->bytes + s->from, s->to - s->from);
            s->to -= s->from;
            s->from = 0;
        }
        if (s->capacity - s->to < READ_SIZE) {
            s->capacity = s->capacity ? s->capacity * 2 : READ_SIZE * 2;
            s->bytes = realloc(s->bytes, s->capacity);
            if (!s->bytes) sl_panic("net", "out of memory");
        }
    }
    if (s->tls) return fill_tls(s);
    for (;;) {
        const ssize_t got = sl_io_read(s->fd, s->bytes + s->to, s->capacity - s->to);
        if (got > 0) {
            s->to += (size_t)got;
            return true;
        }
        if (got == 0) {
            /* A half that was closed here is told the same by the system, and that isn't the other end having no more to say: what came before it isn't a last line. */
            if (s->split && side_closed(s->split, false)) return false;
            s->ended = true;
            return false;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_for(s, s->fd, false)) return false;
            continue;
        }
        fail(s, "the connection broke: %s", strerror(errno));
        return false;
    }
}

SlString *sl_net_read(SlNet *s) {
    if (s->to == s->from && !fill(s)) return NULL;
    SlString *some = sl_string_copy(s->bytes + s->from, (int64_t)(s->to - s->from));
    s->from = s->to;
    return some;
}

SlString *sl_net_read_line(SlNet *s, int64_t max) {
    size_t looked = 0; /* past `from`, since `fill` can move what's unread */
    for (;;) {
        const size_t have = s->to - s->from;
        const char *end = have > looked ? memchr(s->bytes + s->from + looked, '\n', have - looked) : NULL;
        if (end) {
            size_t length = (size_t)(end - (s->bytes + s->from));
            const size_t used = length + 1;
            if (length > 0 && s->bytes[s->from + length - 1] == '\r') length--;
            if ((int64_t)length > max) {
                fail(s, "a line came to more than %lld bytes, which is `readLine`'s `max`: `conn.readLine(max: ...)` takes a longer one", (long long)max);
                return NULL;
            }
            SlString *line = sl_string_copy_valid(s->bytes + s->from, (int64_t)length);
            s->from += used;
            return line;
        }
        looked = have;
        if ((int64_t)have > max + 2) {
            fail(s, "a line came to more than %lld bytes, which is `readLine`'s `max`: `conn.readLine(max: ...)` takes a longer one", (long long)max);
            return NULL;
        }
        if (!fill(s)) break;
    }
    if (s->to == s->from) return NULL;
    if (s->ended) { /* what's after the last line break is a line too */
        SlString *last = sl_string_copy_valid(s->bytes + s->from, (int64_t)(s->to - s->from));
        s->from = s->to;
        return last;
    }
    return NULL;
}

SlString *sl_net_read_exactly(SlNet *s, int64_t count) {
    while ((int64_t)(s->to - s->from) < count) {
        if (fill(s)) continue;
        if (s->ended && !s->failure) fail(s, "the connection ended after %lld of %lld bytes", (long long)(s->to - s->from), (long long)count);
        return NULL;
    }
    SlString *some = sl_string_copy(count ? s->bytes + s->from : "", count);
    s->from += (size_t)count;
    return some;
}

/* Whether a write stopped part-way before, after which nothing more is written, TLS's handshake included. That's said each time it's asked, and not kept, as
 * reading is none the worse for it. */
static bool cut_before(SlNet *s) {
    if (!s->cut) return false;
    if (!s->failure) {
        fail(s, "an earlier write stopped part-way, so the other end can't tell where the next would start");
        s->timed_out = true;
    }
    return true;
}

bool sl_net_write(SlNet *s, const SlString *data) {
    if (cut_before(s)) return false;
    if (s->tls) {
        if (s->fd < 0 || s->failure) {
            fail(s, "this connection is closed");
            return false;
        }
        for (;;) {
            char why[256] = "";
            tls_lock(s);
            const int io = data->len ? sl_net_tls_ops->write(s->tls, data->bytes, (size_t)data->len, why, sizeof why) : SL_NET_TLS_DONE;
            tls_unlock(s);
            if (io == SL_NET_TLS_DONE) return true;
            s->cut = true; /* a record may be part-sent, and OpenSSL takes nothing else until these bytes are given to it again */
            if (io == SL_NET_TLS_EOF) {
                fail(s, "the other end closed the connection");
                return false;
            }
            if (!tls_wait(s, io, why)) return false;
            s->cut = false;
        }
    }
    int64_t done = 0;
    while (done < data->len) {
        if (s->fd < 0) {
            fail(s, "this connection is closed");
            return false;
        }
        const ssize_t wrote = sl_io_write(s->fd, data->bytes + done, (size_t)(data->len - done));
        if (wrote > 0) {
            done += wrote;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_for(s, s->fd, true)) {
                s->cut = done > 0;
                return false;
            }
        } else if (errno != EINTR) {
            fail(s, "the connection broke: %s", strerror(errno));
            return false;
        }
    }
    return true;
}

void sl_net_close_write(SlNet *s) {
    if (s->fd < 0) return;
    if (s->tls && !s->cut) sl_net_tls_ops->finish(s->tls);
    sl_io_shutdown(s->fd, SHUT_WR);
}

/* A connection goes over to TLS where it stands. Anything already read and not yet taken came before TLS, from anyone who could reach the connection, so it's refused
 * rather than read as if TLS had protected it: STARTTLS has had that hole in more than one mail server. */
bool sl_net_start_tls(SlNet *s, int64_t config, const SlString *host) {
    if (s->fd >= 0 && cut_before(s)) return false;
    if (s->fd < 0 || s->failure) {
        fail(s, "this connection is closed");
        return false;
    }
    if (s->tls) {
        fail(s, "this connection has TLS already");
        return false;
    }
    if (!sl_net_tls_ops || config <= 0) {
        fail(s, "this program has no TLS: `net.systemCerts()` or `net.caFile(path)` gives it some");
        return false;
    }
    if (s->to != s->from) {
        fail(s, "the other end sent more before TLS started, which could have come from anyone on the way, so the connection can't be trusted");
        return false;
    }
    if (memchr(host->bytes, 0, (size_t)host->len) || host->len == 0) {
        fail(s, "`%.200s` can't be a host to check a certificate against", host->bytes);
        return false;
    }
    char why[256] = "";
    SlFdWait waited;
    if (!sl_net_tls_ops->ready(config, s->timeout_ns < 0 ? 0 : sl_deadline_ns(s->timeout_ns), why, sizeof why, &waited)) {
        if (waited == SL_FD_TIMEOUT) {
            fail(s, "loading the certificates to trust took longer than the timeout");
        } else if (waited == SL_FD_READY) {
            fail(s, "%s", why);
        }
        return false;
    }
    struct in6_addr v6;
    struct in_addr v4;
    const bool is_ip = inet_pton(AF_INET, host->bytes, &v4) == 1 || inet_pton(AF_INET6, host->bytes, &v6) == 1;
    s->tls = sl_net_tls_ops->open(config, s->fd, host->bytes, is_ip, why, sizeof why);
    if (!s->tls) {
        fail(s, "%s", why);
        return false;
    }
    for (;;) {
        const int io = sl_net_tls_ops->handshake(s->tls, why, sizeof why);
        if (io == SL_NET_TLS_DONE) return true;
        if (io == SL_NET_TLS_WANT_READ || io == SL_NET_TLS_WANT_WRITE) {
            if (wait_for(s, s->fd, io == SL_NET_TLS_WANT_WRITE)) continue;
            return false;
        }
        fail(s, "TLS with %.200s failed: %s", host->bytes, why);
        return false;
    }
}

bool sl_net_send_to(SlNet *s, const SlString *data, const SlString *host, int64_t port) {
    if (s->fd < 0) {
        fail(s, "this socket is closed");
        return false;
    }
    if (data->len > MAX_DATAGRAM) {
        fail(s, "a datagram can be up to %d bytes", MAX_DATAGRAM);
        return false;
    }
    struct addrinfo *found = resolve(s, host, port, SOCK_DGRAM, false, 0);
    if (!found) return false;
    bool sent = false;
    for (;;) {
        const ssize_t wrote = sendto(s->fd, data->bytes, (size_t)data->len, MSG_NOSIGNAL, found->ai_addr, found->ai_addrlen);
        if (wrote >= 0) {
            sent = true;
            break;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_for(s, s->fd, true)) break;
            continue;
        }
        fail(s, "can't send to %s:%lld: %s", host->bytes, (long long)port, strerror(errno));
        break;
    }
    freeaddrinfo(found);
    return sent;
}

SlString *sl_net_receive(SlNet *s) {
    char buffer[MAX_DATAGRAM];
    for (;;) {
        if (s->fd < 0) {
            fail(s, "this socket is closed");
            return NULL;
        }
        struct sockaddr_storage a;
        socklen_t size = sizeof a;
        const ssize_t got = recvfrom(s->fd, buffer, sizeof buffer, 0, (struct sockaddr *)&a, &size);
        if (got >= 0) {
            named(&a, s->from_host, sizeof s->from_host, &s->from_port);
            return sl_string_copy(buffer, (int64_t)got);
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_for(s, s->fd, false)) return NULL;
            continue;
        }
        fail(s, "can't receive: %s", strerror(errno));
        return NULL;
    }
}

SlString *sl_net_from_host(SlNet *s) { return sl_string_copy(s->from_host, (int64_t)strlen(s->from_host)); }
int64_t sl_net_from_port(SlNet *s) { return s->from_port; }

/* For `lookup`, which is written in net.slop. Each is only linked by a program that calls it. */
int64_t sl_net_random(void) {
    uint32_t n;
    return getentropy(&n, sizeof n) == 0 ? (int64_t)n : -1;
}

SlString *sl_net_address_bytes(const SlString *text) {
    unsigned char bytes[16];
    if (inet_pton(AF_INET, text->bytes, bytes) == 1) return sl_string_copy((const char *)bytes, 4);
    if (inet_pton(AF_INET6, text->bytes, bytes) == 1) return sl_string_copy((const char *)bytes, 16);
    return NULL;
}

SlString *sl_net_address_text(const SlString *bytes) {
    char text[INET6_ADDRSTRLEN];
    if ((bytes->len != 4 && bytes->len != 16) || !inet_ntop(bytes->len == 4 ? AF_INET : AF_INET6, bytes->bytes, text, sizeof text)) return sl_string_copy("", 0);
    return sl_string_copy(text, (int64_t)strlen(text));
}

/* A connection split into the half that's read and the half that's written, so that a task can sit reading while others write, on any thread. Each half is an `SlNet`
 * of its own, which the calls above read into and write from as they do for a whole connection, with one task in a half at a time. What the halves share is in a `Split`.
 * A program that never splits one links none of this. */
static const char HALF_CLOSED[] = "this half of the connection is closed";

static void half_fail(SlNet *h, const char *why, bool once) {
    char *copy = strdup(why);
    if (!copy) sl_panic("net", "out of memory");
    free(h->why);
    h->why = copy;
    h->why_once = once;
}

/* Takes the descriptor in hand, so it isn't closed, and its number given to something else, before `fd_done`. False if it's closed already. */
static bool fd_use(Split *sp) {
    int using = atomic_load(&sp->using);
    do {
        if (using < 0) return false;
    } while (!atomic_compare_exchange_weak(&sp->using, &using, using + 1));
    return true;
}

/* The socket itself closes once the reading half is closed, the writing half's end has been queued to go to the other end, and no call has it in hand, whichever
 * comes last. What's unread is dropped first, so the system doesn't reset the connection. */
static void fd_done(Split *sp) {
    if (atomic_fetch_sub(&sp->using, 1) != 1 || !atomic_load(&sp->closed[0]) || !atomic_load(&sp->shut)) return;
    int none = 0;
    if (!atomic_compare_exchange_strong(&sp->using, &none, FD_CLOSED)) return;
    drop_unread(sp->fd);
    sl_fd_forget(sp->fd);
    sl_io_close(sp->fd);
}

/* Closes one half to its tasks, for a caller with the descriptor in hand: calls on it are refused from here on, and one that's waiting is woken to look at what
 * `half_stopped` and `half_wait` say of it now. It's woken through the runtime, on whichever thread it's parked, and not by shutting the socket, as systems don't
 * agree on what a shut socket reports: TCP calls one writable, and a Unix socket, which is what a `sim test` has, says nothing until both directions are shut.
 * Whoever is parked on either side is woken, as with TLS a read can be waiting to write and a write to read. One it didn't concern goes back to waiting. */
static void stop_side(Split *sp, bool write) {
    if (atomic_exchange(&sp->closed[write], true) && !atomic_load(&sp->stopped)) return;
    pthread_mutex_lock(&sp->lock);
    void *threads[2] = {sp->parked[0].thread, sp->parked[1].thread};
    const uint64_t epochs[2] = {sp->parked[0].epoch, sp->parked[1].epoch};
    pthread_mutex_unlock(&sp->lock);
    /* The wake is addressed to the descriptor as that thread registered it. By the time another thread gets to it, the task may have left another way and the
     * socket closed, and the number can be a new connection's, whose waiting task this mustn't wake. The epoch tells them apart. */
    for (int side = 0; side < 2; side++) {
        if (threads[side]) sl_fd_wake(threads[side], sp->fd, side == 1, epochs[side]);
    }
}

/* Whether a call that's waiting on this half should give up now. A read does as soon as its half is closed. A write that had begun when its half was closed is
 * let finish, as each write goes out whole, unless both halves were closed at once, which is how a connection is dropped. `half_wait` gives a write that's being
 * let finish a second at a time for the other end to take more, so one to an end that isn't reading doesn't hold the connection open for good. */
static bool half_stopped(SlNet *h) {
    return h->writes ? atomic_load(&h->split->stopped) : side_closed(h->split, false);
}

enum { LAST_WRITE_NS = 1000000000 };

/* Tells the other end nothing more is coming: TLS's goodbye, then the socket's. Only once no write is in flight, which the caller sees to, as a goodbye can't go out
 * in the middle of a record. After a write that stopped part-way there's no goodbye to send, and the other end finds the stream cut short. OpenSSL answers a
 * change of keys the other end asks for with the next write, so after this it answers none, and the reading half goes on: tests/net/tls.slop has servers that ask. */
static void shut_write(Split *sp) {
    if (atomic_exchange(&sp->shut, true)) return;
    if (sp->tls) {
        pthread_mutex_lock(&sp->lock);
        if (!atomic_load(&sp->cut)) sl_net_tls_ops->finish(sp->tls);
        pthread_mutex_unlock(&sp->lock);
    }
    sl_io_shutdown(sp->fd, SHUT_WR);
}

/* A half's wait for the descriptor, on the reactor of whichever thread its task is on. Each thread's reactor wakes one task a side, and with TLS a read can need
 * to write and a write to read, so the two halves can want the same side at once. The first to ask parks on it. The other looks again a millisecond later, which
 * takes something TLS rarely does, such as a TLS 1.2 server asking for a new handshake, with the socket's buffer full.
 *
 * It says where it's parking before it looks at whether its half is closed, and `stop_side` closes before it looks at who's parked, both under the lock. So one
 * of them sees the other: a close either finds this task and wakes it, or came before this looked. */
static bool half_wait(SlNet *h, bool write) {
    Split *sp = h->split;
    int64_t limit = atomic_load(&h->timeout_ns);
    void *here = sl_fd_thread();
    pthread_mutex_lock(&sp->lock);
    const bool parks = !sp->parked[write].thread;
    if (parks) {
        if (h->thread != here) { /* this thread's reactor waits on the descriptor from now on */
            bool known = false;
            for (int i = 0; i < sp->thread_count; i++) known = known || sp->threads[i] == here;
            if (!known) {
                sp->threads = realloc(sp->threads, (size_t)(sp->thread_count + 1) * sizeof *sp->threads);
                if (!sp->threads) sl_panic("net", "out of memory");
                sp->threads[sp->thread_count++] = here;
                sl_fd_join(sp->fd, false);
            }
            h->thread = here;
        }
        sp->parked[write].thread = here;
        sp->parked[write].epoch = sl_fd_epoch(sp->fd);
    }
    pthread_mutex_unlock(&sp->lock);
    /* A write that's being let finish after its half was closed. Looked at after saying where it parks, as the close wakes it to come and look again. */
    const bool last = h->writes && atomic_load(&sp->closed[1]);
    if (last && (limit < 0 || limit > LAST_WRITE_NS)) limit = LAST_WRITE_NS;
    if (!parks) {
        const uint64_t now = sl_now_ns();
        if (!h->looking_since) h->looking_since = now;
        if (limit >= 0 && now - h->looking_since >= (uint64_t)limit) {
            if (!last) {
                fail(h, "timed out");
                h->timed_out = true;
            }
            return false;
        }
        sl_sleep_ns(1000000);
        return !sl_unwinding && !half_stopped(h);
    }
    SlFdWait waited = SL_FD_READY;
    if (!half_stopped(h)) waited = sl_fd_wait(sp->fd, write, limit < 0 ? 0 : sl_deadline_ns(limit));
    pthread_mutex_lock(&sp->lock);
    sp->parked[write].thread = NULL;
    pthread_mutex_unlock(&sp->lock);
    h->looking_since = 0;
    if (waited == SL_FD_TIMEOUT && !last) {
        fail(h, "timed out");
        h->timed_out = true;
    }
    return waited == SL_FD_READY && !half_stopped(h);
}

/* One task is in a half at a time. A second reader would take bytes the first was waiting for, which nothing could put right afterwards, so it's a panic that says
 * so. Writers never meet here: `WriteHalf.write` has them take turns before it calls in.
 *
 * A task that was stopped a moment ago, by a `Cancel` or a time limit, is still in the half until it next runs, on this thread or another, and reading after
 * stopping a reader is how reading is handed from one task to another. So this waits for whoever is in it to leave, which a stopped task does at once, and only one
 * still there a second later was truly reading at the same time. */
static bool half_take(SlNet *h) {
    _Atomic bool *busy = &h->split->busy[h->writes];
    if (!atomic_exchange(busy, true)) return true;
    const uint64_t until = sl_now_ns() + 1000000000ull;
    for (int tries = 0; sl_now_ns() < until; tries++) {
        if (tries < 8) {
            sl_yield();
        } else {
            sl_sleep_ns(200000);
        }
        if (sl_unwinding) return false;
        if (!atomic_exchange(busy, true)) return true;
    }
    sl_panic_soft("net", h->writes ? "two tasks are inside one `net.WriteHalf` at once"
                                   : "two tasks are reading one `net.ReadHalf` at once, and each would get pieces of what the other was waiting for: give the half to one task, and have it pass on what it reads through a `Channel`");
    return false;
}

/* What went wrong in the last call on a half that came back with nothing, on this thread, for `sl_net_half_failure`, which net.slop calls straight after, with
 * nothing in between that could take the task off the thread. It's taken out of the half before the call leaves it, as from then on another task can be in the
 * half before this one asks: a reader that was stopped and has only now run, on another core, would find a timeout there, which is said once, and clear it. */
static _Thread_local char *said;

static void say(char *why) {
    free(said);
    said = why;
}

/* For a call that's leaving the half with nothing to show: what to say, which a timeout says once and the half forgets, and anything else says each time. */
static void tell(SlNet *h) {
    char *why = h->why;
    if (why && h->why_once) {
        h->why = NULL;
        h->why_once = false;
    } else if (why && !(why = strdup(why))) {
        sl_panic("net", "out of memory");
    }
    say(why);
}

static bool half_enter(SlNet *h) {
    Split *sp = h->split;
    if (!half_take(h)) {
        say(NULL);
        return false;
    }
    if (h->why && h->why_once) {
        free(h->why);
        h->why = NULL;
    }
    if (sp->forks != sl_forks && !h->why) half_fail(h, "this connection was split before the process forked, and only the process that split it can use its halves", false);
    if (!h->why) { /* what went wrong before is still what's wrong */
        if (fd_use(sp)) {
            if (!side_closed(sp, h->writes)) {
                h->looking_since = 0;
                return true;
            }
            fd_done(sp);
        }
        half_fail(h, HALF_CLOSED, false);
    }
    tell(h);
    atomic_store(&sp->busy[h->writes], false);
    return false;
}

static void half_leave(SlNet *h, bool worked) {
    Split *sp = h->split;
    if (h->failure) {
        half_fail(h, h->failure->bytes, h->timed_out);
        sl_release(h->failure);
        h->failure = NULL;
        h->timed_out = false;
    }
    if (h->cut) atomic_store(&sp->cut, true);
    if (!worked && side_closed(sp, h->writes)) half_fail(h, HALF_CLOSED, false);
    if (!worked) tell(h);
    fd_done(sp);
    atomic_store(&sp->busy[h->writes], false);
}

SlNet *sl_net_split(SlNet *s) {
    if (s->was_split) return NULL;
    Split *sp = calloc(1, sizeof *sp);
    if (!sp) sl_panic("net", "out of memory");
    SlNet *r = new_socket(), *w = new_socket();
    pthread_mutex_init(&sp->lock, NULL);
    sp->wait = half_wait;
    atomic_init(&sp->held, 2);
    sp->fd = r->fd = w->fd = s->fd;
    sp->tls = r->tls = w->tls = s->tls;
    sp->writer = w;
    r->split = w->split = sp;
    w->writes = true;
    const int64_t limit = atomic_load(&s->timeout_ns);
    atomic_store(&r->timeout_ns, limit);
    atomic_store(&w->timeout_ns, limit);
    sp->forks = sl_forks;
    if (s->fd < 0) { /* closed, or never opened: its halves are closed from the start */
        atomic_store(&sp->using, FD_CLOSED);
        atomic_store(&sp->closed[0], true);
        atomic_store(&sp->closed[1], true);
        atomic_store(&sp->shut, true);
        return r;
    }
    w->cut = s->cut;
    atomic_store(&sp->cut, s->cut);
    SlString *peer = sl_net_peer(s);
    snprintf(sp->peer, sizeof sp->peer, "%s", peer->bytes);
    sl_release(peer);
    r->bytes = s->bytes;
    r->from = s->from;
    r->to = s->to;
    r->capacity = s->capacity;
    r->ended = s->ended;
    sp->threads = malloc(sizeof *sp->threads);
    if (!sp->threads) sl_panic("net", "out of memory");
    sp->threads[sp->thread_count++] = r->thread = w->thread = sl_fd_thread();
    sl_fd_join(s->fd, true);
    s->bytes = NULL;
    s->from = s->to = s->capacity = 0;
    s->fd = -1;
    s->tls = NULL;
    s->was_split = true;
    sl_release(s->failure);
    s->failure = NULL;
    s->timed_out = false;
    fail(s, "this connection was split, and its halves read and write it now");
    return r;
}

SlNet *sl_net_split_writer(SlNet *reader) {
    SlNet *w = reader->split->writer;
    reader->split->writer = NULL;
    return w;
}

/* A half that nothing holds any more is closed, and the last of the two frees what they shared. Nothing here is touched after this half has said it's gone, as
 * the other may be freeing it on another thread. */
void sl_net_half_free(SlNet *h) {
    Split *sp = h->split;
    if (sp->forks == sl_forks && fd_use(sp)) {
        stop_side(sp, h->writes);
        if (h->writes) shut_write(sp); /* nothing holds the half, so no write is in flight */
        fd_done(sp);
    }
    sl_release(h->failure);
    free(h->bytes);
    free(h->why);
    free(h);
    if (atomic_fetch_sub(&sp->held, 1) != 1) return;
    if (sp->tls) sl_net_tls_ops->close(sp->tls);
    pthread_mutex_destroy(&sp->lock);
    free(sp->threads);
    free(sp);
}

void sl_net_half_stop(SlNet *h, bool both) {
    Split *sp = h->split;
    if (sp->forks != sl_forks || !fd_use(sp)) return;
    if (both) atomic_store(&sp->stopped, true);
    stop_side(sp, h->writes);
    if (both) stop_side(sp, !h->writes);
    fd_done(sp);
}

bool sl_net_half_unsaid(SlNet *h) {
    Split *sp = h->split;
    return sp->forks == sl_forks && atomic_load(&sp->closed[1]) && !atomic_load(&sp->shut);
}

void sl_net_half_shut(SlNet *h) {
    Split *sp = h->split;
    if (!sl_net_half_unsaid(h) || !fd_use(sp)) return;
    shut_write(sp);
    fd_done(sp);
}

/* Why the last call on a half failed, as that call left it on this thread, or None if nothing went wrong but its ending, or it was stopped. */
SlString *sl_net_half_failure(SlNet *h) {
    (void)h;
    if (!said) return NULL;
    SlString *why = sl_string_copy_valid(said, (int64_t)strlen(said));
    say(NULL);
    return why;
}

void sl_net_half_timeout(SlNet *h, int64_t ns) { atomic_store(&h->timeout_ns, ns); }

SlString *sl_net_half_peer(SlNet *h) { return sl_string_copy(h->split->peer, (int64_t)strlen(h->split->peer)); }

SlString *sl_net_half_read(SlNet *h) {
    if (!half_enter(h)) return NULL;
    SlString *some = sl_net_read(h);
    half_leave(h, some != NULL);
    return some;
}

SlString *sl_net_half_read_line(SlNet *h, int64_t max) {
    if (!half_enter(h)) return NULL;
    SlString *line = sl_net_read_line(h, max);
    half_leave(h, line != NULL);
    return line;
}

SlString *sl_net_half_read_exactly(SlNet *h, int64_t count) {
    if (!half_enter(h)) return NULL;
    SlString *some = sl_net_read_exactly(h, count);
    half_leave(h, some != NULL);
    return some;
}

bool sl_net_half_write(SlNet *h, const SlString *data) {
    if (!half_enter(h)) return false;
    const bool wrote = sl_net_write(h, data);
    half_leave(h, wrote);
    return wrote;
}
