#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>
#include <sys/stat.h>
#ifdef __linux__
#include <sys/syscall.h> /* for openat2, which only Linux has */
#endif
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <sched.h>
#include <time.h>
#include <unistd.h>

#define SLOPPY_HTTP_INTERNAL
#include "http.h"
#include "sloppy.h"
#include "tasks.h"
#include "websocket.h"

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS doesn't have it. SIGPIPE is ignored from the moment a program listens, so it's only belt and braces */
#endif
#ifndef MSG_MORE
#define MSG_MORE 0 /* nor this, nor sendfile as Linux has it, so a file's bytes are read and written there, after a head of their own */
#endif

/* macOS's sockets, which can be asked for elsewhere to test what's different about them. */
#if defined(__APPLE__) && !defined(SL_BSD_SOCKETS)
#define SL_BSD_SOCKETS
#endif


#define INITIAL_BUFFER 4096
#define MAX_HEADERS 100
#define LINGER_NS 500000000ull
#define BACKLOG 4096
/* How many requests one connection may answer in a row, when they keep arriving, before others get a turn. */
#define BURST 16
#define WS_GIVE_WAY (256 * 1024) /* the bytes a WebSocket's reader takes before it gives way */
/* How many connections to accept in a row before the tasks they started get a turn. */
#define ACCEPT_BURST 16
/* How long a worker has to die for its next restart to be delayed, and what that delay starts at. */
#define QUICK_DEATH_NS 1000000000ull
#define RESTART_DELAY_NS 50000000ull
/* The most TLS puts in one record. A response up to this goes in one, rather than a record each for its head and its body. */
#define TLS_RECORD 16384
/* Under `sloppy run --watch`: how long a client of a process being replaced has for what it sent a moment ago to arrive. */
#define WATCHED_GRACE_MS 100
/* How long a WebSocket that has said it's closing waits for the other side to say so too. */
#define WS_CLOSE_WAIT_MS 1000
/* How often a task looks again while it can't wait on a side of a socket that another task is waiting on. */
#define WS_POLL_MS 1

/* RFC 9110's tchar: what a method or a header's name can be made of. */
static const unsigned char TCHAR[256] = {
    ['0' ... '9'] = 1, ['a' ... 'z'] = 1, ['A' ... 'Z'] = 1, ['!'] = 1, ['#'] = 1, ['$'] = 1, ['%'] = 1, ['&'] = 1, ['\''] = 1,
    ['*'] = 1, ['+'] = 1, ['-'] = 1, ['.'] = 1, ['^'] = 1, ['_'] = 1, ['`'] = 1, ['|'] = 1, ['~'] = 1,
};

int64_t sl_http_scan_head(const char *data, size_t len, size_t *from) {
    size_t i = *from;
    for (;;) {
        const char *newline = i < len ? memchr(data + i, '\n', len - i) : NULL;
        if (!newline) {
            *from = i;
            return 0;
        }
        size_t at = (size_t)(newline - data);
        /* A bare LF is how a smuggled request hides from a stricter server in front, so it's refused rather than tolerated. */
        if (at == i || data[at - 1] != '\r') return -400;
        if (at == i + 1) return (int64_t)at + 1;
        i = at + 1;
    }
}

static bool name_is(const char *name, size_t len, const char *want) {
    return strlen(want) == len && strncasecmp(name, want, len) == 0;
}

/* Whether a comma-separated header value contains this word. */
static bool has_token(const char *value, size_t len, const char *word) {
    size_t n = strlen(word), i = 0;
    while (i < len) {
        while (i < len && (value[i] == ' ' || value[i] == '\t' || value[i] == ',')) i++;
        size_t from = i;
        while (i < len && value[i] != ',') i++;
        size_t to = i;
        while (to > from && (value[to - 1] == ' ' || value[to - 1] == '\t')) to--;
        if (to - from == n && strncasecmp(value + from, word, n) == 0) return true;
    }
    return false;
}

/* Where the CRLF that ends the line at `at` is, or a place with no room for one after it if there's none. A bare CR is part of the line, which the checks on
 * what's in it refuse. */
static size_t line_end_at(const char *d, size_t at, size_t len) {
    for (;;) {
        const char *const cr = at < len ? memchr(d + at, '\r', len - at) : NULL;
        if (!cr) return len;
        const size_t i = (size_t)(cr - d);
        if (i + 1 >= len || d[i + 1] == '\n') return i;
        at = i + 1;
    }
}

int sl_http_parse_head(const char *d, size_t len, HttpHead *h) {
    memset(h, 0, sizeof *h);
    const size_t line_end = line_end_at(d, 0, len);
    if (line_end + 1 >= len) return 400;

    /* method SP target SP version */
    size_t i = 0;
    while (i < line_end && TCHAR[(unsigned char)d[i]]) i++;
    if (i == 0 || i >= line_end || d[i] != ' ') return 400;
    h->method_len = i;
    h->is_head = i == 4 && memcmp(d, "HEAD", 4) == 0;
    size_t target = ++i;
    while (i < line_end && (unsigned char)d[i] > 0x20 && d[i] != 0x7f) i++;
    if (i == target || i >= line_end || d[i] != ' ') return 400;
    size_t target_end = i;
    size_t version = i + 1;
    if (line_end - version != 8 || memcmp(d + version, "HTTP/", 5) != 0 || d[version + 6] != '.') return 400;
    if (d[version + 5] < '0' || d[version + 5] > '9' || d[version + 7] < '0' || d[version + 7] > '9') return 400;
    if (d[version + 5] != '1' || (d[version + 7] != '0' && d[version + 7] != '1')) return 505;
    h->http10 = d[version + 7] == '0';
    /* The absolute form, as `http://host/path`, which a server has to take (RFC 9112, 3.2.2), is routed by its path. `*` isn't routed. The host it names has
     * to be the `Host` header's, below, as over HTTP/2 `:authority` has to be `host`'s. The RFC would have `Host` ignored and the target's host used; a request
     * that names two is refused instead, so the same request means one host to every layer that reads it, and the handler is told that one. Where the
     * authority ends is where the path starts. */
    const char *authority = NULL;
    if (d[target] != '/') {
        size_t scheme = target_end - target > 7 && strncasecmp(d + target, "http://", 7) == 0 ? 7 : target_end - target > 8 && strncasecmp(d + target, "https://", 8) == 0 ? 8 : 0;
        if (!scheme) return 400;
        size_t path = target + scheme;
        while (path < target_end && d[path] != '/' && d[path] != '?' && d[path] != '#') path++;
        if (path >= target_end || d[path] != '/') return 400;
        authority = d + target + scheme;
        target = path;
    }
    h->path_at = target;
    h->path_len = target_end - target;
    for (size_t at = target; at < target_end; at++) {
        if (d[at] == '#') return 400;
        if (d[at] == '?') {
            h->path_len = at - target;
            h->query_at = at + 1;
            h->query_len = target_end - at - 1;
            break;
        }
    }

    bool has_length = false, close = false, keep = false;
    int hosts = 0, count = 0;
    h->headers_at = line_end + 2;
    size_t at = h->headers_at;
    for (;;) {
        if (at + 1 >= len) return 400;
        if (d[at] == '\r' && d[at + 1] == '\n') break;
        if (++count > MAX_HEADERS) return 431;
        const size_t end = line_end_at(d, at, len);
        if (end + 1 >= len) return 400;

        /* A line starting with whitespace (obs-fold) falls out here too, since whitespace isn't a tchar. */
        size_t colon = at;
        while (colon < end && TCHAR[(unsigned char)d[colon]]) colon++;
        if (colon == at || colon >= end || d[colon] != ':') {
            if (d[at] == ' ' || d[at] == '\t') h->why = "a header can't go on over a line that starts with a space or a tab";
            return 400;
        }
        size_t name_len = colon - at;
        size_t from = colon + 1, to = end;
        while (from < to && (d[from] == ' ' || d[from] == '\t')) from++;
        while (to > from && (d[to - 1] == ' ' || d[to - 1] == '\t')) to--;
        if (sl_field_unsafe_at((const unsigned char *)d + from, (const unsigned char *)d + to) != (const unsigned char *)d + to) return 400;
        const char *name = d + at, *value = d + from;
        size_t value_len = to - from;

        if (name_is(name, name_len, "content-length")) {
            if (value_len == 0 || value_len > 18) return 400;
            int64_t parsed = 0;
            for (size_t v = 0; v < value_len; v++) {
                if (value[v] < '0' || value[v] > '9') return 400;
                parsed = parsed * 10 + (value[v] - '0');
            }
            /* Two different lengths are the other classic way to smuggle a request. */
            if (has_length && parsed != h->content_length) return 400;
            has_length = true;
            h->content_length = parsed;
        } else if (name_is(name, name_len, "transfer-encoding")) {
            /* One line that says `chunked`, in any case, is all that's taken: see below. */
            if (h->chunked || !name_is(value, value_len, "chunked")) return 400;
            h->chunked = true;
            h->chunked_at = at;
            h->chunked_len = end + 2 - at;
        } else if (name_is(name, name_len, "connection")) {
            close = close || has_token(value, value_len, "close");
            keep = keep || has_token(value, value_len, "keep-alive");
        } else if (name_is(name, name_len, "host")) {
            hosts++;
            if (authority && (value_len != (size_t)(d + h->path_at - authority) || strncasecmp(value, authority, value_len) != 0)) {
                h->why = "a request's target names one host and its `Host` header another";
                return 400;
            }
        } else if (name_is(name, name_len, "expect")) {
            if (!name_is(value, value_len, "100-continue")) return 417;
            h->expect_continue = true;
        }
        at = end + 2;
    }
    h->headers_len = at - h->headers_at;
    if (hosts > 1 || (hosts == 0 && !h->http10)) {
        h->why = hosts ? "a request has one `Host` header, and this has more" : "an HTTP/1.1 request has a `Host` header, and this has none";
        return 400;
    }
    /*
     * RFC 9112 6.1 and 6.3. A body ends where its chunks say only if `chunked` is the last coding. Without it, nothing says where it ends, and with another
     * coding before it, that would have to be undone, and none are known here. So `Transfer-Encoding` is taken only as one line of `chunked` alone, the one
     * form clients send, as Go does, and anything else is a 400: what's spread over lines, said twice, or empty, which a server in front could read as there
     * being none. The RFC would have a 501 for `gzip, chunked`, which is only a SHOULD, and a 400 closes the connection all the same.
     *
     * Both `Transfer-Encoding` and `Content-Length` are a 400 too, though the RFC also allows going by the first and closing after: they're what a request
     * smuggled past a server in front looks like, as that one may have gone by `Content-Length`, and then running it would run bytes it never saw as a request.
     * No client sends both. Nor is there a `Transfer-Encoding` in HTTP/1.0, so the RFC says to take its framing as broken. Every refusal here ends the
     * connection, as `reject` makes sure, so what's after it is never read as another request.
     */
    if (h->chunked && (has_length || h->http10)) {
        h->why = has_length ? "a body's length is said by `Content-Length` or `Transfer-Encoding`, and this has both" : "HTTP/1.0 has no `Transfer-Encoding`";
        return 400;
    }
    h->keep_alive = !close && (!h->http10 || keep);
    return 0;
}

/*
 * A chunked body, as RFC 9112 7.1 has it:
 *
 *   chunk-size [ chunk-ext ] CRLF, then that many bytes, then CRLF, until a chunk-size of 0
 *   then trailer lines, each `name: value` CRLF, and an empty line, CRLF, that ends the body
 *
 * Where the body ends is what keeps the next request on the connection from being read from the middle of this one, and a server in front of this one may have
 * read the same bytes. So anything that two readers could take two ways is refused, never mended: a line has to end in CRLF, a bare LF or CR being how a smuggled
 * request hides from a stricter reader. A size is 1 to 16 hex digits and nothing else, so no sign, `0x`, space or overflow. A chunk's data has to be followed
 * by CRLF, so data that's longer than its size is caught there. Extensions are checked, with no spaces around their `;` and `=`, and dropped, since none are
 * defined. Trailers are checked and dropped too, as RFC 9110 6.5.1 allows: they arrive after the head a handler has already seen, and a field there must not be
 * taken for one in the head. A CR inside one is refused like any control character, as a reader that ends lines at a CR would see the section end earlier.
 *
 * A connection decodes in place, in its buffer, as bytes arrive: see `conn_dechunk`. Nothing here depends on where reads were cut, which tests/run/http.slop
 * checks by giving the same bodies whole and in pieces.
 */
enum { CHUNK_SIZE, CHUNK_DATA, CHUNK_DATA_END, CHUNK_TRAILER, CHUNK_DONE };
/* The longest a size line can be, extensions and CRLF included. */
#define CHUNK_LINE_MOST 4096
/* Framing a body can have beyond what its data allows for, as Go has it: 16 bytes for each chunk and two for each byte in it, which one-byte chunks never
 * reach, as they take 5. Extensions are what it bounds, since otherwise a client could send any amount of them for each byte of the body. */
#define CHUNK_EXCESS_MOST 16384

/* Whatever can be in a field's value or a quoted string, or be escaped in one: anything but a control character, with a tab allowed. */
static bool visible(unsigned char ch) { return ch == '\t' || (ch >= 0x20 && ch != 0x7f); }

/* chunk-ext = *( ";" name [ "=" value ] ), where a name is a token and a value is a token or a quoted string. RFC 9112 also allows spaces and tabs around the
 * `;` and `=`, which are refused here, as Node's llhttp and Go refuse them: no client sends any, and each place that allows them is one where readers differ. */
static bool chunk_ext_ok(const unsigned char *p, size_t n) {
    size_t i = 0;
    while (i < n) {
        if (p[i++] != ';') return false;
        size_t from = i;
        while (i < n && TCHAR[p[i]]) i++;
        if (i == from) return false;
        if (i == n || p[i] != '=') continue;
        i++;
        if (i < n && p[i] == '"') {
            for (i++;; i++) {
                if (i == n) return false;
                if (p[i] == '"') break;
                if (p[i] == '\\' && ++i == n) return false;
                if (!visible(p[i])) return false;
            }
            i++;
        } else {
            from = i;
            while (i < n && TCHAR[p[i]]) i++;
            if (i == from) return false;
        }
    }
    return true;
}

static int hex_digit(unsigned char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    ch |= 0x20;
    return ch >= 'a' && ch <= 'f' ? ch - 'a' + 10 : -1;
}

/* Every server has this, as any can be sent a chunked body, so it's built for size: what it does for each byte of data is a memmove. */
__attribute__((cold, minsize)) int sl_http_dechunk(HttpChunks *s, char *d, size_t len, size_t *in_at, size_t *out_at, uint64_t most, size_t most_trailers) {
    size_t in = *in_at, out = *out_at;
    int status = 0;
    while (status == 0 && in < len) {
        if (s->state == CHUNK_DATA) {
            const size_t n = len - in < s->left ? len - in : (size_t)s->left;
            memmove(d + out, d + in, n);
            in += n;
            out += n;
            s->left -= n;
            if (s->left == 0) s->state = CHUNK_DATA_END;
            continue;
        }
        if (s->state == CHUNK_DATA_END) {
            if (len - in < 2) break;
            if (d[in] != '\r' || d[in + 1] != '\n') status = 400; /* the chunk is longer than its size said */
            in += 2;
            s->state = CHUNK_SIZE;
            continue;
        }
        /* A line, which is a size or a trailer, or the empty line after the trailers. One that's still arriving is looked through only once. */
        const bool sizing = s->state == CHUNK_SIZE;
        const size_t most_line = sizing ? CHUNK_LINE_MOST : most_trailers - s->trailers;
        const char *lf = memchr(d + in + s->scanned, '\n', len - in - s->scanned);
        const size_t line = lf ? (size_t)(lf - (d + in)) + 1 : len - in + 1; /* with its LF, or at least that */
        if (line > most_line) {
            status = sizing ? 400 : 431;
            break;
        }
        if (!lf) {
            s->scanned = len - in;
            break;
        }
        s->scanned = 0;
        if (line < 2 || d[in + line - 2] != '\r') {
            status = 400;
            break;
        }
        const unsigned char *at = (const unsigned char *)d + in;
        const size_t n = line - 2;
        in += line;
        if (!sizing) {
            s->trailers += line;
            if (n == 0) {
                s->state = CHUNK_DONE;
                status = 1;
                break;
            }
            /* name ":" value, as in a head, and a line that starts with a space, which would be obs-fold, has no name. */
            size_t i = 0;
            while (i < n && TCHAR[at[i]]) i++;
            if (i == 0 || i == n || at[i] != ':') status = 400;
            while (++i < n && status == 0) {
                if (!visible(at[i])) status = 400;
            }
            continue;
        }
        /* Past 16 digits the size wraps, and it's refused for having them. */
        size_t digits = 0;
        uint64_t size = 0;
        for (int digit; digits < n && (digit = hex_digit(at[digits])) >= 0; digits++) size = size << 4 | (uint64_t)digit;
        if (digits == 0 || digits > 16 || !chunk_ext_ok(at + digits, n - digits)) {
            status = 400;
            break;
        }
        /* As soon as it's known, so a client is never read from for a body that's already too long. `total` is never over `most`. */
        if (size > most - s->total) {
            status = 413;
            break;
        }
        /* What's over 16 bytes and twice the size, if anything is, to the byte. Taking the size away twice, each time only from more than it, keeps a huge
         * size from wrapping, where doubling it could. */
        const uint64_t excess = (uint64_t)s->excess + line + 2;
        s->excess = excess > 16 && excess - 16 > size && excess - 16 - size > size ? (int64_t)(excess - 16 - 2 * size) : 0;
        if (s->excess > CHUNK_EXCESS_MOST) {
            status = 400;
            break;
        }
        s->total += size;
        s->left = size;
        s->state = size ? CHUNK_DATA : CHUNK_TRAILER;
    }
    *in_at = in;
    *out_at = out;
    return status;
}

/* A `Server` holds an index into this, because a descriptor's number gets reused once it's closed. */
typedef struct Bound {
    int fd; /* what this thread accepts on. With workers, the first thread only uses it to say which port */
    int workers;
    int *sockets; /* one per worker, or one that they all share. They're opened here so that nothing can fail later, and so a crash loses no queue */
    int socket_count;
    struct sockaddr_in address;
    int64_t tls; /* from sl_http_tls_load, and 0 for none. Loaded once, so workers share what resumes a session */
    HttpConn *connections;
    int64_t active; /* more than that list: a connection's task may not have started yet */
    bool serving, closed, ending_idle;
    bool looks_for_stop; /* there was no stack for the task that waits for a stop of the program, so accepting looks for one now and then */
    _Atomic bool stopping; /* asked to stop, on the first thread's: responses from here on say `Connection: close`, though it may still be accepting for a while */
    _Atomic bool stopped; /* told to, by `server.stop()` on any thread, which goes by the first thread's */
    _Atomic int running; /* how many of its workers are still going, on the first thread's */
    _Atomic int64_t open_connections; /* the whole server's, on the first thread's, so that `maxConnections` means what it says */
    /* Bytes of request bodies its connections hold, and `maxBodiesHeld`, on the first thread's, so that all of its workers share one budget: see `hold`. */
    _Atomic int64_t held;
    int64_t max_held;
    bool adopted; /* what a worker thread has of a listener on the thread that bound it */
} Bound;
/* Each thread has its own bound listeners, a worker's being a copy of the binding thread's, so a connection stays with its thread and nothing here needs a lock. */
static _Thread_local Bound *bound;
static _Thread_local int64_t bound_count;
/* The first thread's, which the others use for what belongs to the whole server. So it's made once at this size and never moves; only the pages used cost anything. */
enum { MOST_BOUND = 1 << 16 };
static Bound *bound_first;
static _Atomic int64_t bound_first_count; /* how many can be looked at from another thread */
static pthread_mutex_t bound_first_sockets = PTHREAD_MUTEX_INITIALIZER; /* so `stop` on another thread can't reach a closed socket, whose number could be something else by now */


/* macOS has no flags to ask for this when a socket is made. Another thread can fork between the calls, and what it starts marks everything close-on-exec itself, so nothing can slip through. */
static void socket_ready(int fd) {
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
}

static int bound_socket(const struct sockaddr_in *address, bool shared) {
    int fd = sl_io_socket(AF_INET, SOCK_STREAM);
    if (fd < 0) return -errno;
    socket_ready(fd);
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    if (shared) setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on);
    if (sl_io_bind(fd, (const struct sockaddr *)address, sizeof *address) != 0) {
        int code = errno;
        sl_io_close(fd);
        return -code;
    }
    return fd;
}

static int listening_socket(const struct sockaddr_in *address, bool shared) {
    int fd = bound_socket(address, shared);
    if (fd >= 0 && sl_io_listen(fd, BACKLOG) != 0) {
        int code = errno;
        sl_io_close(fd);
        return -code;
    }
    return fd;
}

/*
 * Under `sloppy run --watch`, the watcher holds the listening sockets, one per address however many workers there are, as the program's next run needs what's in the
 * queue and might have a different number of workers. So nothing here can shut one down or close the last of it. Nothing from here on is reachable unless `sl_http_listen`
 * finds SLOPPY_WATCH_SOCKET set; the other end is in `src/watch.odin`.
 */
static int watcher = -1;
static volatile sig_atomic_t watched;

typedef struct WatchAsk {
    int32_t op;
    struct sockaddr_in address;
} WatchAsk;
enum { WATCH_ASK_LISTEN = 1, WATCH_ASK_CLOSE = 2 };

/* It's removed from the environment, so this finds it only once, and programs this one starts don't. */
static void find_watcher(void) {
    const char *named = getenv("SLOPPY_WATCH_SOCKET");
    if (!named) return;
    watcher = atoi(named);
    fcntl(watcher, F_SETFD, FD_CLOEXEC);
    unsetenv("SLOPPY_WATCH_SOCKET");
    watched = 1;
}

/* The socket it has for that address, which it makes if it has to, or as with a bind that didn't work, minus the error. */
static int ask_watcher(const struct sockaddr_in *address) {
    const WatchAsk ask = {.op = WATCH_ASK_LISTEN, .address = *address};
    if (send(watcher, &ask, sizeof ask, 0) != (ssize_t)sizeof ask) return -errno;
    int32_t code = 0;
    struct iovec iov = {&code, sizeof code};
    union {
        char bytes[CMSG_SPACE(sizeof(int))];
        struct cmsghdr aligned;
    } control;
    struct msghdr message = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = &control, .msg_controllen = sizeof control};
    ssize_t got;
    while ((got = recvmsg(watcher, &message, 0)) < 0 && errno == EINTR) {}
    if (got != (ssize_t)sizeof code) return -EIO;
    if (code != 0) return -code;
    struct cmsghdr *sent = CMSG_FIRSTHDR(&message);
    if (!sent || sent->cmsg_type != SCM_RIGHTS) return -EIO;
    int fd;
    memcpy(&fd, CMSG_DATA(sent), sizeof fd);
    socket_ready(fd);
    return fd;
}

int64_t sl_http_listen(SlString *host, int64_t port, int64_t workers) {
    if (sl_worker_thread) sl_panic("http", "a server can't be started from a task on another core");
    /* Writing to a closed connection is an error to handle, not a reason to die. */
    signal(SIGPIPE, SIG_IGN);
    /* A connection is one descriptor, and the default soft limit is low. */
    struct rlimit files;
    if (getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur < files.rlim_max) {
        files.rlim_cur = files.rlim_max;
#ifdef __APPLE__
        if (files.rlim_cur > OPEN_MAX) files.rlim_cur = OPEN_MAX; /* it says unlimited, and then refuses anything past this */
#endif
        setrlimit(RLIMIT_NOFILE, &files);
    }
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    /* A worker is a thread, and there's no use in more of those than there are CPUs to run them. */
    if (workers > sl_usable_cpus()) workers = sl_usable_cpus();
    if (port < 0 || port > 65535 || inet_pton(AF_INET, host->bytes, &address.sin_addr) != 1) return -EINVAL;
    if (!bound) {
        bound = calloc(MOST_BOUND, sizeof *bound);
        if (!bound) return -ENOMEM;
        bound_first = bound;
    }
    if (bound_count == MOST_BOUND) return -EMFILE;
    find_watcher();
#ifdef SL_BSD_SOCKETS
    /* SO_REUSEPORT on macOS only sends each connection to whichever socket bound last, so there the workers all take turns at the one. */
    const int socket_count = 1;
    const bool shared = false;
#else
    const int socket_count = watched ? 1 : (int)workers;
    const bool shared = !watched && workers > 1;
    /* SO_REUSEPORT would quietly share the port with a second copy of this program, half of whose connections would then go missing. A plain socket
     * can't be bound next to anything, so that says if it's taken. Something could take it right after this, if it's the same user and also uses SO_REUSEPORT. */
    if (shared && port != 0) {
        int probe = bound_socket(&address, false);
        if (probe < 0) return probe;
        sl_io_close(probe);
    }
#endif
    int *sockets = malloc((size_t)socket_count * sizeof *sockets);
    if (!sockets) return -ENOMEM;
    for (int i = 0; i < socket_count; i++) {
        int fd = watched ? ask_watcher(&address) : listening_socket(&address, shared);
        if (fd < 0) {
            while (i > 0) sl_io_close(sockets[--i]);
            free(sockets);
            return fd;
        }
        sockets[i] = fd;
#ifndef SL_BSD_SOCKETS
        /* For what it accepts, which takes it from the listener, so it isn't asked for again with every connection. */
        const int on = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
#endif
        /* Port 0 picks one on the first, and the rest have to be on that one. */
        socklen_t size = sizeof address;
        sl_io_getsockname(fd, (struct sockaddr *)&address, &size);
    }
    /* Each worker registers its own. */
    if (workers == 1) sl_fd_register(sockets[0]);
    bound[bound_count] = (Bound){.fd = sockets[0], .workers = (int)workers, .sockets = sockets, .socket_count = socket_count, .address = address};
    atomic_store(&bound_first_count, bound_count + 1);
    return bound_count++;
}

const HttpTlsOps *sl_http_tls_ops;

void sl_http_use_tls(int64_t id, int64_t config) { bound[id].tls = config; }

SlString *sl_http_error(int64_t code) {
    const char *text = strerror((int)code);
    return sl_string_copy(text, (int64_t)strlen(text));
}

/* A time as HTTP writes one, `Sun, 06 Nov 1994 08:49:37 GMT`, into `out`, which has room for 64 bytes. */
static size_t date_text(time_t at, char *out) {
    struct tm parts;
    sl_zone_lock(); /* as libc's zone is behind it, see sloppy.h */
    gmtime_r(&at, &parts);
    sl_zone_unlock();
    return strftime(out, 64, "%a, %d %b %Y %H:%M:%S GMT", &parts);
}

/* Now, as a response's `Date` says it: formatting that is worth doing only once a second, on each thread, as any response in the same second can share it. */
static const char *date_now(size_t *len) {
    static _Thread_local char text[64];
    static _Thread_local size_t text_len;
    static _Thread_local time_t made_at;
    const time_t now = time(NULL);
    if (!text_len || now != made_at) {
        text_len = date_text(now, text);
        made_at = now;
    }
    *len = text_len;
    return text;
}

SlString *sl_http_date(int64_t seconds) {
    char text[64];
    const size_t length = date_text((time_t)seconds, text);
    return sl_string_copy(text, (int64_t)length);
}

/* Anyone can write a `Server` literal, so what's in one is checked before it's used. */
static Bound *bound_at(int64_t id) { return id >= 0 && id < bound_count ? &bound[id] : NULL; }

int64_t sl_http_port(int64_t id) {
    struct sockaddr_in address;
    socklen_t size = sizeof address;
    Bound *b = bound_at(id);
    if (!b || b->closed || sl_io_getsockname(b->fd, (struct sockaddr *)&address, &size) != 0) return -1;
    return ntohs(address.sin_port);
}

/*
 * shutdown() on Linux wakes whoever's parked in accept. On macOS it does nothing to a listener, and on a watcher's socket it would end a queue meant for the next run. So in
 * those cases the listener's `stopped` and a connection of its own do it instead. That connection is closed with the listener, or just looks like a client with nothing to say.
 */
static void stop_listener(int fd) {
#ifndef SL_BSD_SOCKETS
    if (!watched) {
        sl_io_shutdown(fd, SHUT_RDWR);
        return;
    }
#endif
    struct sockaddr_in address;
    socklen_t size = sizeof address;
    if (sl_io_getsockname(fd, (struct sockaddr *)&address, &size) != 0) return;
    if (address.sin_addr.s_addr == htonl(INADDR_ANY)) address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    const int knock = sl_io_socket(AF_INET, SOCK_STREAM);
    if (knock < 0) return;
    fcntl(knock, F_SETFL, O_NONBLOCK);
    (void)!sl_io_connect(knock, (struct sockaddr *)&address, sizeof address);
    sl_io_close(knock);
}

/* Only one task can wait for a listener, and only once, since it's closed when that's over. SIGTERM and SIGINT are the program's from here on, even if they were
 * ignored, and reach this through `program.waitForStop()`, which `serve` waits on. A second one ends the program at once. */
bool sl_http_claim(int64_t id, int64_t max_held) {
    Bound *b = bound_at(id);
    if (!b || b->serving) return false;
    b->serving = true;
    bound_first[id].max_held = max_held;
    sl_program_take_stop_signals();
    return true;
}

void sl_http_stop(int64_t id) {
    if (id < 0 || id >= atomic_load(&bound_first_count)) return;
    Bound *first = &bound_first[id];
    first->stopping = true;
    first->stopped = true;
    pthread_mutex_lock(&bound_first_sockets);
    for (int i = 0; i < first->socket_count; i++) stop_listener(first->sockets[i]);
    pthread_mutex_unlock(&bound_first_sockets);
}

void sl_http_close_listener(int64_t id) {
    Bound *b = bound_at(id);
    if (!b || b->closed) return;
    b->closed = true;
    if (b->adopted) {
        atomic_fetch_sub(&bound_first[id].running, 1);
        sl_fd_forget(b->fd);
        return; /* the sockets are the first thread's to close */
    }
    sl_fd_forget(b->fd);
    if (watched) {
        const WatchAsk ask = {.op = WATCH_ASK_CLOSE, .address = b->address};
        (void)!send(watcher, &ask, sizeof ask, 0);
    }
    pthread_mutex_lock(&bound_first_sockets);
    for (int i = 0; i < b->socket_count; i++) sl_io_close(b->sockets[i]);
    free(b->sockets);
    b->sockets = NULL;
    b->socket_count = 0;
    pthread_mutex_unlock(&bound_first_sockets);
}

int64_t sl_http_workers(int64_t id) { return bound_first[id].workers; }

bool sl_http_is_stopping(int64_t id) { return bound_first[id].stopped; }

/* What a stop of the whole program does to a server: from now on its responses say `Connection: close`, so clients kept alive go elsewhere, and its readiness says
 * `stopping` through `program.stopping()`. After `delay_ms` it stops, as `server.stop()` does, unless it already has. A load balancer needs that while to hear about
 * the stop, and until then this is still where it sends new connections. Under `sloppy run --watch` there's no load balancer and the watcher is waiting, so it stops at once. */
void sl_http_stop_after(int64_t id, int64_t delay_ms) {
    if (id < 0 || id >= atomic_load(&bound_first_count)) return;
    bound_first[id].stopping = true;
    if (delay_ms > 0 && !watched) {
        sl_sleep_ms(delay_ms);
        if (sl_unwinding) return;
    }
    sl_http_stop(id);
}

/* For when there's no stack for a task to wait for a stop of the program: accepting looks every 100 ms instead, and there's no `stopDelay`. */
void sl_http_look_for_stop(int64_t id) {
    Bound *b = bound_at(id);
    if (!b) return;
    b->looks_for_stop = true;
    (void)sl_program_stopping(); /* which takes SIGTERM and SIGINT, so they're heard */
}

int64_t sl_http_running(int64_t id) { return atomic_load(&bound_first[id].running); }

static _Atomic bool wrote_out;
static void *write_out(void *unused) {
    (void)unused;
    fflush(NULL);
    wrote_out = true;
    return NULL;
}

/* Past its time, with a worker stuck in something that can't be stopped. A thread can't be killed alone, so the program exits, having written out what it can. What it's stuck in
 * can be a `print` to a pipe nobody's reading, holding stdout's lock, so writing out happens on a thread that can be left behind. */
void sl_http_give_up(void) {
    pthread_t writing;
    if (pthread_create(&writing, NULL, write_out, NULL) == 0) {
        pthread_detach(writing);
        for (int i = 0; i < 100 && !wrote_out; i++) usleep(10000);
    }
    static const char WHY[] = "http: a worker didn't stop in time, so the program is ending without it\n";
    (void)!write(2, WHY, sizeof WHY - 1);
    if (sl_before_quick_exit) sl_before_quick_exit();
    _exit(0);
}

/* On a worker thread: its own copy of a listener, on one of its sockets. */
void sl_http_adopt(int64_t id, int64_t slot) {
    if (id >= bound_count) {
        Bound *grown = realloc(bound, (size_t)(id + 1) * sizeof *bound);
        if (!grown) abort();
        bound = grown;
        memset(bound + bound_count, 0, (size_t)(id + 1 - bound_count) * sizeof *bound);
        for (int64_t i = bound_count; i < id; i++) bound[i].closed = true;
        bound_count = id + 1;
    }
    const Bound *from = &bound_first[id];
    Bound *b = &bound[id];
    memset(b, 0, sizeof *b);
    b->address = from->address;
    b->tls = from->tls;
    b->adopted = true;
    b->workers = 1;
    b->serving = true;
    atomic_fetch_add(&bound_first[id].running, 1);
    b->fd = from->sockets[slot % from->socket_count];
    b->sockets = NULL;
    b->socket_count = 0;
    sl_fd_register(b->fd);
}

int64_t sl_http_cores(void) { return sl_usable_cpus(); }

bool sl_http_has_workers(int64_t id) {
    Bound *b = bound_at(id);
    return b && b->workers > 1;
}

/* What's been turned away before a handler could see it, by status, for `otel` to read. Only ever touched on the way to refusing something. */
static atomic_llong refused[200];

static void count_refused(int status) {
    if (status >= 400 && status < 600) atomic_fetch_add_explicit(&refused[status - 400], 1, memory_order_relaxed);
}

int64_t sl_http_refused(int64_t status) { return status >= 400 && status < 600 ? (int64_t)atomic_load_explicit(&refused[status - 400], memory_order_relaxed) : 0; }

/* As `http.problemFor(.ServiceUnavailable)` says it, since there's no task here to ask the app how it shows its errors. */
#define OVERLOADED_BODY "{\"type\":\"about:blank\",\"title\":\"Service Unavailable\",\"status\":503,\"code\":\"service_unavailable\"}"
static const char OVERLOADED[] = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/problem+json\r\nContent-Length: 94\r\nConnection: close\r\n\r\n" OVERLOADED_BODY;
_Static_assert(sizeof OVERLOADED_BODY - 1 == 94, "OVERLOADED's Content-Length");

/* No task, so no lingering: if the request is already here, closing may turn this into a reset instead. With TLS there's no way to say it without doing
 * a handshake, which is the very thing there isn't room for. */
static void turn_away(const Bound *b, int fd) {
    count_refused(503);
    if (!b->tls) (void)!sl_io_write(fd, OVERLOADED, sizeof OVERLOADED - 1);
    sl_io_close(fd);
}

void sl_http_reject(int64_t id, int64_t fd) {
    bound_first[id].open_connections--;
    bound[id].active--;
    sl_fd_forget((int)fd);
    turn_away(&bound[id], (int)fd);
}

/* Each connection's task reserves a stack, and under `ulimit -v` or `prlimit --as` those run out before anything else does. So the cap
 * leaves a quarter of the address space for everything that isn't a connection's stack, once the server's own tasks have theirs: the program's first, the one
 * accepting, and the one waiting for a stop. */
static int64_t connection_cap(int64_t asked) {
    /* Looked at once on each thread, rather than for every connection. */
    static _Thread_local bool looked;
    static _Thread_local int64_t fits;
    if (!looked) {
        struct rlimit limit;
        fits = getrlimit(RLIMIT_AS, &limit) != 0 || limit.rlim_cur == RLIM_INFINITY ? INT64_MAX : (int64_t)(limit.rlim_cur / 4 * 3 / sl_task_stack_size()) - 3;
        looked = true;
    }
    return fits < asked ? fits : asked;
}

int64_t sl_http_accept(int64_t id, int64_t max_connections) {
    static _Thread_local uint32_t accepted;
    Bound *b = bound_at(id);
    if (!b || b->closed) return -1;
    int listener = b->fd;
    int64_t cap = connection_cap(max_connections);
    for (;;) {
        /* A flood of connections mustn't hold up the ones already here, or the tasks that have just been started for it. */
        if (++accepted % ACCEPT_BURST == 0) {
            sl_yield();
            if (sl_unwinding) return -1;
        }
        /* With no task to wait for a stop of the program, this looks for one itself, and stops at once. */
        if (bound[id].looks_for_stop && sl_program_stopping()) sl_http_stop(id);
#ifdef SL_BSD_SOCKETS
        if (bound_first[id].stopped) return -1;
        int fd = sl_io_accept(listener);
        if (fd >= 0) socket_ready(fd);
#else
        if (watched && bound_first[id].stopped) return -1; /* nothing shut the socket down, and what's in its queue is for the next run */
        int fd = sl_io_accept_ready(listener);
#endif
        if (fd >= 0) {
            if (atomic_fetch_add(&bound_first[id].open_connections, 1) >= cap) {
                bound_first[id].open_connections--;
                turn_away(&bound[id], fd); /* not `b`: yielding above lets another task bind, which moves them */
                continue;
            }
#ifdef SL_BSD_SOCKETS
            /* Linux has an accepted socket take this from its listener, which has it, and macOS doesn't. */
            int on = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
#endif
            bound[id].active++;
            sl_fd_register(fd);
            return fd;
        }
        switch (errno) {
        case EAGAIN: {
#ifdef SL_BSD_SOCKETS
            /* Workers here share a socket, so one can accept what was only meant to wake another, which then never hears of it. So they also look now and then. */
            const uint64_t look_again = bound[id].adopted || bound[id].looks_for_stop ? sl_deadline_ms(100) : 0;
#else
            const uint64_t look_again = bound[id].looks_for_stop ? sl_deadline_ms(100) : 0;
#endif
            if (sl_fd_wait(listener, false, look_again) == SL_FD_CANCELLED) return -1;
            break;
        }
        case EINTR:
        case ECONNABORTED:
            break;
        case EINVAL:
            return -1; /* stopped: that's what accept on a shut down socket says */
        default:
            /* Out of something, or the network's having trouble. Waiting lets it pass, where failing would take the whole server down. */
            sl_sleep_ms(100);
            if (sl_unwinding) return -1;
            break;
        }
    }
}

/*
 * A server's budget for request bodies, `maxBodiesHeld`, counts what has arrived and is still held: a body read whole for its handler from its first byte to when
 * the next request starts or the connection ends, and of one read as it comes, only what's waiting to be read. A body whose length is within the buffer every
 * connection starts with isn't counted, as that's held whatever it has in it, so most requests touch nothing shared. A request is refused once what's held would go past the
 * budget, unless it's all this one's, so one body of `maxBody` always gets through. One atomic add for each read of a body, and none for a request without one.
 */
/* Of a server's `held`, what gRPC has counted ahead of what's arrived (see `keep`): `bound_ahead`, once gRPC has counted a body on a server, and until then
 * none, so a server without gRPC never reads it. That isn't held against a request, so what's arrived is all a body is turned away for, plain or gRPC, and a
 * client that says it will send large messages and doesn't takes nothing from the rest. It's read only for a body that would otherwise be turned away. */
static _Atomic int64_t *_Atomic ahead_counted;

__attribute__((always_inline)) static inline int64_t ahead_of(int64_t id) {
    _Atomic int64_t *const ahead = atomic_load_explicit(&ahead_counted, memory_order_relaxed);
    return ahead ? atomic_load_explicit(&ahead[id], memory_order_relaxed) : 0;
}

__attribute__((always_inline)) static inline bool hold(HttpConn *c, int64_t now) {
    Bound *first = &bound_first[c->id];
    const int64_t more = now - c->held;
    const int64_t all = atomic_fetch_add_explicit(&first->held, more, memory_order_relaxed) + more;
    c->held = now;
    return all <= first->max_held || all == now || all - ahead_of(c->id) <= first->max_held;
}

__attribute__((always_inline)) static inline void unhold(HttpConn *c) {
    if (c->held) atomic_fetch_sub_explicit(&bound_first[c->id].held, c->held, memory_order_relaxed);
    c->held = 0;
}

int64_t sl_http_bodies_held(int64_t id) { return id >= 0 && id < atomic_load(&bound_first_count) ? atomic_load_explicit(&bound_first[id].held, memory_order_relaxed) : 0; }

/* Empty if there's no memory for it, and then the connection has been turned away. */
HttpConn *sl_http_open(int64_t id, int64_t fd, int64_t max_head, int64_t max_body, int64_t read_timeout_ms, int64_t idle_timeout_ms) {
    HttpConn *c = calloc(1, sizeof *c);
    char *buf = c ? malloc(INITIAL_BUFFER) : NULL;
    if (buf && bound[id].tls) c->tls = sl_http_tls_ops->open(bound[id].tls, (int)fd);
    if (!buf || (bound[id].tls && !c->tls)) {
        free(buf);
        free(c);
        sl_http_reject(id, fd);
        return NULL;
    }
    c->fd = (int)fd;
    c->id = id;
    c->task = sl_current_task();
    sl_task_set_answering(c->task, c);
    c->next = bound[id].connections;
    if (c->next) c->next->prev = c;
    bound[id].connections = c;
    c->must_wait = true;
    c->unsent_seen = -1;
    c->cap = INITIAL_BUFFER;
    c->buf = buf;
    c->max_head = max_head;
    c->max_body = max_body;
    c->read_timeout_ms = read_timeout_ms;
    c->idle_timeout_ms = idle_timeout_ms;
    return c;
}

void sl_http_close(HttpConn *c) {
    if (c->tls) {
        sl_http_tls_ops->finish(c->tls);
        sl_http_tls_ops->close(c->tls);
    }
    sl_fd_forget(c->fd);
    sl_io_close(c->fd);
    bound_first[c->id].open_connections--;
    unhold(c);
    Bound *b = &bound[c->id];
    b->active--;
    if (c->prev) {
        c->prev->next = c->next;
    } else {
        b->connections = c->next;
    }
    if (c->next) c->next->prev = c->prev;
    if (sl_task_answering(c->task) == c) sl_task_set_answering(c->task, NULL);
    if (c->write_turn) sl_release(&c->write_turn->h);
    free(c->body); /* a task cancelled between reading a body and taking it */
    /* Counted, so that many connections going at once is something the heap gives back when there's next nothing to do. */
    sl_buf_free(c->buf);
    sl_buf_free(c);
}

/* A connection waiting for a request that hasn't started is told there won't be one. A read still gets what arrived before this. */
static void end_idle(HttpConn *c) { sl_io_shutdown(c->fd, SHUT_RD); }

void sl_http_drain(int64_t id, int64_t timeout_ms) {
    Bound *b = bound_at(id);
    if (!b || sl_unwinding) return;
    bound_first[id].stopping = true;
    /* A client can't see this coming, and what it's sending right now would have reached the next run if this hadn't happened to accept it. So it's answered, with
     * `Connection: close`, as long as it comes soon. Not `b` from here on: sleeping lets another task bind, which moves them. */
    if (watched) {
        const uint64_t given_up = sl_deadline_ms(WATCHED_GRACE_MS);
        while (bound[id].active > 0 && sl_now_ns() < given_up) {
            sl_sleep_ms(2);
            if (sl_unwinding) return;
        }
    }
    bound[id].ending_idle = true;
    for (HttpConn *c = bound[id].connections; c; c = c->next) {
        if (c->idle) end_idle(c);
    }
    const uint64_t deadline = sl_deadline_ms(timeout_ms);
    while (bound[id].active > 0 && sl_now_ns() < deadline) {
        sl_sleep_ms(2);
        if (sl_unwinding) return;
    }
}

/* Room for `want` bytes after `pos`, if there's memory for it. The caller has checked `want` against the limits. */
static bool reserve(HttpConn *c, size_t want) {
    if (c->pos > 0 && c->cap - c->len < want) {
        memmove(c->buf, c->buf + c->pos, c->len - c->pos);
        c->len -= c->pos;
        c->pos = 0;
    }
    if (c->cap - c->pos < want) {
        size_t cap = c->cap;
        while (cap - c->pos < want) cap *= 2;
        char *grown = realloc(c->buf, cap);
        if (!grown) return false;
        c->buf = grown;
        c->cap = cap;
    }
    return true;
}

/* All of it under one deadline, and nothing is known about the client yet, so it can be ended by a stop like any connection with nothing to do. */
static bool tls_handshake(HttpConn *c) {
    if (bound[c->id].ending_idle) return false;
    const uint64_t deadline = sl_deadline_ms(c->read_timeout_ms);
    c->idle = true;
    for (;;) {
        const HttpTlsIo done = sl_http_tls_ops->handshake(c->tls);
        if (done == HTTP_TLS_OK) break;
        if (done != HTTP_TLS_WANT_READ && done != HTTP_TLS_WANT_WRITE) return false;
        if (sl_fd_wait(c->fd, done == HTTP_TLS_WANT_WRITE, deadline) != SL_FD_READY) return false;
    }
    c->tls_ready = true;
    c->must_wait = false; /* it may have read a request along with the end of the handshake */
    return true;
}

/* Reads what's there, parking until something is. */
static Filled fill(HttpConn *c, uint64_t deadline) {
    for (;;) {
        if (c->must_wait) {
            c->burst = 0;
            SlFdWait waited = sl_fd_wait(c->fd, false, deadline);
            if (waited == SL_FD_TIMEOUT) return FILL_TIMEOUT;
            if (waited == SL_FD_CANCELLED) return FILL_GONE;
            c->must_wait = false;
        }
        if (c->tls) {
            size_t got = 0;
            bool empty = false;
            switch (sl_http_tls_ops->read(c->tls, c->buf + c->len, c->cap - c->len, &got, &empty)) {
            case HTTP_TLS_OK:
                c->len += got;
                c->must_wait = empty;
                return FILL_DATA;
            case HTTP_TLS_WANT_READ:
                c->must_wait = true;
                break;
            case HTTP_TLS_WANT_WRITE: {
                SlFdWait waited = sl_fd_wait(c->fd, true, deadline);
                if (waited == SL_FD_TIMEOUT) return FILL_TIMEOUT;
                if (waited == SL_FD_CANCELLED) return FILL_GONE;
                break;
            }
            case HTTP_TLS_EOF: return FILL_EOF;
            case HTTP_TLS_FAILED: return FILL_GONE;
            }
            continue;
        }
        size_t room = c->cap - c->len;
        ssize_t got = sl_io_read(c->fd, c->buf + c->len, room);
        if (got > 0) {
            c->len += (size_t)got;
            /* Edge-triggered: a short read means the socket is empty, and new data will raise a new edge. */
            c->must_wait = (size_t)got < room;
            return FILL_DATA;
        }
        if (got == 0) return FILL_EOF;
        if (errno == EAGAIN) {
            c->must_wait = true;
        } else if (errno != EINTR) {
            return FILL_GONE;
        }
    }
}

/*
 * How long a send may go without the client taking any of it: `readTimeout`, started again each time it takes some. So a client that reads steadily, however
 * slowly, gets all of a response, as big as a file can be, and one that stops reading is cut off once it has taken nothing for that long.
 *
 * What the kernel accepts isn't what the client takes: the socket's buffer grows to megabytes, and it says there's room again only once about a third of it has
 * drained. So a client reading a little at a time could go longer than `readTimeout` with nothing more accepted while it reads all along. While a send waits for
 * room, it looks every quarter of `readTimeout` at how much is still queued in the socket, and less than last time is the client taking some. Over TLS it's the
 * same queue, under the records, so OpenSSL's saying nothing until a whole write has gone doesn't matter. Where the system can't say, only what's accepted counts.
 *
 * A response's sends share one deadline, which each moves on, so a piece sent after another starts from when the client last took something.
 */
static uint64_t sending_deadline(HttpConn *c) { return sl_deadline_ms(c->read_timeout_ms); }

/* Whether the client has taken some of what's queued since this was last looked at, which moves the deadline on. What's queued goes up only as more is
 * accepted, which moves it on by itself, so the level is kept between waits, and a wake that comes to nothing doesn't lose what was taken before it. */
static void note_taken(HttpConn *c, uint64_t *deadline) {
    const int64_t queued = sl_io_unsent(c->fd);
    if (queued >= 0 && c->unsent_seen >= 0 && queued < c->unsent_seen) *deadline = sending_deadline(c); /* the client took some */
    c->unsent_seen = queued;
}

/* Parks until the socket may have room, which may not be so, as with `sl_fd_wait`. False once the client has taken nothing for `readTimeout`, or the task is cancelled. */
static bool wait_to_send(HttpConn *c, bool write, uint64_t *deadline) {
    const uint64_t look = (uint64_t)(c->read_timeout_ms > 4 ? c->read_timeout_ms / 4 : 1) * 1000000ull;
    for (;;) {
        note_taken(c, deadline);
        const uint64_t now = sl_now_ns();
        if (now >= *deadline) return false;
        const SlFdWait waited = sl_fd_wait(c->fd, write, now + look < *deadline ? now + look : *deadline);
        if (waited == SL_FD_CANCELLED) return false;
        if (waited == SL_FD_READY) {
            note_taken(c, deadline);
            return true;
        }
    }
}

/* Whether what's written to the socket goes as it is: on a plain connection, and over TLS once the kernel has the keys, as kTLS has it, when it's encrypted on
 * its way out. Then a file goes with sendfile, a head before it with a write of its own, and the waiting and the deadline are the same either way. */
static bool kernel_sends(HttpConn *c) { return !c->tls || sl_http_tls_ops->kernel_sends(c->tls); }

/*
 * Says this side is done with a connection: TLS's close_notify, then the FIN. Over kTLS, what's been written can still be in the kernel's tls layer, which
 * takes all it's given whether or not the socket has room, and passes it on as there is. A FIN would go ahead of what's still there, and closing would throw it
 * away. So there the close_notify goes as `finish_sent` sends it, waiting for all of it to reach the socket first. Over a plain connection, or TLS that OpenSSL
 * encrypts, everything written is in the socket's queue already, which a FIN goes after and a close keeps sending.
 *
 * `finish_sent` uses the session from the pool, so nothing else may use it meanwhile: the caller is the only task left with the connection, or holds `writing`
 * and is its reader. A task that's being cancelled says it's done without waiting, as before.
 */
static void finish_sending(HttpConn *c) {
    if (c->tls && kernel_sends(c) && !sl_unwinding) {
        sl_http_tls_ops->finish_sent(c->tls, c->read_timeout_ms);
    } else if (c->tls) {
        sl_http_tls_ops->finish(c->tls);
    }
    sl_io_shutdown(c->fd, SHUT_WR);
}

/* How much OpenSSL is handed at a time, so that the deadline can move on between pieces too. */
#define TLS_PIECE 65536

/* OpenSSL keeps track of how far it got, and must be called again with the same bytes. */
static bool tls_send(HttpConn *c, const char *from, size_t len, uint64_t *deadline) {
    if (len == 0) return true;
    for (;;) {
        const HttpTlsIo write = sl_http_tls_ops->write(c->tls, from, len);
        if (write == HTTP_TLS_OK) return true;
        if (write != HTTP_TLS_WANT_READ && write != HTTP_TLS_WANT_WRITE) return false;
        if (!wait_to_send(c, write == HTTP_TLS_WANT_WRITE, deadline)) return false;
    }
}

static bool tls_send_all(HttpConn *c, struct iovec *iov, int count, uint64_t *deadline) {
    if (count == 2 && iov[0].iov_len + iov[1].iov_len <= TLS_RECORD) {
        const size_t total = iov[0].iov_len + iov[1].iov_len;
        char *joined = malloc(total); /* not on the stack, where it would add to what every connection keeps */
        if (!joined) return false; /* this connection ends, and the rest of the process carries on */
        memcpy(joined, iov[0].iov_base, iov[0].iov_len);
        memcpy(joined + iov[0].iov_len, iov[1].iov_base, iov[1].iov_len);
        const bool sent = tls_send(c, joined, total, deadline);
        free(joined);
        if (sent) *deadline = sending_deadline(c);
        return sent;
    }
    for (int i = 0; i < count; i++) {
        for (size_t at = 0; at < iov[i].iov_len; at += TLS_PIECE) {
            const size_t piece = iov[i].iov_len - at < TLS_PIECE ? iov[i].iov_len - at : TLS_PIECE;
            if (!tls_send(c, (const char *)iov[i].iov_base + at, piece, deadline)) return false;
            *deadline = sending_deadline(c);
        }
    }
    return true;
}

static bool send_all(HttpConn *c, struct iovec *iov, int count, uint64_t *deadline) {
    if (c->tls) return tls_send_all(c, iov, count, deadline);
    struct msghdr message = {.msg_iov = iov, .msg_iovlen = (size_t)count};
    while (message.msg_iovlen > 0) {
        ssize_t sent = sl_io_sendmsg(c->fd, &message);
        if (sent < 0) {
            if (errno == EINTR) continue;
            /* EPIPE and ECONNRESET: the client left in the middle of its response. That's its right. */
            if (errno != EAGAIN) return false;
            if (!wait_to_send(c, true, deadline)) return false;
            continue;
        }
        if (sent > 0) *deadline = sending_deadline(c);
        size_t left = (size_t)sent;
        while (message.msg_iovlen > 0 && left >= message.msg_iov->iov_len) {
            left -= message.msg_iov->iov_len;
            message.msg_iov++;
            message.msg_iovlen--;
        }
        if (message.msg_iovlen > 0) {
            message.msg_iov->iov_base = (char *)message.msg_iov->iov_base + left;
            message.msg_iov->iov_len -= left;
        }
    }
    return true;
}

/* `send_all` with a deadline of its own, for a send that's all of a response. */
static bool send_all_now(HttpConn *c, struct iovec *iov, int count) {
    uint64_t deadline = sending_deadline(c);
    return send_all(c, iov, count, &deadline);
}

static const char *status_text(int64_t status) {
    switch (status) {
    case 200: return "OK";
    case 201: return "Created";
    case 202: return "Accepted";
    case 204: return "No Content";
    case 205: return "Reset Content";
    case 206: return "Partial Content";
    case 301: return "Moved Permanently";
    case 302: return "Found";
    case 303: return "See Other";
    case 304: return "Not Modified";
    case 307: return "Temporary Redirect";
    case 308: return "Permanent Redirect";
    case 400: return "Bad Request";
    case 401: return "Unauthorized";
    case 403: return "Forbidden";
    case 404: return "Not Found";
    case 405: return "Method Not Allowed";
    case 406: return "Not Acceptable";
    case 408: return "Request Timeout";
    case 409: return "Conflict";
    case 410: return "Gone";
    case 413: return "Content Too Large";
    case 415: return "Unsupported Media Type";
    case 417: return "Expectation Failed";
    case 422: return "Unprocessable Content";
    case 429: return "Too Many Requests";
    case 431: return "Request Header Fields Too Large";
    case 500: return "Internal Server Error";
    case 501: return "Not Implemented";
    case 502: return "Bad Gateway";
    case 503: return "Service Unavailable";
    case 504: return "Gateway Timeout";
    case 505: return "HTTP Version Not Supported";
    default: return "Unknown";
    }
}

/* Says it's finished, then gives the client a moment to read that. Closing straight away with what it sent still unread would reset the
 * connection, and that can lose what it hasn't read yet. A client sending flat out doesn't make this stop other tasks, or take longer. */
__attribute__((always_inline)) static inline void linger(HttpConn *c) {
    finish_sending(c);
    sl_http_discard_reads(c->fd, sl_now_ns() + LINGER_NS);
}

/* A small buffer, as an event stream's task waits in this for as long as its client stays, and what's read is thrown away. */
void sl_http_discard_reads(int fd, uint64_t deadline) {
    char discard[256];
    while (!deadline || sl_now_ns() < deadline) {
        const ssize_t got = sl_io_read(fd, discard, sizeof discard);
        if (got == 0 || (got < 0 && errno != EAGAIN && errno != EINTR)) return;
        if (got > 0) {
            sl_yield();
            if (sl_unwinding) return;
        } else if (errno == EAGAIN && sl_fd_wait(fd, false, deadline) != SL_FD_READY) {
            return;
        }
    }
}

/* A request that won't reach a handler, which `serveConnection` answers with this status, however the app shows its errors, as the last on this connection. Its
 * response says how long it is as any other does. Whatever was parsed of the head stays, so a `HEAD` gets no body. */
static int64_t reject(HttpConn *c, int status) {
    count_refused(status);
    c->head.keep_alive = false;
    return status;
}

/* What leaves a body over `max_body` on its connection for its route to read, set by the first route that reads one, so a server with none has none of it. It isn't
 * `static`, as the compiler would then see the one function it's ever set to and call that. */
bool (*sl_http_large_taker)(HttpConn *c, int64_t routes);

/* Tells a client that's waiting to be asked for its body to send it. HTTP/1.0 has no interim responses. */
static bool say_continue(HttpConn *c) {
    if (!c->head.expect_continue || c->head.http10) return true;
    static const char CONTINUE[] = "HTTP/1.1 100 Continue\r\n\r\n";
    struct iovec iov = {(void *)CONTINUE, sizeof CONTINUE - 1};
    return send_all_now(c, &iov, 1);
}

/* Decodes what's arrived of a chunked body after `body_end`, and moves what's left over down to the new `body_end`, so nothing's between them. What's left over is
 * the start of a line, or once the body's over, what the client sent after it, which is where the next request starts. */
static int conn_dechunk(HttpConn *c, uint64_t most) {
    char *d = c->buf + c->pos;
    size_t in = c->body_end, out = c->body_end;
    const size_t end = c->len - c->pos;
    const int got = sl_http_dechunk(&c->chunks, d, end, &in, &out, most, (size_t)c->max_head);
    memmove(d + out, d + in, end - in);
    c->len = c->pos + out + (end - in);
    c->body_end = out;
    return got;
}

/* A chunked body for a route that reads it whole, decoded into the buffer after the head, where one with a length is read. It's refused once its chunks would
 * hold more than `max_body`, and all of the request has one deadline, as any request has. */
__attribute__((cold)) static int64_t read_chunked(HttpConn *c, uint64_t deadline) {
    for (bool asked = false;; asked = true) {
        const int got = conn_dechunk(c, (uint64_t)c->max_body);
        if (!hold(c, (int64_t)(c->body_end - c->head_len))) return reject(c, 503);
        if (got == 1) break;
        if (got) return reject(c, got);
        if (!asked && !say_continue(c)) return 0;
        if (!reserve(c, c->len - c->pos + 4096)) return reject(c, 503);
        const Filled filled = fill(c, deadline);
        if (filled == FILL_EOF || filled == FILL_GONE) return 0;
        if (filled == FILL_TIMEOUT) return reject(c, 408);
    }
    /* What's after it is the next request, or the start of it, and it's right after the body. */
    c->head.content_length = (int64_t)(c->body_end - c->head_len);
    c->consumed = c->body_end;
    return 1;
}

/* The room a counted body starts with, past what's arrived with its head. */
#define BODY_FIRST 65536

/*
 * A body that `maxBodiesHeld` counts, read into a block of its own, which `sl_http_body` hands to the request as its `bytes`: the connection's buffer would
 * otherwise grow to hold it, and the request get a copy of it, so it was held twice. The block grows as bytes arrive, doubling, and never past the length, so
 * one that says it's large and doesn't send it has only what it did send held for it, and `fill` can't read past the body: a request after it stays in the
 * socket, or in TLS's buffer, until it's asked for. The connection's buffer is back in place on every way out, so a refusal is answered from the head that's
 * in it, and a body that doesn't arrive is let go of here, not with the connection.
 */
static int64_t read_counted(HttpConn *c, size_t found, uint64_t deadline) {
    const size_t length = (size_t)c->head.content_length;
    const size_t have = c->len - c->pos - found;
    size_t cap = have * 2 > BODY_FIRST ? have * 2 : BODY_FIRST;
    if (cap > length) cap = length;
    char *body = malloc(cap + 1);
    if (!body) return reject(c, 503);
    memcpy(body, c->buf + c->pos + found, have);
    char *const head = c->buf;
    const size_t head_cap = c->cap;
    c->buf = body;
    c->cap = cap;
    c->len = have;
    int64_t ended = 1;
    while (c->len < length) {
        if (c->len == c->cap) {
            cap = c->cap * 2 < length ? c->cap * 2 : length;
            char *grown = realloc(c->buf, cap + 1);
            if (!grown) {
                ended = 503;
                break;
            }
            c->buf = grown;
            c->cap = cap;
        }
        const Filled filled = fill(c, deadline);
        if (filled == FILL_EOF || filled == FILL_GONE) {
            ended = 0;
            break;
        }
        if (filled == FILL_TIMEOUT) {
            ended = 408;
            break;
        }
        if (!hold(c, (int64_t)c->len)) {
            ended = 503;
            break;
        }
    }
    body = c->buf;
    c->buf = head;
    c->cap = head_cap;
    c->len = c->pos + found;
    if (ended != 1) {
        free(body);
        unhold(c);
        return ended ? reject(c, (int)ended) : 0;
    }
    c->body = body;
    c->consumed = found;
    return 1;
}

int64_t sl_http_next(HttpConn *c, int64_t large) {
    if (c->tls && !c->tls_ready && !tls_handshake(c)) return 0;
    bool kept_alive = c->consumed > 0;
    c->pos += c->consumed;
    c->consumed = 0;
    c->scanned = 0;
    memset(&c->head, 0, sizeof c->head); /* a refusal before the next head is parsed is answered as HTTP/1.1, whatever the last request was */
    c->large = 0; /* a body left for its route has been read to its end by now, or the connection would have ended */
    unhold(c);
    if (c->pos == c->len) c->pos = c->len = 0;
    /* A body doesn't keep its buffer for the rest of the connection, which may wait a long while for its next request with nothing in it. */
    if (c->cap > INITIAL_BUFFER && c->pos == 0 && c->len == 0) {
        char *smaller = realloc(c->buf, INITIAL_BUFFER);
        if (smaller) {
            c->buf = smaller;
            c->cap = INITIAL_BUFFER;
        }
    }
    if (++c->burst >= BURST) {
        c->burst = 0;
        sl_yield();
        if (sl_unwinding) return 0;
    }

    /* A connection with nothing to send yet, after a request, is idle: it may wait a long time and leave quietly. Before its first request
     * it has shown no reason to hold a slot that long. Once a request has started, it's on a clock, however slowly its bytes arrive,
     * which stops a client from holding a task by dripping bytes. */
    bool started = c->len > c->pos;
    uint64_t deadline = sl_deadline_ms(started || !kept_alive ? c->read_timeout_ms : c->idle_timeout_ms);
    c->idle = !started;
    if (bound[c->id].ending_idle && !started) end_idle(c);
    int64_t found;
    int64_t skipped = 0;
    for (;;) {
        found = sl_http_scan_head(c->buf + c->pos, c->len - c->pos, &c->scanned);
        if (found == 2) { /* a stray CRLF before the request, which RFC 9112 says to ignore, but not forever */
            c->pos += 2;
            c->scanned = 0;
            skipped += 2;
            if (skipped > c->max_head) return reject(c, 431);
            if (sl_now_ns() >= deadline) return reject(c, 408);
            continue;
        }
        if (found != 0) break;
        if ((int64_t)(c->len - c->pos) >= c->max_head) return reject(c, 431);
        if (!reserve(c, c->len - c->pos + 2048)) return reject(c, 503);
        Filled filled = fill(c, deadline);
        if (filled == FILL_EOF || filled == FILL_GONE) return 0;
        if (filled == FILL_TIMEOUT) return started ? reject(c, 408) : 0;
        if (!started) {
            started = true;
            c->idle = false;
            deadline = sl_deadline_ms(c->read_timeout_ms);
        }
    }
    if (found < 0) {
        c->head.why = "a line ends with CRLF, and this has an LF alone";
        return reject(c, (int)-found);
    }
    if (found > c->max_head) return reject(c, 431);
    int status = sl_http_parse_head(c->buf + c->pos, (size_t)found, &c->head);
    if (status != 0) return reject(c, status);
    c->head_len = (size_t)found;
    if (c->head.chunked) {
        /* A handler gets the body decoded, so its head doesn't say it's chunked, as Go's doesn't either: an app that sends a head on as it came would
         * otherwise say so of a body that no longer is. The line goes by moving what's before it up over it, so the body still starts right after the
         * head, and what's at offsets from the start of the head, which are all before it, stays where it was. */
        const size_t cut = c->head.chunked_len;
        memmove(c->buf + c->pos + cut, c->buf + c->pos, c->head.chunked_at);
        c->pos += cut;
        c->head_len -= cut;
        c->head.headers_len -= cut;
        /* How long it is isn't known until all of it has arrived, so one for an upload route is always left for that route, whatever its length. */
        memset(&c->chunks, 0, sizeof c->chunks);
        c->body_end = c->head_len;
        if (large && sl_http_large_taker(c, large)) return 1;
        return read_chunked(c, deadline);
    }
    if (c->head.content_length > c->max_body) {
        if (!large || !sl_http_large_taker(c, large)) return reject(c, 413);
        return 1;
    }

    size_t total = (size_t)found + (size_t)c->head.content_length;
    const bool counted = c->head.content_length > INITIAL_BUFFER;
    if (c->len - c->pos < total) {
        if (!say_continue(c)) return 0;
        if (counted) return read_counted(c, (size_t)found, deadline);
        if (!reserve(c, total)) return reject(c, 503);
        while (c->len - c->pos < total) {
            Filled filled = fill(c, deadline);
            if (filled == FILL_EOF || filled == FILL_GONE) return 0;
            if (filled == FILL_TIMEOUT) return reject(c, 408);
        }
    } else if (counted && !hold(c, c->head.content_length)) {
        return reject(c, 503);
    }
    c->consumed = total;
    return 1;
}

SlString *sl_http_method(HttpConn *c) { return sl_string_copy_valid(c->buf + c->pos, (int64_t)c->head.method_len); }

SlString *sl_http_path(HttpConn *c) { return sl_string_copy_valid(c->buf + c->pos + c->head.path_at, (int64_t)c->head.path_len); }

static SlString EMPTY = SL_LITERAL("");

SlString *sl_http_query(HttpConn *c) {
    if (c->head.query_len == 0) return &EMPTY;
    return sl_string_copy_valid(c->buf + c->pos + c->head.query_at, (int64_t)c->head.query_len);
}

SlString *sl_http_head(HttpConn *c) { return sl_string_copy_valid(c->buf + c->pos + c->head.headers_at, (int64_t)c->head.headers_len); }

SlString *sl_http_body(HttpConn *c) {
    if (c->body) {
        char *body = c->body;
        c->body = NULL;
        body[c->head.content_length] = 0;
        return sl_string_take(body, c->head.content_length);
    }
    if (c->head.content_length == 0) return &EMPTY;
    return sl_string_copy(c->buf + c->pos + c->head_len, c->head.content_length);
}

#define SMALL_HEAD 1024

/* A response's status line and headers, through the blank line after them: in `small`, which has SMALL_HEAD bytes, if they fit, and otherwise in a new buffer. */
__attribute__((always_inline)) static inline char *response_head(HttpConn *c, int64_t status, SlString *headers, int64_t length, bool keep_alive, char *small, size_t *n) {
    size_t date_len;
    const char *date = date_now(&date_len);
    size_t room = (size_t)headers->len + 256;
    char *head = room <= SMALL_HEAD ? small : malloc(room);
    if (!head) abort();
    size_t at = (size_t)snprintf(head, room, "HTTP/1.1 %d %s\r\nDate: %s\r\n", (int)status, status_text(status), date);
    /* A 304 says nothing of the length of what it stands for, as RFC 9110 8.6 would have it be that length if it said any. A 205 has no body (15.3.6), which
       it says with a length of 0, whatever it was given. */
    if (status != 204 && status != 304) at += (size_t)snprintf(head + at, room - at, "Content-Length: %lld\r\n", (long long)(status == 205 ? 0 : length));
    if (!keep_alive) {
        at += (size_t)snprintf(head + at, room - at, "Connection: close\r\n");
    } else if (c->head.http10) {
        at += (size_t)snprintf(head + at, room - at, "Connection: keep-alive\r\n");
    }
    memcpy(head + at, headers->bytes, (size_t)headers->len);
    at += (size_t)headers->len;
    memcpy(head + at, "\r\n", 2);
    *n = at + 2;
    return head;
}

static bool has_body(HttpConn *c, int64_t status) { return status != 204 && status != 205 && status != 304 && !c->head.is_head; }

static bool keeps_alive(HttpConn *c) { return c->head.keep_alive && !atomic_load_explicit(&bound_first[c->id].stopping, memory_order_relaxed); }

bool sl_http_respond(HttpConn *c, int64_t status, SlString *headers, SlString *body) {
    /* A 400 the parser knows the reason for says it as `detail`, if the app's `errors` gives the usual problem. It's written here, as C has the reason and
       a server then needs no JSON writer for it. */
    static const char USUAL_400[] = "{\"type\":\"about:blank\",\"title\":\"Bad Request\",\"status\":400,\"code\":\"bad_request\"}";
    char said[256];
    SlString saying;
    if (status == 400 && c->head.why && (size_t)body->len == sizeof USUAL_400 - 1 && memcmp(body->bytes, USUAL_400, sizeof USUAL_400 - 1) == 0) {
        saying = (SlString){.len = snprintf(said, sizeof said, "%.*s,\"detail\":\"%s\"}", (int)body->len - 1, body->bytes, c->head.why), .bytes = said};
        body = &saying;
    }
    const bool keep_alive = keeps_alive(c);
    char small[SMALL_HEAD];
    size_t n;
    char *head = response_head(c, status, headers, body->len, keep_alive, small, &n);
    /* The head and the body in one call, each from where it is. */
    struct iovec iov[2] = {{head, n}, {(void *)body->bytes, (size_t)body->len}};
    bool sent = send_all_now(c, iov, !has_body(c, status) || body->len == 0 ? 1 : 2);
    if (head != small) free(head);
    if (sent && !keep_alive) linger(c);
    return sent && keep_alive;
}

/*
 * A response whose body is a file, which `.static` gives for a file from a directory. The file is never all in memory. Over a plain connection on Linux, the
 * kernel moves its bytes from the page cache to the socket with sendfile, so they never pass through the program. Over TLS the same goes once the kernel has the
 * keys and encrypts them on the way, as ktls.h says. Otherwise, or where sendfile can't be used, they're read a piece at a time and written. A program that never
 * gives such a response has none of this in it.
 *
 * Its length is the file's size when it's opened, which is what the head says. Once any of the body has gone, nothing else can be said on this connection:
 * a send that stops short, for any reason, ends it, and the client knows from that `Content-Length` that what it got was cut short. The reasons are the client
 * leaving or not reading for `readTimeout`, the task being cancelled, as when the server gives up on
 * draining, and the file getting shorter while it's sent, which sendfile says by sending nothing. A file that grows is sent as long as it was.
 */
#define FILE_PIECE 65536 /* how much is read at a time where it's written by the program, and the most that's sent that way with the head */
#define FILE_RUN (1 << 20) /* the most one sendfile is asked for, so that a client that keeps up still lets other tasks have a turn between runs */

/* A head with a file's bytes about to follow it from sendfile. MSG_MORE holds it back for them, so the two share a packet as one write's would: the connection
 * has TCP_NODELAY, and without this the head would go in a packet of its own. */
static bool send_head_more(HttpConn *c, const char *head, size_t len, uint64_t *deadline) {
    while (len > 0) {
        const ssize_t sent = sl_io_write_more(c->fd, head, len);
        if (sent > 0) {
            head += sent;
            *deadline = sending_deadline(c);
            len -= (size_t)sent;
        } else if (sent < 0 && errno == EAGAIN) {
            if (!wait_to_send(c, true, deadline)) return false;
        } else if (sent == 0 || errno != EINTR) {
            return false;
        }
    }
    return true;
}

/* `len` bytes of the file from `at`, after the head has gone, into a buffer of FILE_PIECE that's made if it isn't there. False if the file has fewer, or the task
 * was cancelled while the read was on the pool. */
static bool read_piece(int file, char **piece, int64_t at, size_t len) {
    if (!*piece) *piece = malloc(FILE_PIECE); /* not on the stack, where it would add to what every connection keeps */
    if (!*piece) return false;
    const int64_t got = sl_fs_pread(file, *piece, len, at, sl_blocking_fs);
    return !sl_unwinding && got == (int64_t)len;
}

/* The rest of the body, `len` bytes of the file from `at`. True only if all of them went. Whatever stops it, the connection is then partway through a body, and
 * the caller closes it. */
static bool send_file_body(HttpConn *c, int file, int64_t at, int64_t len, uint64_t *deadline, char **piece) {
    bool direct = kernel_sends(c);
    while (len > 0) {
        if (!direct) {
            const size_t want = len < FILE_PIECE ? (size_t)len : FILE_PIECE;
            if (!read_piece(file, piece, at, want)) return false;
            struct iovec iov = {*piece, want};
            if (!send_all(c, &iov, 1, deadline)) return false;
            at += (int64_t)want;
            len -= (int64_t)want;
            continue;
        }
        const size_t run = len < FILE_RUN ? (size_t)len : FILE_RUN;
        /* What went moves `at` on, and whatever didn't is asked for again from there: a short send is only the socket being full. */
        const int64_t sent = sl_send_file(c->fd, file, &at, run);
        if (sl_unwinding) return false; /* cancelled while it was on the pool */
        if (sent > 0) {
            len -= sent;
            *deadline = sending_deadline(c); /* some went, so the client is reading */
            /* A whole run went without waiting, as it does to a client that keeps up: the others get a turn, as between requests in a row. */
            if ((size_t)sent == run && len > 0) {
                sl_yield();
                if (sl_unwinding) return false;
            }
            continue;
        }
        if (sent == 0) return false; /* the file ends before its size said, so it got shorter */
        if (errno == EINTR) continue;
        if (errno == EAGAIN) { /* the socket is full: wait for room, as a write does */
            if (!wait_to_send(c, true, deadline)) return false;
            continue;
        }
        /* The system or the file system can't, which shows before anything's sent, so the rest goes the other way. */
        if (errno == ENOSYS || errno == EINVAL) {
            direct = false;
            continue;
        }
        return false; /* EPIPE or ECONNRESET: the client left */
    }
    return true;
}

/* What a file that's gone by the time it's sent gets, with nothing of it sent: a 404 as `problemFor` shows one. The app's `errors` aren't asked, as they were
 * asked for this response already, and this keeps what that costs out of every server. */
static bool respond_gone(HttpConn *c) {
    static SlString TYPE = SL_LITERAL("Content-Type: application/problem+json\r\n");
    SlString *body = sl_http_own_problem(404);
    const bool on = sl_http_respond(c, 404, &TYPE, body);
    sl_release(body);
    return on;
}

/*
 * A file a response sends. A response is a value, which can be kept, shared between tasks and sent many times, so it names its file in a string, and the file is
 * opened as it's sent:
 * - `p` and a path, for `http.file`, opened as it is.
 * - For `.static`: `s`, the tag the file had when the request was answered (its time in nanoseconds, `-`, its size), a space, the length of the directory in bytes,
 *   `:`, the directory, and the name under it. It's opened beneath the directory with the same checks as when the request was answered. If its tag has changed
 *   since, as when a deploy renames another file over it, the head's `ETag` and `Last-Modified` are made again from the file that's sent, so the head and the
 *   bytes always describe one file. A compressed copy that's gone by then gives way to the plain file, without its `Content-Encoding`.
 */

/*
 * The file at `name` under `dir`, as `.static` serves it: a regular file reached from the directory by parts that don't start with `.`, through links whose
 * targets are relative, stay inside it and have no such parts either. What's checked is the path: a hard link inside the directory to a file outside it can't be
 * told from the file, and is served. Nothing that isn't a regular file is ever opened to read, as opening a device or a FIFO can do something, such as let a
 * writer that's waiting go on.
 *
 * There are two ways to it, which agree. The quick one, on Linux, is one openat2 that stays beneath the directory and follows no links, from the kernel's cache
 * of names alone, so it can be made where the task is. A name with a link in it, one that isn't in the cache, or a kernel without openat2 or its RESOLVE_CACHED
 * (which came in 5.12) takes the other: a part at a time from the directory, each link followed by hand, on the pool. On macOS that's the only way.
 */
#ifdef __linux__
#ifndef SYS_openat2
#define SYS_openat2 437
#endif
#define RESOLVE_LINKS_NONE (0x02 | 0x04) /* RESOLVE_NO_MAGICLINKS | RESOLVE_NO_SYMLINKS */
#define RESOLVE_INSIDE 0x08 /* RESOLVE_BENEATH */
#define RESOLVE_CACHE_ONLY 0x20 /* RESOLVE_CACHED: only from the kernel's name cache, or EAGAIN */
#define PATH_ONLY O_PATH /* a descriptor that names a file without opening it, as one opened to read would be */
#else
#define PATH_ONLY O_RDONLY
#endif
#define MOST_LINKS 40 /* as Linux follows at most */

/* What the kernel lacks, found once for the whole process: 1 for openat2 without RESOLVE_CACHED, 2 for no openat2 at all. */
static _Atomic int openat2_lacks;

/* `named`, a regular file just stat'd as `info` and opened only as a path, opened again to read. Through /proc that's the same file whatever has happened to its
 * name. Without /proc it's opened again by `name` from `dir`, and must turn out to be the same file, which leaves only someone who can write in the directory able
 * to have something else opened in between. -1 if it isn't the same. */
static int open_to_read(int named, int dir, const char *name, const struct stat *info) {
#ifdef __linux__
    char self[64];
    snprintf(self, sizeof self, "/proc/self/fd/%d", named);
    int fd = open(self, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
    if (fd < 0) fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_NOFOLLOW | O_CLOEXEC);
#else
    (void)named;
    const int fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_NOFOLLOW | O_CLOEXEC);
#endif
    struct stat now;
    if (fd >= 0 && (fstat(fd, &now) != 0 || now.st_dev != info->st_dev || now.st_ino != info->st_ino)) {
        close(fd);
        return -1;
    }
    return fd;
}

#ifdef __linux__
/* The quick way: -1 with `errno` if it can't say, which is EAGAIN for what isn't in the cache and ELOOP for a link, or ENOENT if it's not to be served. Not `to_read`,
 * what's given is the descriptor that only names the file, which is all its tag needs. `*dir` is the directory, opened the first time and left open for the
 * caller to close, so a file's compressed copies can be looked for from it too. */
static int quick_open(int *dir, const char *dir_path, const char *name, bool cached, bool to_read, struct stat *info) {
    struct {
        uint64_t flags, mode, resolve;
    } how = {O_PATH | O_DIRECTORY | O_CLOEXEC, 0, cached ? RESOLVE_CACHE_ONLY : 0};
    if (*dir < 0) *dir = (int)syscall(SYS_openat2, AT_FDCWD, dir_path, &how, sizeof how);
    if (*dir < 0) return -1;
    how.flags = O_PATH | O_CLOEXEC; /* and not O_NOFOLLOW, with which a link at the end would be opened itself rather than refused */
    how.resolve = RESOLVE_INSIDE | RESOLVE_LINKS_NONE | (cached ? RESOLVE_CACHE_ONLY : 0);
    const int named = (int)syscall(SYS_openat2, *dir, name, &how, sizeof how);
    int fd = -1, error = errno;
    if (named >= 0) {
        fd = fstat(named, info) == 0 && S_ISREG(info->st_mode) ? (to_read ? open_to_read(named, *dir, name, info) : named) : -1;
        error = ENOENT;
        if (fd != named) close(named);
    }
    errno = error;
    return fd;
}
#endif

/* The other way, a part at a time, following links by hand. -1 if it's not there or not to be served. Not `to_read`, as `quick_open`. */
static int walk_open(const char *dir_path, const char *name, bool to_read, struct stat *info) {
    if (name[0] == '/') return -1;
    int dirs[64], depth = 0, links = 0, fd = -1;
    dirs[0] = open(dir_path, PATH_ONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirs[0] < 0) return -1;
    /* What's left to follow, which a link's target goes in front of. */
    char left[2 * PATH_MAX], target[PATH_MAX];
    if (snprintf(left, sizeof left, "%s", name) >= (int)sizeof left) left[0] = 0;
    char *at = left;
    while (*at) {
        char *end = strchr(at, '/');
        if (end) *end = 0;
        char *const part = at, *const rest = end ? end + 1 : at + strlen(at);
        at = rest;
        if (part[0] == 0 || strcmp(part, ".") == 0) continue;
        if (strcmp(part, "..") == 0) {
            if (depth == 0) break; /* above the directory */
            close(dirs[depth--]);
            continue;
        }
        struct stat found;
        if (part[0] == '.' || fstatat(dirs[depth], part, &found, AT_SYMLINK_NOFOLLOW) != 0) break;
        if (S_ISLNK(found.st_mode)) {
            const ssize_t n = ++links <= MOST_LINKS ? readlinkat(dirs[depth], part, target, sizeof target - 1) : -1;
            if (n <= 0 || (size_t)n >= sizeof target - 1 || target[0] == '/') break; /* a link out of it, as one from the root is, isn't followed */
            target[n] = 0;
            const size_t rest_len = strlen(rest);
            if ((size_t)n + 1 + rest_len >= sizeof left) break;
            memmove(left + n + 1, rest, rest_len + 1);
            memcpy(left, target, (size_t)n);
            left[n] = '/';
            at = left;
            continue;
        }
        if (S_ISDIR(found.st_mode) && *rest && depth + 1 < (int)(sizeof dirs / sizeof *dirs)) {
            const int next = openat(dirs[depth], part, PATH_ONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            struct stat opened;
            if (next < 0 || fstat(next, &opened) != 0 || opened.st_ino != found.st_ino || opened.st_dev != found.st_dev) {
                if (next >= 0) close(next);
                break;
            }
            dirs[++depth] = next;
            continue;
        }
        if (S_ISREG(found.st_mode) && !*rest) {
#ifdef __linux__
            const int named = openat(dirs[depth], part, O_PATH | O_NOFOLLOW | O_CLOEXEC);
            if (named >= 0 && fstat(named, info) == 0 && info->st_ino == found.st_ino && info->st_dev == found.st_dev) fd = to_read ? open_to_read(named, dirs[depth], part, info) : named;
            if (named >= 0 && fd != named) close(named);
#else
            /* No way to name a file without opening it: fstatat said it's a regular file, so only someone who can write in the directory could put something
             * else there in between, and O_NONBLOCK keeps a FIFO from holding this up. */
            (void)to_read;
            *info = found;
            fd = open_to_read(-1, dirs[depth], part, info);
#endif
        }
        break;
    }
    for (int i = 0; i <= depth; i++) close(dirs[i]);
    return fd;
}

typedef struct StaticOpen {
    const char *dir, *name;
    bool to_read;
    int fd;
    struct stat info;
} StaticOpen;

static void walk_job(void *arg) {
    StaticOpen *o = arg;
    o->fd = walk_open(o->dir, o->name, o->to_read, &o->info);
}

/* From a task: the quick way where it can say, and otherwise the other, on the pool unless nothing else could be waiting. -1 if it isn't there or isn't to be
 * served. Not `to_read`, it's for the file's tag, and on Linux the descriptor given only names the file, which takes two calls fewer than opening it.
 * `*quick_dir` is the quick way's directory, as `quick_open` has it. */
static int static_open_from(int *quick_dir, const char *dir, const char *name, bool to_read, struct stat *info) {
    if (sl_test_reads) {
        char joined[PATH_MAX];
        const int n = snprintf(joined, sizeof joined, "%s/%s", dir, name);
        if (n > 0 && (size_t)n < sizeof joined) sl_test_reads(joined, n);
    }
    StaticOpen o = {dir, name, to_read, -1, {0}};
    bool pool = false;
    sl_blocking_fs(NULL, &pool);
#ifdef __linux__
    const int lacks = atomic_load_explicit(&openat2_lacks, memory_order_relaxed);
    /* Where it would have to wait, only what's in the cache, and where nothing else is waiting, anything. */
    if (lacks == 0 || (lacks == 1 && !pool)) {
        o.fd = quick_open(quick_dir, dir, name, pool, to_read, &o.info);
        const int error = errno;
        if (o.fd >= 0 || error == ENOENT || error == ENOTDIR || error == EACCES) goto opened;
        if (error == ENOSYS || error == EPERM) atomic_store_explicit(&openat2_lacks, 2, memory_order_relaxed);
        if (error == EINVAL && pool) atomic_store_explicit(&openat2_lacks, 1, memory_order_relaxed);
    }
#else
    (void)quick_dir;
#endif
    if (pool) {
        sl_blocking(walk_job, &o);
    } else {
        walk_job(&o);
    }
#ifdef __linux__
opened:
#endif
    if (o.fd >= 0 && sl_unwinding) {
        close(o.fd);
        return -1;
    }
    *info = o.info;
    return o.fd;
}

static int static_open(const char *dir, const char *name, bool to_read, struct stat *info) {
    int quick_dir = -1;
    const int fd = static_open_from(&quick_dir, dir, name, to_read, info);
    if (quick_dir >= 0) close(quick_dir);
    return fd;
}

/* The tag `.static` gives a file, its time and its size: ETag has it in quotes. */
static int file_tag(const struct stat *info, char *out, size_t room, int64_t *mtime_s) {
#ifdef __APPLE__
    const struct timespec t = info->st_mtimespec;
#else
    const struct timespec t = info->st_mtim;
#endif
    *mtime_s = (int64_t)t.tv_sec;
    return snprintf(out, room, "%lld-%lld", (long long)t.tv_sec * 1000000000 + t.tv_nsec, (long long)info->st_size);
}

SlString *sl_http_static_tag(SlString *dir, SlString *name) {
    if (strlen(dir->bytes) != (size_t)dir->len || strlen(name->bytes) != (size_t)name->len) return NULL;
    struct stat info;
    const int fd = static_open(dir->bytes, name->bytes, false, &info);
    if (fd < 0) return NULL;
    close(fd);
    char tag[64];
    int64_t mtime_s;
    return sl_string_copy(tag, file_tag(&info, tag, sizeof tag, &mtime_s));
}

/* An array, not a literal: literals share one section that a plain server links whole, and its image mustn't change. */
static const char ZST[] = ".zst";

/* The tags of `name` and of its compressed copies, `name.br`, `name.zst` and `name.gz`, as `sl_http_static_tag` gives each, with `|` between them and
 * nothing for a copy that isn't there. NULL if `name` isn't. The quick way opens the directory once for all four. */
SlString *sl_http_static_tags(SlString *dir, SlString *name) {
    if (strlen(dir->bytes) != (size_t)dir->len || strlen(name->bytes) != (size_t)name->len) return NULL;
    static const char *const COPIES[] = {".br", ZST, ".gz"};
    char tags[4 * 64], copy[PATH_MAX];
    size_t len = 0;
    int quick_dir = -1;
    for (int i = 0; i < 4; i++) {
        if (i > 0) tags[len++] = '|';
        struct stat info;
        const bool named = i == 0 || snprintf(copy, sizeof copy, "%s%s", name->bytes, COPIES[i - 1]) < (int)sizeof copy;
        const int fd = named ? static_open_from(&quick_dir, dir->bytes, i == 0 ? name->bytes : copy, false, &info) : -1;
        if (fd < 0 && i == 0) break;
        if (fd < 0) continue;
        close(fd);
        int64_t mtime_s;
        len += (size_t)file_tag(&info, tags + len, 64, &mtime_s);
    }
    if (quick_dir >= 0) close(quick_dir);
    return len == 0 ? NULL : sl_string_copy(tags, (int64_t)len);
}

/* The file a response names, opened, with its size. For one from `.static`, `tag` is what it is now and `was` what it was when the request was answered, and
 * `plain` says it's the plain file in place of a compressed copy that's gone. -1 if it's gone, or the name is malformed, as a program's own `file` can be. */
static int open_named(SlString *named, int64_t *size, char *tag, size_t room, const char **was, int64_t *mtime_s, bool *plain) {
    *was = NULL;
    *plain = false;
    SlString after_trailers;
    size_t trailers_len;
    (void)sl_http_trailers(named, &trailers_len, &after_trailers);
    SlString *spec = &after_trailers;
    if (spec->len > 0 && spec->bytes[0] == 'p') {
        SlString *path = sl_string_copy(spec->bytes + 1, spec->len - 1);
        const int fd = sl_fs_open_read(path, size, sl_blocking_fs);
        sl_release(path);
        return fd;
    }
    const char *space = spec->len > 0 && (spec->bytes[0] == 's' || spec->bytes[0] == 'c') ? memchr(spec->bytes, ' ', (size_t)spec->len) : NULL;
    char *after;
    const long dir_len = space ? strtol(space + 1, &after, 10) : -1;
    if (!space || dir_len <= 0 || dir_len >= PATH_MAX || *after != ':' || after + 1 + dir_len > spec->bytes + spec->len) return -1;
    char dir[PATH_MAX];
    memcpy(dir, after + 1, (size_t)dir_len);
    dir[dir_len] = 0;
    struct stat info;
    const char *name = after + 1 + dir_len;
    int fd = static_open(dir, name, true, &info);
    const char *dot = strrchr(name, '.');
    if (fd < 0 && !sl_unwinding && spec->bytes[0] == 'c' && dot && dot > name && (strcmp(dot, ".br") == 0 || strcmp(dot, ZST) == 0 || strcmp(dot, ".gz") == 0)) {
        char plain_name[PATH_MAX];
        snprintf(plain_name, sizeof plain_name, "%.*s", (int)(dot - name), name);
        fd = static_open(dir, plain_name, true, &info);
        *plain = fd >= 0;
    }
    if (fd < 0) return -1;
    *size = (int64_t)info.st_size;
    file_tag(&info, tag, room, mtime_s);
    *was = spec->bytes + 1;
    return fd;
}

/* What `Response.sent()` gives for a file: all of it, read now, or nothing if it can't be. A compressed copy that's gone gives nothing too. What's sent then is the
 * plain file, with a head made again to say so, and `sent` can't change the head the response has, which still says what the copy was. */
SlString *sl_http_file_bytes(SlString *spec) {
    int64_t size = 0, mtime_s;
    char tag[64];
    const char *was;
    bool plain;
    const int fd = open_named(spec, &size, tag, sizeof tag, &was, &mtime_s, &plain);
    if (fd >= 0 && plain) { close(fd); return sl_string_copy("", 0); } /* the plain file, as the copy's gone */
    if (fd < 0) return sl_string_copy("", 0);
    char *into = malloc((size_t)size + 1);
    if (!into) abort();
    const int64_t got = sl_fs_pread(fd, into, (size_t)size, 0, sl_blocking_fs);
    close(fd);
    into[got] = 0;
    return sl_string_take(into, got);
}

/* `headers` with its `ETag` and `Last-Modified` lines made again for a file whose tag is `tag` now, and without its `Content-Encoding` if it's the `plain` file. */
static SlString *retagged(SlString *headers, const char *tag, int64_t mtime_s, bool plain) {
    SlBuilder b;
    sl_b_init(&b);
    for (const char *line = headers->bytes, *end = headers->bytes + headers->len; line < end;) {
        const char *next = memchr(line, '\n', (size_t)(end - line));
        next = next ? next + 1 : end;
        if (next - line >= 6 && strncasecmp(line, "ETag: ", 6) == 0) {
            sl_b_text(&b, "ETag: \"");
            sl_b_text(&b, tag);
            sl_b_text(&b, "\"\r\n");
        } else if (next - line >= 15 && strncasecmp(line, "Last-Modified: ", 15) == 0) {
            SlString *date = sl_http_date(mtime_s);
            sl_b_text(&b, "Last-Modified: ");
            sl_b_bytes(&b, date->bytes, date->len);
            sl_b_text(&b, "\r\n");
            sl_release(date);
        } else if (!(plain && next - line >= 18 && strncasecmp(line, "Content-Encoding: ", 18) == 0)) {
            sl_b_bytes(&b, line, next - line);
        }
        line = next;
    }
    return sl_b_finish(&b);
}

static bool respond_file(HttpConn *c, int64_t status, SlString *headers, SlString *spec) {
    int64_t size = 0, mtime_s = 0;
    char tag[64];
    const char *was;
    bool plain;
    const int file = open_named(spec, &size, tag, sizeof tag, &was, &mtime_s, &plain);
    if (file < 0) return !sl_unwinding && respond_gone(c);
    if (sl_unwinding) {
        close(file);
        return false;
    }
    const size_t tag_len = strlen(tag);
    SlString *changed = was && (plain || strncmp(was, tag, tag_len) != 0 || was[tag_len] != ' ') ? retagged(headers, tag, mtime_s, plain) : NULL;
    if (changed) headers = changed;
    const bool keep_alive = keeps_alive(c), body = has_body(c, status) && size > 0;
    /* One deadline for all of the response, which each send moves on as the client takes some. */
    uint64_t deadline = sending_deadline(c);
    char small[SMALL_HEAD], *piece = NULL;
    size_t n;
    char *head = response_head(c, status, headers, size, keep_alive, small, &n);
    int64_t answer;
    if (!body) {
        struct iovec iov = {head, n};
        answer = send_all(c, &iov, 1, &deadline);
    } else if (!kernel_sends(c) || size <= FILE_PIECE) {
        /* The head and the start of the body in one write, as a body in memory would go: a small file whole, without the calls sendfile needs around it, and
         * over TLS one record when it fits. A file that's shorter by now than its size said is answered as one that's gone, as nothing has been sent. */
        const size_t first = size < FILE_PIECE ? (size_t)size : FILE_PIECE;
        if (!read_piece(file, &piece, 0, first)) {
            answer = sl_unwinding ? 0 : -1;
        } else {
            struct iovec iov[2] = {{head, n}, {piece, first}};
            answer = send_all(c, iov, 2, &deadline) && send_file_body(c, file, (int64_t)first, size - (int64_t)first, &deadline, &piece);
        }
    } else {
        answer = send_head_more(c, head, n, &deadline) && send_file_body(c, file, 0, size, &deadline, &piece);
    }
    close(file);
    free(piece);
    if (head != small) free(head);
    if (changed) sl_release(changed);
    if (answer < 0) return respond_gone(c);
    if (answer && !keep_alive) linger(c);
    return answer && keep_alive;
}

/* Set by what makes a response with a file in it, so a server that never sends one has none of the above. It isn't `static`, as the compiler would then see the
 * one function it's ever set to and call that. Unset, there's no such response to send. Every worker sets it to the same thing, so it's atomic only so that
 * isn't a race. */
_Atomic(bool (*)(HttpConn *, int64_t, SlString *, SlString *, SlString *)) sl_http_file_responder;

bool sl_http_respond_file(HttpConn *c, int64_t status, SlString *headers, SlString *body, SlString *file) {
    bool (*respond)(HttpConn *, int64_t, SlString *, SlString *, SlString *) = atomic_load_explicit(&sl_http_file_responder, memory_order_relaxed);
    return respond ? respond(c, status, headers, body, file) : sl_http_respond(c, status, headers, body);
}

/* A file response sends its file only if what it would send otherwise is empty, so one rewritten with a body of its own, as an error turned into XML is, sends
 * that. A status that has no body, a 204 or a 304, doesn't open the file at all. */
static bool respond_file_or_body(HttpConn *c, int64_t status, SlString *headers, SlString *body, SlString *spec) {
    return body->len == 0 && status != 204 && status != 304 ? respond_file(c, status, headers, spec) : sl_http_respond(c, status, headers, body);
}

/* Unless trailers came first, whose responder sends files too. */
void sl_http_sends_files(void) {
    bool (*none)(HttpConn *, int64_t, SlString *, SlString *, SlString *) = NULL;
    atomic_compare_exchange_strong(&sl_http_file_responder, &none, respond_file_or_body);
}

/*
 * Trailers, which a response's spec holds in front of any file it names, as `t`, their length, `:` and the lines. Over HTTP/1.1 they need a chunked body, so a
 * body in memory goes as one chunk with them after it. A client of HTTP/1.0, a `HEAD`, a status with no body and a file all get the response without them.
 */
const char *sl_http_trailers(SlString *spec, size_t *len, SlString *rest) {
    *rest = (SlString){.len = spec->len, .bytes = spec->bytes};
    if (spec->len < 3 || spec->bytes[0] != 't') return NULL;
    char *after;
    const long n = strtol(spec->bytes + 1, &after, 10);
    if (n <= 0 || *after != ':' || after + 1 + n > spec->bytes + spec->len) return NULL;
    *len = (size_t)n;
    rest->bytes = after + 1 + n;
    rest->len = spec->len - (rest->bytes - spec->bytes);
    return after + 1;
}

static bool respond_trailed(HttpConn *c, int64_t status, SlString *headers, SlString *body, SlString *spec) {
    SlString rest;
    size_t len = 0;
    const char *lines = sl_http_trailers(spec, &len, &rest);
    const bool any = has_body(c, status) && !c->head.http10;
    if (rest.len > 0 && body->len == 0 && status != 204 && status != 205 && status != 304) return respond_file(c, status, headers, &rest);
    if (!lines || !any) return sl_http_respond(c, status, headers, body);
    const bool keep_alive = keeps_alive(c);
    SlString *date = sl_http_date_now();
    char start[160], size[24];
    /* Arrays, which a server without trailers doesn't have, where a literal stays with the rest. */
    static const char START[] = "HTTP/1.1 %d %s\r\nDate: %s\r\nTransfer-Encoding: chunked\r\n%s", SIZE[] = "%llx\r\n", LAST[] = "0\r\n";
    const int n = snprintf(start, sizeof start, START, (int)status, status_text(status), date->bytes, keep_alive ? "" : "Connection: close\r\n");
    sl_release(date);
    struct iovec iov[9];
    int count = 0;
    iov[count++] = (struct iovec){start, (size_t)n};
    iov[count++] = (struct iovec){(void *)headers->bytes, (size_t)headers->len};
    iov[count++] = (struct iovec){(void *)"\r\n", 2};
    if (body->len > 0) {
        iov[count++] = (struct iovec){size, (size_t)snprintf(size, sizeof size, SIZE, (unsigned long long)body->len)};
        iov[count++] = (struct iovec){(void *)body->bytes, (size_t)body->len};
        iov[count++] = (struct iovec){(void *)"\r\n", 2};
    }
    iov[count++] = (struct iovec){(void *)LAST, 3};
    iov[count++] = (struct iovec){(void *)lines, len};
    iov[count++] = (struct iovec){(void *)"\r\n", 2};
    const bool sent = send_all_now(c, iov, count);
    if (sent && !keep_alive) linger(c);
    return sent && keep_alive;
}

/* A spec with `line` added to its trailers, and responses sent with what trailers say from here on. */
SlString *sl_http_trailed(SlString *spec, SlString *line) {
    atomic_store_explicit(&sl_http_file_responder, respond_trailed, memory_order_relaxed);
    SlString rest;
    size_t len = 0;
    const char *lines = sl_http_trailers(spec, &len, &rest);
    SlBuilder b;
    sl_b_init(&b);
    char count[24];
    static const char COUNT[] = "t%zu:";
    snprintf(count, sizeof count, COUNT, len + (size_t)line->len);
    sl_b_text(&b, count);
    if (lines) sl_b_bytes(&b, lines, (int64_t)len);
    sl_b_bytes(&b, line->bytes, line->len);
    sl_b_bytes(&b, rest.bytes, rest.len);
    return sl_b_finish(&b);
}


/*
 * A response that goes on as long as it likes: server-sent events, the only user so far. It has no length, and ends the connection, which is what says it's over. Code that
 * doesn't use it pays nothing for it beyond `c->task`. `eventStream` in http.slop has the rest, including how the server carries on as if a handler had returned an ordinary response.
 */

#ifndef TCP_KEEPIDLE
#define TCP_KEEPIDLE TCP_KEEPALIVE /* macOS's name for it */
#endif

static void stream_socket_options(int fd) {
    /* The kernel's limit on what's waiting for a client that isn't reading, which it doubles. A chat's worth of events, rather than the few MiB it would grow to. */
    const int buffer = 128 * 1024;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, sizeof buffer);
    /* A client whose machine went away says nothing, so the kernel probes it. Finding out takes a minute, at no cost here until then. */
    const int on = 1, after = 30, every = 10, probes = 3;
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &after, sizeof after);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &every, sizeof every);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &probes, sizeof probes);
}

static bool same_text(SlString *a, SlString *b) { return a->len == b->len && memcmp(a->bytes, b->bytes, (size_t)a->len) == 0; }

/* Whether `s` is what's at `at` in the connection's buffer, as `sl_http_path` and `sl_http_head` would copy it. Those mend bytes that aren't UTF-8, so when the bytes differ it asks them. */
static bool asked_text(HttpConn *c, size_t at, size_t len, SlString *s, SlString *(*copy)(HttpConn *)) {
    if (s->len == (int64_t)len && memcmp(c->buf + c->pos + at, s->bytes, len) == 0) return true;
    SlString *asked = copy(c);
    const bool same = same_text(asked, s);
    sl_release(asked);
    return same;
}

static int64_t serials;

/* A number for the request a connection has just read, which the `Request` made from it keeps as its `connection`. A copy of that request keeps it
 * too, as a filter's changed one does, whatever its `gone`. A request made with `http.request` has none, and one kept from before on a kept-alive connection
 * has an older one, so neither is answered on this connection. */
int64_t sl_http_serial(HttpConn *c) { return c->serial = __atomic_add_fetch(&serials, 1, __ATOMIC_RELAXED); }

/* The connection this task is answering, or NULL if `serial` isn't the number of the request it got, as with `App.handle` called in a handler with a request
 * made up there, which mustn't take the connection from under that handler. */
static HttpConn *answering(int64_t serial) {
    HttpConn *c = sl_task_answering(sl_current_task());
    return c && serial != 0 && c->serial == serial ? c : NULL;
}

/* The routes filters are around, which `Request.route` reads by number from 1: noted as each route's filters are made, and kept for as long as the program
 * runs, as a request can outlive its app. */
typedef struct RouteNote { char *method, *pattern; int64_t method_len, pattern_len, index; } RouteNote;
static RouteNote *route_notes;
static int64_t route_notes_len, route_notes_cap;
static pthread_mutex_t route_notes_lock = PTHREAD_MUTEX_INITIALIZER;

static char *kept_copy(SlString *s) {
    char *out = malloc((size_t)s->len + 1);
    if (!out) abort();
    memcpy(out, s->bytes, (size_t)s->len);
    return out;
}

int64_t sl_http_route_note(SlString *method, SlString *pattern, int64_t index) {
    RouteNote note = {kept_copy(method), kept_copy(pattern), method->len, pattern->len, index};
    pthread_mutex_lock(&route_notes_lock);
    if (route_notes_len == route_notes_cap) {
        route_notes_cap = route_notes_cap ? route_notes_cap * 2 : 16;
        route_notes = realloc(route_notes, (size_t)route_notes_cap * sizeof *route_notes);
        if (!route_notes) abort();
    }
    route_notes[route_notes_len++] = note;
    const int64_t id = route_notes_len;
    pthread_mutex_unlock(&route_notes_lock);
    return id;
}

static RouteNote route_noted(int64_t id) {
    pthread_mutex_lock(&route_notes_lock);
    /* `routeNumber` is a field a program can set, so one that was never noted is a route with no method or pattern, which `Request.route` takes for none. */
    const RouteNote note = id >= 1 && id <= route_notes_len ? route_notes[id - 1] : (RouteNote){.method = "", .pattern = ""};
    pthread_mutex_unlock(&route_notes_lock);
    return note;
}

SlString *sl_http_route_method(int64_t id) { const RouteNote n = route_noted(id); return sl_string_copy(n.method, n.method_len); }
SlString *sl_http_route_pattern(int64_t id) { const RouteNote n = route_noted(id); return sl_string_copy(n.pattern, n.pattern_len); }
int64_t sl_http_route_index(int64_t id) { return route_noted(id).index; }

/* Whether a request with this number still has the method and path the connection got, for `App.handle`, which gives the connection only to the same request
 * passed on, and not to one with another path or method made from it. */
bool sl_http_asked(int64_t serial, SlString *method, SlString *path) {
    HttpConn *c = answering(serial);
    return c && asked_text(c, 0, c->head.method_len, method, sl_http_method) && asked_text(c, c->head.path_at, c->head.path_len, path, sl_http_path);
}

/* The address of the client whose request this task is answering, as text, or nothing for a request with no connection, as from `handle`. */
SlString *sl_http_client_address(int64_t serial) {
    HttpConn *c = answering(serial);
    struct sockaddr_storage address;
    uint32_t len = sizeof address;
    char text[INET6_ADDRSTRLEN];
    if (!c || sl_io_getpeername(c->fd, (struct sockaddr *)&address, &len) != 0) return &EMPTY;
    const void *at = address.ss_family == AF_INET6 ? (const void *)&((struct sockaddr_in6 *)&address)->sin6_addr : (const void *)&((struct sockaddr_in *)&address)->sin_addr;
    if (address.ss_family != AF_INET && address.ss_family != AF_INET6) return &EMPTY;
    if (!inet_ntop(address.ss_family, at, text, sizeof text)) return &EMPTY;
    return sl_string_copy(text, (int64_t)strlen(text));
}

bool sl_http_answering_tls(int64_t serial) {
    HttpConn *c = answering(serial);
    return c && c->tls;
}

SlString *sl_http_answering_protocol(int64_t serial) {
    HttpConn *c = answering(serial);
    static const char VERSIONS[] = "1.12"; /* "1.1" and "2", as an array: see `respond_trailed` */
    return c && c->h2s ? sl_string_copy(VERSIONS + 3, 1) : sl_string_copy(VERSIONS, 3);
}

/* What only http_h2.c calls, so a server without it has none of it. */
const HttpH2Ops *sl_http_h2_ops;

bool sl_http_stopping(int64_t id) { return atomic_load_explicit(&bound_first[id].stopping, memory_order_relaxed); }

void sl_http_held_more(HttpConn *c, int64_t more) { atomic_fetch_add_explicit(&bound_first[c->id].held, more, memory_order_relaxed); }

bool sl_http_over_budget(HttpConn *c, int64_t mine) {
    const int64_t all = atomic_load_explicit(&bound_first[c->id].held, memory_order_relaxed);
    return all > bound_first[c->id].max_held && all != mine && all - ahead_of(c->id) > bound_first[c->id].max_held;
}

void sl_http_unhold(HttpConn *c) { unhold(c); }

void sl_http_count_refused(int status, int64_t by) {
    if (status >= 400 && status < 600) atomic_fetch_add_explicit(&refused[status - 400], by, memory_order_relaxed);
}

SlString *sl_http_date_now(void) {
    size_t len;
    const char *text = date_now(&len);
    return sl_string_copy(text, (int64_t)len);
}

int sl_http_open_file(SlString *spec, SlString **headers, int64_t *size) {
    int64_t mtime_s = 0;
    char tag[64];
    const char *was;
    bool plain;
    const int file = open_named(spec, size, tag, sizeof tag, &was, &mtime_s, &plain);
    if (file < 0) return -1;
    const size_t tag_len = strlen(tag);
    if (was && (plain || strncmp(was, tag, tag_len) != 0 || was[tag_len] != ' ')) {
        *headers = retagged(*headers, tag, mtime_s, plain);
    } else {
        sl_retain(*headers);
    }
    return file;
}

void sl_http_h2_offer(int64_t id) {
    Bound *b = bound_at(id);
    if (b && b->tls && sl_http_tls_ops->offer_h2) sl_http_tls_ops->offer_h2(b->tls);
}

/* A stream counts as having nothing to do, so a stop ends it at once. Nothing's sent yet: `headers` go with what's first written. */
int64_t sl_http_stream_open(SlString *headers, int64_t serial) {
    HttpConn *c = answering(serial);
    if (!c) return 0;
    if (c->h2s) return sl_http_h2_ops->stream_open(c, headers);
    stream_socket_options(c->fd);
    c->idle = true; /* a stream */
    if (bound[c->id].ending_idle) end_idle(c);
    sl_retain(headers);
    c->stream_head = headers;
    return (int64_t)(intptr_t)c;
}

bool sl_http_stream_unsent(int64_t stream) { return ((HttpConn *)(intptr_t)stream)->stream_head != NULL; }

/* From here on each write is a chunk, and the head says so, unless this client is too old for chunks; then the only end it gets is the connection closing. Over
 * HTTP/2 every write is a frame already, and this only says that the end has to be asked for, so that one that isn't is a reset. */
void sl_http_stream_chunked(int64_t stream) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    if (c->head.http10) return;
    if (c->h2s) {
        c->chunked = true;
        return;
    }
    static const char LINE[] = "Transfer-Encoding: chunked\r\n";
    const size_t size = (size_t)c->stream_head->len;
    char *joined = malloc(size + sizeof LINE);
    if (!joined) abort();
    memcpy(joined, c->stream_head->bytes, size);
    memcpy(joined + size, LINE, sizeof LINE);
    SlString *const head = sl_string_take(joined, (int64_t)(size + sizeof LINE - 1));
    sl_release(c->stream_head);
    c->stream_head = head;
    c->chunked = true;
}

/* The last chunk, sent only if everything worked, so a client can tell a failure from the end. */
void sl_http_stream_last_chunk(int64_t stream) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    if (!c->chunked) return;
    c->chunked = false;
    if (c->h2s) {
        sl_http_h2_ops->stream_end(c, true);
        return;
    }
    SlString *const last = sl_string_copy("0\r\n\r\n", 5);
    sl_http_stream_write(stream, last);
    sl_release(last);
}

void sl_http_stream_rehead(int64_t stream, SlString *headers) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    if (!c->stream_head) return;
    sl_retain(headers);
    sl_release(c->stream_head);
    c->stream_head = headers;
}

/* The last chunk, with trailers, as gRPC ends with its status, which needs the chunks `sl_http_stream_chunked` asked for. HTTP/2 has its own. */
void sl_http_stream_trail(int64_t stream, SlString *lines) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    if (!c->chunked || c->stream_head || c->h2s) return;
    c->chunked = false;
    SlBuilder b;
    sl_b_init(&b);
    sl_b_bytes(&b, "0\r\n", 3);
    sl_b_string(&b, lines);
    sl_b_bytes(&b, "\r\n", 2);
    SlString *const last = sl_b_finish(&b);
    sl_http_stream_write(stream, last);
    sl_release(last);
}

int64_t sl_http_now_ms(void) { return (int64_t)(sl_now_ns() / 1000000); }

static void turn_drop(SlObj *o) {
    char token;
    while (sl_chan_pop((SlChan *)o, &token)) {}
}

/* Waits until nobody else is `writing`, and then is. False if the task is cancelled first. */
static bool take_writing(HttpConn *c) {
    while (c->writing && !sl_unwinding) {
        if (!c->write_turn) c->write_turn = sl_chan_new(1, 1, turn_drop);
        char token;
        c->write_waiting++;
        (void)sl_chan_recv_within(c->write_turn, &token, INT64_MAX);
        c->write_waiting--;
    }
    if (sl_unwinding) return false;
    c->writing = true;
    return true;
}

/* Done `writing`, and one that's waiting to is woken, also from a task that's being cancelled, which a channel would otherwise refuse even a send that doesn't wait. A
 * token left over from one that gave up waiting only has the next look again. */
static void give_writing(HttpConn *c) {
    c->writing = false;
    if (!c->write_waiting) return;
    const char token = 1;
    SlDefer held = sl_defer_begin();
    (void)sl_chan_try_send(c->write_turn, &token);
    sl_defer_end(held);
}

/* Being unable to send ends the stream, so this wakes sl_http_stream_wait and gives it the chance to say so. What's calling this then stops wherever it next gives way, which is here if it's next. */
void sl_http_stream_write(int64_t stream, SlString *text) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    if (c->h2s) {
        sl_http_h2_ops->stream_write(c, text);
        return;
    }
    if (!take_writing(c)) return;
    SlString *const head = c->stream_head;
    c->stream_head = NULL;
    /* As an array, so that a server with no streams doesn't have it, where a literal stays with the rest. */
    static const char START[] = "HTTP/1.1 200 OK\r\nDate: %s\r\nConnection: close\r\n";
    char start[128];
    char chunk_size[24];
    struct iovec iov[6];
    int count = 0;
    if (head) {
        size_t date_len;
        const int n = snprintf(start, sizeof start, START, date_now(&date_len));
        iov[count++] = (struct iovec){start, (size_t)n};
        iov[count++] = (struct iovec){(void *)head->bytes, (size_t)head->len};
        iov[count++] = (struct iovec){(void *)"\r\n", 2};
    }
    if (c->chunked) iov[count++] = (struct iovec){chunk_size, (size_t)snprintf(chunk_size, sizeof chunk_size, "%zx\r\n", (size_t)text->len)};
    iov[count++] = (struct iovec){(void *)text->bytes, (size_t)text->len};
    if (c->chunked) iov[count++] = (struct iovec){(void *)"\r\n", 2};
    const bool sent = send_all_now(c, iov, count);
    if (head) sl_release(head);
    give_writing(c);
    /* A client that keeps up means this never has to wait, and others still need a turn. */
    if (sent && ++c->burst < BURST) return;
    c->burst = 0;
    if (!sent) end_idle(c);
    sl_yield();
}

/* Until there's nothing more to read: the client left, or something here said to stop by shutting down this side of it. What a client sends is thrown away, encrypted or not, since it can only be
 * more requests that won't be answered. So TLS never hears of it, and has nothing to do to send: what's sending can't want to read, which would take this task's place at the descriptor. */
void sl_http_stream_wait(int64_t stream) {
    if (((HttpConn *)(intptr_t)stream)->h2s) {
        sl_http_h2_ops->stream_wait((HttpConn *)(intptr_t)stream);
        return;
    }
    sl_http_discard_reads(((HttpConn *)(intptr_t)stream)->fd, 0);
}

void sl_http_stream_hang_up(int64_t stream) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    if (c->h2s) {
        sl_http_h2_ops->stream_hang_up(c);
    } else {
        end_idle(c);
    }
}

/* What the server tries to send after this, once the handler returns, doesn't get anywhere, and that's what ends the connection. Unless nothing's been sent, and then what it sends is the
 * answer: a refusal, a panic's 500, or the head of a stream with nothing in it. What the client has sent since has been thrown away, so that's the last on this connection. */
void sl_http_stream_end(int64_t stream) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    if (c->h2s) {
        sl_http_h2_ops->stream_end(c, !c->chunked);
        return;
    }
    if (c->stream_head) {
        sl_release(c->stream_head);
        c->stream_head = NULL;
        c->idle = false;
        c->head.keep_alive = false;
        return;
    }
    finish_sending(c); /* the handler's task has ended by now, and the connection's own only read below TLS */
}

/*
 * A WebSocket, which a connection becomes after a `101`. The connection's own task reads frames, answers pings and the close, and hands each message to the handler, which has a task of its
 * own, as a stream's does. What either sends goes through `ws_write`, one frame at a time. `webSocket` in http.slop has the rest. A connection that never becomes one costs a pointer.
 */
typedef struct HttpSocket {
    WsReader reader;
    size_t taken; /* the bytes read since the reader last gave way */
    bool close_sent, over, broken;
    bool garbled; /* after a frame that broke the rules, as there's no knowing where the next one starts */
    uint64_t skip; /* what's left of a frame too big to take */
    uint64_t close_by; /* once a close has been sent, when to stop waiting for one back */
    int peer_code; /* what the other side said, with WS_ABNORMAL until it says anything */
    SlString *peer_reason;
} HttpSocket;

static void ws_free(HttpConn *c) {
    if (!c->ws) return;
    ws_reader_free(&c->ws->reader);
    sl_release(c->ws->peer_reason);
    free(c->ws);
    c->ws = NULL;
}

static bool nth_header(SlString *head, int64_t index, const char **name, size_t *name_len, const char **value, size_t *value_len);

/* A header of a request's head, by name, ignoring case. */
static bool ws_header(SlString *head, const char *name, const char **value, size_t *value_len) {
    const char *key;
    size_t key_len;
    for (int64_t i = 0; nth_header(head, i, &key, &key_len, value, value_len); i++) {
        if (name_is(key, key_len, name)) return true;
    }
    return false;
}

/* Whether any of the header's lines lists `word`, as a header can be sent as several, such as `Connection: keep-alive` and then `Connection: Upgrade`. */
static bool ws_header_has(SlString *head, const char *name, const char *word) {
    const char *key, *value;
    size_t key_len, len;
    for (int64_t i = 0; nth_header(head, i, &key, &key_len, &value, &len); i++) {
        if (name_is(key, key_len, name) && has_token(value, len, word)) return true;
    }
    return false;
}

/* Whether one of `lines`, one to a line, is `text`, ignoring case. */
static bool ws_listed(SlString *lines, const char *text, size_t len) {
    const char *at = lines->bytes, *end = at + lines->len;
    while (at < end) {
        const char *line_end = memchr(at, '\n', (size_t)(end - at));
        if (!line_end) line_end = end;
        if ((size_t)(line_end - at) == len && strncasecmp(at, text, len) == 0) return true;
        at = line_end + 1;
    }
    return false;
}

/* What's wrong with a request for a socket, as the status to refuse it with, or 0: 426 if it isn't asking for a version 13 WebSocket, 400 for an invalid key, and 403
 * for a page on a site other than this one or one of `origins` (one to a line). A page from anywhere can open a socket, and the browser sends its cookies along, so the origin is checked here. */
int64_t sl_ws_refusal(SlString *method, SlString *head, SlString *origins) {
    if (!(method->len == 3 && memcmp(method->bytes, "GET", 3) == 0) || !ws_header_has(head, "Upgrade", "websocket") || !ws_header_has(head, "Connection", "upgrade")) return 426;
    const char *value;
    size_t len;
    if (!ws_header(head, "Sec-WebSocket-Version", &value, &len) || len != 2 || memcmp(value, "13", 2) != 0) return 426;
    if (!ws_header(head, "Sec-WebSocket-Key", &value, &len) || !ws_key_ok(value, len)) return 400;
    const char *origin, *host = "";
    size_t origin_len, host_len = 0;
    if (!ws_header(head, "Origin", &origin, &origin_len)) return 0; /* not a browser */
    ws_header(head, "Host", &host, &host_len);
    for (int scheme = 0; scheme < 2; scheme++) {
        const char *prefix = scheme ? "https://" : "http://";
        const size_t n = strlen(prefix);
        if (origin_len == n + host_len && strncasecmp(origin, prefix, n) == 0 && strncasecmp(origin + n, host, host_len) == 0) return 0;
    }
    return ws_listed(origins, origin, origin_len) ? 0 : 403;
}

/* Whether a request that can change something came from a page on another site, as Go's `http.CrossOriginProtection` decides: 0 if not, 1 if `Sec-Fetch-Site`
 * says so, and 2 if there's no `Sec-Fetch-Site` and `Origin` isn't `Host`. GET, HEAD and OPTIONS change nothing, so they pass, and so does a request with neither
 * header, which no browser sends for another site. `Host` has no scheme, so `http://` to `https://` passes, as in Go: browsers since 2023 send `Sec-Fetch-Site`. */
/* The first header of that name, as `req.header` finds it, by its value's length, or -1. Kept apart, since it's used three times and every server has it. */
static __attribute__((noinline)) int64_t cross_site_header(SlString *head, const char *name, const char **value) {
    const size_t name_len = strlen(name);
    const char *at = head->bytes, *end = at + head->len;
    while (at < end) {
        const char *line_end = memchr(at, '\r', (size_t)(end - at));
        if (!line_end) break;
        if ((size_t)(line_end - at) > name_len && at[name_len] == ':' && strncasecmp(at, name, name_len) == 0) {
            const char *from = at + name_len + 1, *to = line_end;
            while (from < to && (*from == ' ' || *from == '\t')) from++;
            while (to > from && (to[-1] == ' ' || to[-1] == '\t')) to--;
            *value = from;
            return to - from;
        }
        at = line_end + 2;
    }
    return -1;
}

int64_t sl_http_cross_site(SlString *method, SlString *head) {
    const int64_t m = method->len;
    if ((m == 3 && memcmp(method->bytes, "GET", 3) == 0) || (m == 4 && memcmp(method->bytes, "HEAD", 4) == 0) || (m == 7 && memcmp(method->bytes, "OPTIONS", 7) == 0)) return 0;
    const char *site, *origin, *host = "";
    const int64_t site_len = cross_site_header(head, "sec-fetch-site", &site);
    if (site_len > 0) return (site_len == 11 && memcmp(site, "same-origin", 11) == 0) || (site_len == 4 && memcmp(site, "none", 4) == 0) ? 0 : 1;
    const int64_t origin_len = cross_site_header(head, "origin", &origin);
    if (origin_len <= 0) return 0;
    const int64_t host_len = cross_site_header(head, "host", &host);
    const char *after = origin;
    while (after + 3 <= origin + origin_len && memcmp(after, "://", 3) != 0) after++;
    after += 3;
    return host_len > 0 && origin + origin_len - after == host_len && strncasecmp(after, host, (size_t)host_len) == 0 ? 0 : 2;
}

/* The 403's problem for `sl_http_cross_site`'s answer, saying why, unless `shown`, what the app's `errors` gives, isn't the usual one. */
SlString *sl_http_cross_site_problem(int64_t why, SlString *shown) {
#define USUAL_403 "{\"type\":\"about:blank\",\"title\":\"Forbidden\",\"status\":403,\"code\":\"forbidden\""
    static const char USUAL[] = USUAL_403 "}";
    static const char FROM_HEADER[] = USUAL_403 ",\"detail\":\"a page on another site can't send this request, and `Sec-Fetch-Site` says it came from one\"}";
    static const char FROM_ORIGIN[] = USUAL_403 ",\"detail\":\"a page on another site can't send this request, and its `Origin` isn't this server's `Host`\"}";
#undef USUAL_403
    if ((size_t)shown->len != sizeof USUAL - 1 || memcmp(shown->bytes, USUAL, sizeof USUAL - 1) != 0) return sl_string_copy(shown->bytes, shown->len);
    return why == 1 ? sl_string_copy(FROM_HEADER, sizeof FROM_HEADER - 1) : sl_string_copy(FROM_ORIGIN, sizeof FROM_ORIGIN - 1);
}

/* The first subprotocol the client offered that's one of `protocols`, one to a line, or nothing. */
SlString *sl_ws_chosen(SlString *head, SlString *protocols) {
    const char *value;
    size_t len;
    if (protocols->len == 0 || !ws_header(head, "Sec-WebSocket-Protocol", &value, &len)) return &EMPTY;
    size_t i = 0;
    while (i < len) {
        while (i < len && (value[i] == ' ' || value[i] == '\t' || value[i] == ',')) i++;
        const size_t from = i;
        while (i < len && value[i] != ',') i++;
        size_t to = i;
        while (to > from && (value[to - 1] == ' ' || value[to - 1] == '\t')) to--;
        if (to > from && ws_listed(protocols, value + from, to - from)) return sl_string_copy(value + from, (int64_t)(to - from));
    }
    return &EMPTY;
}

/* What a socket's `101` says beyond what every one does: the answer to its key, and the subprotocol chosen, if any. */
SlString *sl_ws_lines(SlString *head, SlString *chosen) {
    const char *key;
    size_t key_len;
    char accept[29];
    ws_header(head, "Sec-WebSocket-Key", &key, &key_len);
    ws_accept(key, key_len, accept);
    char out[400];
    int n = snprintf(out, sizeof out, "Sec-WebSocket-Accept: %s\r\n", accept);
    if (chosen->len) n += snprintf(out + n, sizeof out - (size_t)n, "Sec-WebSocket-Protocol: %.*s\r\n", (int)(chosen->len < 300 ? chosen->len : 300), chosen->bytes);
    return sl_string_copy(out, n);
}

/* The connection this task is answering becomes a socket, with `lines` for its `101` beyond what every one says, which go out with `sl_ws_start`. 0, as for a stream, if this isn't
 * that connection's request. */
int64_t sl_ws_open(SlString *lines, int64_t serial) {
    HttpConn *c = answering(serial);
    if (!c || c->ws) return 0;
    HttpSocket *w = calloc(1, sizeof *w);
    if (!w) return 0;
    w->reader.from_client = true;
    w->reader.max_message = c->max_body;
    w->peer_code = WS_ABNORMAL;
    c->ws = w;
    static const char START[] = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n";
    const size_t n = sizeof START - 1 + (size_t)lines->len + 2;
    char *head = malloc(n);
    if (!head) {
        ws_free(c);
        return 0;
    }
    memcpy(head, START, sizeof START - 1);
    memcpy(head + sizeof START - 1, lines->bytes, (size_t)lines->len);
    memcpy(head + n - 2, "\r\n", 2);
    c->stream_head = sl_string_copy(head, (int64_t)n);
    free(head);
    /* What follows the request is the start of its frames: a client has to wait for the `101` before it sends any, but nothing says what's already here isn't one. */
    c->pos += c->consumed;
    c->consumed = 0;
    return (int64_t)(intptr_t)c;
}

/* `fill`, for a socket's reader. When TLS wants to write and someone is writing, that's theirs to wait for, and this looks again a moment later. With nobody
 * writing, this waits for room itself, as a writer would, holding `writing` meanwhile, as only one task can wait for that. */
static Filled ws_fill(HttpConn *c, uint64_t deadline) {
    if (!c->tls) return fill(c, deadline);
    for (;;) {
        if (c->must_wait) {
            const SlFdWait waited = sl_fd_wait(c->fd, false, deadline);
            if (waited == SL_FD_TIMEOUT) return FILL_TIMEOUT;
            if (waited == SL_FD_CANCELLED) return FILL_GONE;
            c->must_wait = false;
        }
        size_t got = 0;
        bool empty = false;
        switch (sl_http_tls_ops->read(c->tls, c->buf + c->len, c->cap - c->len, &got, &empty)) {
        case HTTP_TLS_OK:
            c->len += got;
            c->must_wait = empty;
            return FILL_DATA;
        case HTTP_TLS_WANT_READ:
            c->must_wait = true;
            break;
        case HTTP_TLS_WANT_WRITE:
            if (!c->writing) {
                uint64_t by = deadline ? deadline : sending_deadline(c);
                c->writing = true;
                const bool room = wait_to_send(c, true, &by);
                give_writing(c);
                if (!room) return FILL_GONE; /* a client that takes nothing for readTimeout can't be told anything more either */
                break;
            }
            if (deadline && sl_now_ns() >= deadline) return FILL_TIMEOUT;
            sl_sleep_ms(WS_POLL_MS);
            if (sl_unwinding) return FILL_GONE;
            break;
        case HTTP_TLS_EOF: return FILL_EOF;
        case HTTP_TLS_FAILED: return FILL_GONE;
        }
    }
}

/* `send_all`, for a socket's writers, which only wait to write: when TLS wants to read, that's the reader's, and this looks again a moment later. */
static bool ws_send_all(HttpConn *c, struct iovec *iov, int count, uint64_t deadline) {
    if (!c->tls) return send_all(c, iov, count, &deadline);
    for (int i = 0; i < count; i++) {
        /* A piece at a time, as `tls_send_all` hands OpenSSL one, so the deadline moves on between pieces, and while it waits as the client takes some. */
        for (size_t at = 0; at < iov[i].iov_len;) {
            const size_t piece = iov[i].iov_len - at < TLS_PIECE ? iov[i].iov_len - at : TLS_PIECE;
            const HttpTlsIo write = sl_http_tls_ops->write(c->tls, (const char *)iov[i].iov_base + at, piece);
            if (write == HTTP_TLS_OK) {
                at += piece;
                deadline = sending_deadline(c);
                continue;
            }
            if (write != HTTP_TLS_WANT_READ && write != HTTP_TLS_WANT_WRITE) return false;
            if (write == HTTP_TLS_WANT_WRITE) {
                if (!wait_to_send(c, true, &deadline)) return false;
            } else {
                note_taken(c, &deadline);
                if (sl_now_ns() >= deadline) return false;
                sl_sleep_ms(WS_POLL_MS);
                if (sl_unwinding) return false;
            }
        }
    }
    return true;
}

bool sl_ws_unsent(int64_t sock) { return ((HttpConn *)(intptr_t)sock)->stream_head != NULL; }
bool sl_ws_stopping(int64_t sock) { return bound[((HttpConn *)(intptr_t)sock)->id].ending_idle; }

/* Sends one frame, after the `101` if that hasn't gone yet, and nothing at all once a close has been sent. Whoever's writing goes first, and a client that doesn't read holds up only the tasks
 * writing to it, for as long as `readTimeout`. Failing to send ends the socket: the reader is woken, and sees it's over. */
static bool ws_write(HttpConn *c, int opcode, const char *payload, size_t len) {
    if (!take_writing(c)) return false;
    HttpSocket *w = c->ws;
    if (!w || w->close_sent || w->broken) {
        give_writing(c);
        return false;
    }
    SlString *const start = c->stream_head;
    c->stream_head = NULL;
    uint8_t head[14];
    struct iovec iov[3];
    int count = 0;
    if (start) iov[count++] = (struct iovec){(void *)start->bytes, (size_t)start->len};
    if (opcode >= 0) {
        iov[count++] = (struct iovec){head, ws_frame_head(head, opcode, len, NULL)};
        if (len) iov[count++] = (struct iovec){(void *)payload, len};
    }
    const bool sent = count == 0 || ws_send_all(c, iov, count, sl_deadline_ms(c->read_timeout_ms));
    if (start) {
        sl_release(start);
        /* Until now it was a request being answered. From here a stop ends it at once, as nobody's waiting on an answer. */
        stream_socket_options(c->fd);
        c->idle = true;
        if (bound[c->id].ending_idle) end_idle(c);
    }
    if (opcode == WS_CLOSE) {
        w->close_sent = true;
        w->close_by = sl_deadline_ms(WS_CLOSE_WAIT_MS);
    }
    give_writing(c);
    if (!sent) {
        w->broken = true;
        end_idle(c);
    }
    if (sent && ++c->burst < BURST) return sent;
    c->burst = 0;
    sl_yield();
    return sent;
}

/* Sends the `101` if it hasn't gone, which lets the reader start. False if it couldn't be sent. */
bool sl_ws_start(int64_t sock) {
    HttpConn *c = (HttpConn *)(intptr_t)sock;
    if (!c->stream_head) return c->ws && !c->ws->broken;
    return ws_write(c, -1, NULL, 0);
}

bool sl_ws_send(int64_t sock, int64_t opcode, SlString *payload) {
    HttpConn *c = (HttpConn *)(intptr_t)sock;
    if (c->stream_head && !ws_write(c, -1, NULL, 0)) return false;
    return ws_write(c, (int)opcode, payload->bytes, (size_t)payload->len);
}

static void ws_send_close(HttpConn *c, int code, const char *reason, size_t reason_len) {
    uint8_t payload[125];
    const size_t n = ws_close_payload(payload, code, reason, reason_len);
    ws_write(c, WS_CLOSE, (const char *)payload, n);
}

/* Says this side is closing, if it hasn't. The reader then waits a moment for the other side to say so too, and that's the end of it. */
void sl_ws_close(int64_t sock, int64_t code, SlString *reason) {
    HttpConn *c = (HttpConn *)(intptr_t)sock;
    if (!c->ws || c->ws->close_sent || c->stream_head) return;
    ws_send_close(c, (int)code, reason->bytes, (size_t)reason->len);
}

static int64_t ws_over(HttpConn *c) {
    HttpSocket *w = c->ws;
    /* A stop is the server going away, which the client should hear as that. */
    if (bound[c->id].ending_idle && !w->close_sent && !w->broken) ws_send_close(c, WS_GOING_AWAY, "", 0);
    w->over = true;
    return 0;
}

/* The other side broke a rule, so this closes with what it broke and keeps reading until it answers: closing straight away with what it sent still unread would reset the
 * connection, and the close could be lost with it. A frame that's too big is skipped, and after one that's broken there's no knowing where the next starts, so it's all dropped. */
static void ws_fail(HttpConn *c, int code, size_t used, size_t need) {
    HttpSocket *w = c->ws;
    ws_send_close(c, code, "", 0);
    w->reader.kind = 0;
    ws_drop_message(&w->reader);
    if (code == WS_TOO_BIG && used == 0) {
        w->skip = need;
    } else if (used == 0) {
        /* Its close can't be told from the rest, so this side's done, and it hears that the connection's over as soon as it's read the close. */
        w->garbled = true;
        /* This is the reader, and the handler's task may be writing a frame: it finishes that first, and one it starts later finds the close has gone. */
        const bool mine = take_writing(c);
        finish_sending(c);
        if (mine) give_writing(c);
    }
}

/* The next message's kind, WS_TEXT or WS_BINARY, with `sl_ws_message` holding it, or 0 once the socket is over: both sides have closed, or the other side went, or didn't answer a
 * close within a second. Along the way pings are answered and pongs dropped, and once this side has closed, messages are dropped too. Between frames it waits as long as it takes, as a
 * quiet socket is normal and the kernel's keepalive finds a client that's gone. Once a frame has started, it's on `readTimeout`, as a request is. */
int64_t sl_ws_read(int64_t sock) {
    HttpConn *c = (HttpConn *)(intptr_t)sock;
    HttpSocket *w = c->ws;
    if (!w || c->stream_head) return 0;
    for (;;) {
        if (w->over) return 0;
        if (w->broken) return ws_over(c);
        /* A client that never lets the socket run dry would otherwise keep this task, and every other on its thread, from ever parking: a frame of 256 MiB held a
         * ticker on the thread for 300 ms. So it gives way by the bytes it reads, as `fetch`'s reader does. */
        if (w->taken >= WS_GIVE_WAY) {
            w->taken = 0;
            sl_yield();
            if (sl_unwinding) {
                w->over = true;
                return 0;
            }
        }
        size_t have = c->len - c->pos, need = 0;
        if (w->garbled || w->skip) {
            const size_t drop = w->garbled || have < w->skip ? have : (size_t)w->skip;
            c->pos += drop;
            if (!w->garbled) w->skip -= drop;
            have -= drop;
        }
        if (!w->garbled && !w->skip) {
            size_t used = 0, control_len = 0;
            int kind = 0, code = 0;
            const uint8_t *control = NULL;
            const WsStep step = ws_read_frame(&w->reader, (uint8_t *)c->buf + c->pos, have, &used, &need, &kind, &code, &control, &control_len);
            switch (step) {
            case WS_MESSAGE:
                c->pos += used;
                if (w->close_sent) {
                    ws_drop_message(&w->reader);
                    continue;
                }
                return kind;
            case WS_GOT_PING:
                /* Sent from where it is in the buffer, which nothing else moves while this waits to send. */
                ws_write(c, WS_PONG, (const char *)control, control_len);
                c->pos += used;
                continue;
            case WS_GOT_PONG:
                c->pos += used;
                continue;
            case WS_GOT_CLOSE:
                w->peer_code = code;
                sl_release(w->peer_reason);
                w->peer_reason = sl_string_copy((const char *)control, (int64_t)control_len);
                c->pos += used;
                /* The answer says the same, as RFC 6455 has it, unless there's nothing to say, and then it's a close with no code. */
                if (!w->close_sent) {
                    uint8_t payload[2] = {(uint8_t)(code >> 8), (uint8_t)code};
                    ws_write(c, WS_CLOSE, (const char *)payload, code == WS_NO_STATUS ? 0 : 2);
                }
                w->over = true;
                return 0;
            case WS_FAILED:
                c->pos += used;
                ws_fail(c, code, used, need);
                continue;
            case WS_MORE:
                break;
            }
            c->pos += used;
            if (used) continue;
        }
        if (c->pos == c->len) {
            c->pos = c->len = 0;
            /* A message doesn't keep its buffer for the rest of the socket, which may be quiet for a long while between messages. Part way through one, it's no
             * more than what's left of a frame under WS_IN_PLACE needs, and letting it go each time the socket ran dry cost a third of the messages of 1 KB. */
            if (c->cap > INITIAL_BUFFER && !w->reader.kind) {
                char *smaller = realloc(c->buf, INITIAL_BUFFER);
                if (smaller) {
                    c->buf = smaller;
                    c->cap = INITIAL_BUFFER;
                }
            }
        }
        const bool started = c->len > c->pos || w->reader.kind;
        const uint64_t deadline = w->close_sent ? w->close_by : started ? sl_deadline_ms(c->read_timeout_ms) : 0;
        size_t room = 0;
        uint8_t *at = w->garbled || w->skip || c->len ? NULL : ws_rest_at(&w->reader, &room);
        Filled filled;
        if (at) {
            /* Read as if the message were the buffer, which only this task looks at while it waits. */
            char *const buf = c->buf;
            const size_t cap = c->cap;
            c->buf = (char *)at;
            c->cap = room;
            filled = ws_fill(c, deadline);
            const size_t got = c->len;
            c->buf = buf;
            c->cap = cap;
            c->len = 0;
            if (filled == FILL_DATA) {
                w->taken += got;
                size_t used = 0;
                int kind = 0, code = 0;
                const WsStep step = ws_read_rest(&w->reader, at, got, &used, &need, &kind, &code);
                if (step == WS_MESSAGE && !w->close_sent) return kind;
                if (step == WS_MESSAGE) ws_drop_message(&w->reader);
                if (step == WS_FAILED) ws_fail(c, code, used, 0);
                continue;
            }
        } else {
            if (!reserve(c, (w->garbled || w->skip ? 0 : need) + 2048)) {
                ws_fail(c, WS_TOO_BIG, 0, 0);
                w->garbled = true;
                c->pos = c->len = 0;
                continue;
            }
            const size_t had = c->len;
            filled = ws_fill(c, deadline);
            if (filled == FILL_DATA) {
                w->taken += c->len - had;
                continue;
            }
        }
        /* A frame that's taking too long is a client that's broken a rule, and there's a second more for it to answer that. */
        if (filled == FILL_TIMEOUT && !w->close_sent) {
            ws_fail(c, WS_POLICY, 0, 0);
            continue;
        }
        return ws_over(c);
    }
}

/* The message `sl_ws_read` announced, once, as bytes. A text message has already been checked to be UTF-8. */
SlString *sl_ws_message(int64_t sock) {
    return ws_take_message(&((HttpConn *)(intptr_t)sock)->ws->reader);
}

SlString *sl_ws_text(int64_t sock) { return sl_ws_message(sock); }

int64_t sl_ws_peer_code(int64_t sock) { return ((HttpConn *)(intptr_t)sock)->ws->peer_code; }

SlString *sl_ws_peer_reason(int64_t sock) {
    HttpSocket *w = ((HttpConn *)(intptr_t)sock)->ws;
    if (!w->peer_reason) return &EMPTY;
    sl_retain(w->peer_reason);
    return w->peer_reason;
}

/* As `sl_http_stream_end`: a socket that never opened leaves the connection to answer the request, as the last on it, and one that did ends the connection. */
void sl_ws_end(int64_t sock) {
    HttpConn *c = (HttpConn *)(intptr_t)sock;
    if (c->stream_head) {
        sl_release(c->stream_head);
        c->stream_head = NULL;
        c->idle = false;
        c->head.keep_alive = false;
        ws_free(c);
        return;
    }
    ws_free(c);
    finish_sending(c); /* the handler's task and the reader have ended by now */
}

/*
 * `multipart/form-data`, as RFC 7578 has it: what a browser sends for a form with a file in it. A reader goes through a body a part at a time, and holds no more of it than
 * a window, so a part can be any size. The body is either all here already, as any body within `maxBody` is, or still on its connection, where `sl_http_next` left it
 * for a route that takes large ones. `Multipart` in http.slop has the rest. A server that reads none has none of this.
 */
#define MP_WINDOW 65536
/* How many times a reader can take what's already arrived before other tasks get a turn. */
#define MP_BURST 16

enum { MP_CONTENT, MP_HEAD, MP_EPILOGUE, MP_DONE };
/* Why a reader stopped, as `UploadError` in http.slop has them, and which limit it was. */
enum { MP_TOO_LARGE = 1, MP_MALFORMED, MP_NOT_MULTIPART, MP_CUT_SHORT, MP_TIMED_OUT, MP_NOT_SAVED };
enum { MP_LIMIT_TOTAL, MP_LIMIT_PARTS, MP_LIMIT_PART_HEAD, MP_LIMIT_FIELD, MP_LIMIT_FILE };

/* A route that reads a body over `max_body` for itself, and the ones an app had before it. They're made as an app is put together and never freed, as nothing
 * says when the last app that names one has gone. */
typedef struct LargeRoute {
    struct LargeRoute *before, *made_before;
    size_t method_len, pattern_len;
    char text[]; /* the method, then the pattern */
} LargeRoute;
static _Atomic(LargeRoute *) large_routes; /* every one made, so that they count as still in use */
static atomic_ullong large_ids;

/* Whether this request's body, which is over `max_body` or chunked, is one its route reads for itself, and if so it's left where it is: none of it is read until
 * `sl_http_mp_open` takes it, which is where the route's own limit on it is. Until then the request looks like one with no body, and it's the last on this
 * connection unless all of it gets read. A chunked one has been decoded no further than its head, and `sl_http_next` has set it up for that. */
static bool take_large(HttpConn *c, int64_t routes) {
    const char *request = c->buf + c->pos;
    bool found = false;
    for (const LargeRoute *r = (const LargeRoute *)(intptr_t)routes; r && !found; r = r->before) {
        /* The path as it is in the request, where a route goes by the copy `sl_http_path` makes, which differs only for one that isn't UTF-8. */
        SlString pattern = {.len = (int64_t)r->pattern_len, .bytes = r->text + r->method_len};
        SlString path = {.len = (int64_t)c->head.path_len, .bytes = request + c->head.path_at};
        found = r->method_len == c->head.method_len && memcmp(r->text, request, r->method_len) == 0 && sl_http_match(&pattern, &path);
    }
    if (!found) return false;
    c->large = c->head.chunked ? INT64_MAX : c->head.content_length;
    c->large_id = atomic_fetch_add(&large_ids, 1) + 1;
    c->large_taken = false;
    c->large_keep_alive = c->head.keep_alive;
    c->head.keep_alive = false;
    c->head.content_length = 0;
    c->consumed = c->head_len;
    return true;
}

/* `before`, which is 0 or what this gave earlier, and one more route after those. */
int64_t sl_http_large_route(int64_t before, SlString *method, SlString *pattern) {
    LargeRoute *r = malloc(sizeof *r + (size_t)method->len + (size_t)pattern->len);
    if (!r) abort();
    r->before = (LargeRoute *)(intptr_t)before;
    r->method_len = (size_t)method->len;
    r->pattern_len = (size_t)pattern->len;
    memcpy(r->text, method->bytes, r->method_len);
    memcpy(r->text + r->method_len, pattern->bytes, r->pattern_len);
    r->made_before = atomic_load(&large_routes);
    while (!atomic_compare_exchange_weak(&large_routes, &r->made_before, r)) {}
    sl_http_large_taker = take_large;
    return (int64_t)(intptr_t)r;
}

/* Whether a route with exactly this method and pattern is among `routes`. */
bool sl_http_large_has(int64_t routes, SlString *method, SlString *pattern) {
    for (const LargeRoute *r = (const LargeRoute *)(intptr_t)routes; r; r = r->before) {
        if (r->method_len == (size_t)method->len && r->pattern_len == (size_t)pattern->len && memcmp(r->text, method->bytes, r->method_len) == 0 &&
            memcmp(r->text + r->method_len, pattern->bytes, r->pattern_len) == 0) {
            return true;
        }
    }
    return false;
}

/* What it says, each as an array of its own: a string literal stays in a program whether or not anything that uses it does, and an array doesn't. */
static const char MP_OVER[] = "the request it came with is over";
static const char MP_HELD_BACK[] = "the server holds as much of requests' bodies as it can for now";
static const char MP_NO_MEMORY[] = "there's no memory to read it into";
static const char MP_CANCELLED[] = "the request was cancelled";
static const char MP_CLIENT_WENT[] = "the client went away before it had sent all of it";
static const char MP_MANY_SPACES[] = "a boundary's line has more than 64 spaces after it";
static const char MP_AFTER_BOUNDARY[] = "a boundary's line has something after the boundary";
static const char MP_NO_BOUNDARY[] = "the body has no boundary in it";
static const char MP_NOT_CLOSED[] = "the body ends before its closing boundary";
static const char MP_NO_HEADER_NAME[] = "a part has a header line with no name";
static const char MP_CONTROL[] = "a part has a header with a control character in it";
static const char MP_TWO_DISPOSITIONS[] = "a part has two `Content-Disposition` headers";
static const char MP_NOT_FORM_DATA[] = "a part's `Content-Disposition` isn't `form-data`";
static const char MP_UNREADABLE[] = "a part's `Content-Disposition` can't be read";
static const char MP_TWO_NAMES[] = "a part's `Content-Disposition` has two names";
static const char MP_TWO_FILE_NAMES[] = "a part's `Content-Disposition` has two file names";
static const char MP_NO_NAME[] = "a part has no `Content-Disposition` with a `name`";
static const char MP_BAD_BOUNDARY[] = "its `Content-Type` has no `boundary` of 1 to 70 characters";
static const char MP_TAKEN[] = "this request's body is already being read";
static const char MP_IN_HEADERS[] = "the body ends inside a part's headers";
static const char MP_BAD_DIR[] = "the directory for uploads has a path that's too long, has a NUL in it, or isn't UTF-8";
static const char MP_NO_DIR[] = "can't make a directory for uploads";
static const char MP_NO_FILE[] = "can't make a file for an upload";
static const char MP_NO_WRITE[] = "can't write an upload";
static const char MP_DISPOSITION[] = "content-disposition";
static const char MP_FORM_DATA[] = "form-data";
static const char MP_NAME[] = "name";
static const char MP_FILENAME[] = "filename";
static const char MP_TYPE[] = "content-type";
static const char MP_MULTIPART[] = "multipart/form-data";
static const char MP_BOUNDARY[] = "boundary";
static const char MP_CONTENT_TYPE[] = "Content-Type";
static const char MP_CHARSET[] = "_charset_";
static const char MP_TMPDIR[] = "TMPDIR";
static const char MP_TMP[] = "/tmp";
static const char MP_DIR_NAME[] = "%s/sloppy-upload-XXXXXX";
static const char MP_FILE_NAME[] = "%s/%lld";
static const char MP_BECAUSE[] = "%s: %s";
static const char MP_LINE_END[] = "\r\n";
static const char MP_BLANK_LINE[] = "\r\n\r\n";
static const char MP_DASHES[] = "\r\n--";

struct HttpMultipart {
    HttpConn *c; /* whose body is being read as it arrives, or NULL when it's all in `body` */
    SlString *body;
    size_t at; /* how far into `body` */
    char *delim; /* a line break, two dashes and the boundary: what ends a part */
    size_t delim_len;
    int state;
    bool start; /* nothing's been taken yet, so a boundary needs no line break before it */
    int64_t parts, max_parts, max_part_head;
    int64_t part_read; /* how much of this part has been given out */
    uint64_t deadline;
    uint64_t id; /* the connection's `large_id` when this took its body */
    int64_t max_total; /* for a chunked body, which is counted as it's decoded */
    bool asked; /* a client that's waiting to be asked for its body has been */
    uint32_t fills;
    SlString *name, *filename, *type; /* this part's */
    int failed, limit;
    int64_t most;
    const char *why;
    char why_text[160];
    SlString *dir; /* where its files go, or empty for the system's */
    char *own_dir; /* the directory it made there for them, which is nobody else's */
    int64_t saved, saved_size;
    /* A body read as it is, for `Incoming`, from any task of its handler's: http.slop ends it when the handler returns. How long a piece may take, or 0 for `readTimeout`. */
    bool raw;
    int64_t wait_ms;
    bool paced, paced_long; /* for gRPC: what `sl_http_in_pace` has been told of a request that doesn't stream */
    /* For gRPC, which `sl_http_in_pace` says this is: what's been given out of a body still on its connection and is held; the size of the message it's
     * in, with its prefix, once that's known; what's counted in its server's `maxBodiesHeld` for them, as `counted` says, and of that, what's counted
     * ahead of what's arrived, in its HTTP/2 connection's count too; the server's number and the connection, which for HTTP/2 is its stream's; and whether
     * it was refused for that. */
    bool counts, held_back, kept_h2;
    int64_t given, whole, kept, ahead, kept_id;
    HttpConn *kept_c;
};

static int mp_fail(HttpMultipart *m, int kind, int limit, int64_t most, const char *why) {
    if (!m->failed) {
        m->failed = kind;
        m->limit = limit;
        m->most = most;
        m->why = why;
    }
    return -1;
}

/* Whether it can still be read from. A reader kept past its request has no connection to read. */
static bool mp_alive(HttpMultipart *m) {
    if (m->failed) return false;
    if (m->c && ((!m->raw && sl_task_answering(sl_current_task()) != m->c) || m->c->large_id != m->id)) {
        m->c = NULL;
        mp_fail(m, MP_CUT_SHORT, 0, 0, MP_OVER);
        return false;
    }
    return true;
}

/* What's here of the body and not yet taken. */
static const char *mp_data(HttpMultipart *m, size_t *len) {
    HttpConn *c = m->c;
    if (!c) {
        *len = (size_t)m->body->len - m->at;
        return m->body->bytes + m->at;
    }
    /* What's after it is the next request, or for a chunked one, the start of a line still to be decoded. */
    size_t have = c->head.chunked ? c->body_end - c->consumed : c->len - c->pos - c->consumed;
    if ((int64_t)have > c->large) have = (size_t)c->large;
    *len = have;
    return c->buf + c->pos + c->consumed;
}

static const char MP_BAD_CHUNKS[] = "its chunks aren't as RFC 9112 says, or their framing is too long";

/* Decodes what's arrived of a chunked body: 1, or -1 having said why not. */
static int mp_dechunk(HttpMultipart *m) {
    const int got = conn_dechunk(m->c, (uint64_t)m->max_total);
    if (got == 413) return mp_fail(m, MP_TOO_LARGE, MP_LIMIT_TOTAL, m->max_total, NULL);
    if (got > 1) return mp_fail(m, MP_MALFORMED, 0, 0, MP_BAD_CHUNKS);
    return 1;
}

static void mp_used(HttpMultipart *m, size_t n) {
    m->start = false;
    if (!m->c) {
        m->at += n;
        return;
    }
    m->c->consumed += n;
    m->c->large -= (int64_t)n;
}

/* Reads more of the body in after what's here: 1, or 0 if there's no more of it, or -1 having said why not. What `mp_data` gave is no longer where it was. */
static int mp_more(HttpMultipart *m) {
    HttpConn *c = m->c;
    if (!c) return 0;
    const size_t have = c->len - c->pos - c->consumed;
    if (c->head.chunked ? c->chunks.state == CHUNK_DONE : (int64_t)have >= c->large) return 0;
    /* Whatever's in it and however fast it comes: a body that always has more waiting never has to wait, and waiting is the only other place its time is looked at. */
    if (sl_now_ns() >= m->deadline) return mp_fail(m, MP_TIMED_OUT, 0, 0, NULL);
    /* Not before this, so a handler that turns a request away without reading it does so before a client that asked first has sent anything. */
    if (!m->asked) {
        m->asked = true;
        if (!say_continue(c)) return mp_fail(m, MP_CUT_SHORT, 0, 0, MP_CLIENT_WENT);
    }
    /* What's been taken goes, and the head stays, as it's how this connection knows which request it's answering. */
    if (c->consumed > c->head_len) {
        memmove(c->buf + c->pos + c->head_len, c->buf + c->pos + c->consumed, have);
        if (c->head.chunked) c->body_end -= c->consumed - c->head_len; /* which it's at least, as nothing past it is given out */
        c->len = c->pos + c->head_len + have;
        c->consumed = c->head_len;
    }
    if (!reserve(c, c->head_len + (have + 4096 > MP_WINDOW ? have + 4096 : MP_WINDOW))) return mp_fail(m, MP_NOT_SAVED, 0, 0, MP_NO_MEMORY);
    if (++m->fills % MP_BURST == 0) {
        sl_yield();
        if (sl_unwinding) return mp_fail(m, MP_CUT_SHORT, 0, 0, MP_CANCELLED);
    }
    /* Each piece has as long as a whole request does, and all of it has the reader's own limit. */
    uint64_t deadline = sl_deadline_ms(m->wait_ms ? m->wait_ms : c->read_timeout_ms);
    if (m->deadline < deadline) deadline = m->deadline;
    switch (c->h2s ? sl_http_h2_ops->fill(c, deadline, m->max_total) : fill(c, deadline)) {
    case FILL_DATA:
        /* What's waiting to be read counts against the budget, and never turns this away, as it's never more than the window. */
        (void)hold(c, (int64_t)(c->len - c->pos - c->head_len));
        return c->head.chunked ? mp_dechunk(m) : 1;
    case FILL_TIMEOUT: return mp_fail(m, MP_TIMED_OUT, 0, 0, NULL);
    case FILL_TOO_LARGE: return mp_fail(m, MP_TOO_LARGE, MP_LIMIT_TOTAL, m->max_total, NULL);
    default: return mp_fail(m, MP_CUT_SHORT, 0, 0, MP_CLIENT_WENT);
    }
}

static const char *mp_find(const char *d, size_t len, const char *what, size_t n) {
    const char *at = d, *end = d + len;
    while ((size_t)(end - at) >= n && (at = memchr(at, what[0], (size_t)(end - at) - n + 1))) {
        if (memcmp(at, what, n) == 0) return at;
        at++;
    }
    return NULL;
}

enum { MP_UNKNOWN, MP_IS_NEXT, MP_IS_LAST, MP_IS_CONTENT };

/* What follows a boundary, `p` into `d`, says what it is: the end of a part with another after it or with none, and then `*through` is how far its line goes, a
 * line of a part's content that only starts like one, something that can't be told yet, or -1. */
static int mp_delimiter(HttpMultipart *m, const char *d, size_t have, size_t p, size_t *through) {
    if (have < p + 2) return MP_UNKNOWN;
    if (d[p] == '-' && d[p + 1] == '-') {
        *through = p + 2;
        return MP_IS_LAST;
    }
    size_t q = p;
    while (q < have && (d[q] == ' ' || d[q] == '\t')) q++;
    if (q - p > 64) return mp_fail(m, MP_MALFORMED, 0, 0, MP_MANY_SPACES);
    if (q + 2 > have) return MP_UNKNOWN;
    if (d[q] == '\r' && d[q + 1] == '\n') {
        *through = q + 2;
        return MP_IS_NEXT;
    }
    if (q == p && d[p] != '\r' && d[p] != '-') return MP_IS_CONTENT;
    return mp_fail(m, MP_MALFORMED, 0, 0, MP_AFTER_BOUNDARY);
}

/* The next run of this part's content, at most `most` bytes: 1 with it, which is good until the reader is next used, 0 at the part's end, or -1. Before the first part,
 * the content is what RFC 2046 calls the preamble, which nobody reads. A run is as much as is here, whatever's in it: lines that only start like a boundary go out
 * with what's around them, or content made of nothing else would go a few bytes at a time. */
static int mp_piece(HttpMultipart *m, const char **at, size_t *len, size_t most) {
    const size_t n = m->delim_len;
    for (;;) {
        size_t have, through = 0;
        const char *d = mp_data(m, &have);
        int kind = MP_IS_CONTENT;
        if (m->start) {
            const size_t compared = have < n - 2 ? have : n - 2;
            if (memcmp(d, m->delim + 2, compared) != 0) {
                m->start = false;
            } else if (compared < n - 2) {
                kind = MP_UNKNOWN;
            } else {
                kind = mp_delimiter(m, d, have, n - 2, &through);
                if (kind == MP_IS_CONTENT) m->start = false;
            }
        }
        if (kind == MP_IS_CONTENT) {
            /* Only as far as a boundary that starts within `most` reaches: a part that's all here would otherwise be searched to its end for each run given out. */
            const size_t looked = most > 0 && most < have && have - most >= n ? most + (n - 1) : have;
            size_t safe, from = 0;
            for (;;) {
                const char *hit = mp_find(d + from, looked - from, m->delim, n);
                if (!hit) {
                    /* The last of it could be the start of a boundary, but not what's been looked at and found to be content. */
                    const size_t sure = looked >= n ? looked - (n - 1) : 0;
                    safe = from > sure ? from : sure;
                    break;
                }
                safe = (size_t)(hit - d);
                kind = mp_delimiter(m, d + safe, have - safe, n, &through);
                if (kind != MP_IS_CONTENT) break;
                from = safe + 2;
            }
            if (kind >= 0 && safe > 0) {
                *at = d;
                *len = safe < most ? safe : most;
                mp_used(m, *len);
                return 1;
            }
        }
        if (kind < 0) return -1;
        if (kind == MP_IS_NEXT || kind == MP_IS_LAST) {
            mp_used(m, through);
            m->state = kind == MP_IS_LAST ? MP_EPILOGUE : MP_HEAD;
            return 0;
        }
        const int more = mp_more(m);
        if (more < 0) return -1;
        if (more == 0) return mp_fail(m, MP_MALFORMED, 0, 0, m->parts == 0 ? MP_NO_BOUNDARY : MP_NOT_CLOSED);
    }
}

/* One `; name=value` after `*at` in a header's value: 1 with it, 0 at the end, -1 if it isn't one. A quoted value's `\"` and `\\` are undone, and nothing else: a browser
 * writes a `"` as `%22`, which is left as it came, since a `%22` that was typed looks the same. `out` has room for the whole value. */
static int mp_param(const char *v, size_t len, size_t *at, const char **key, size_t *key_len, char *out, size_t *out_len) {
    size_t i = *at;
    while (i < len && (v[i] == ' ' || v[i] == '\t')) i++;
    if (i == len) return 0;
    if (v[i++] != ';') return -1;
    while (i < len && (v[i] == ' ' || v[i] == '\t')) i++;
    if (i == len) return 0; /* a `;` with nothing after it, which some clients send */
    const size_t from = i;
    while (i < len && v[i] != '=' && v[i] != ';' && v[i] != ' ' && v[i] != '\t') i++;
    if (i == from || i == len || v[i] != '=') return -1;
    *key = v + from;
    *key_len = i - from;
    i++;
    size_t n = 0;
    if (i < len && v[i] == '"') {
        i++;
        for (;;) {
            if (i == len) return -1;
            if (v[i] == '"') break;
            if (v[i] == '\\' && i + 1 < len && (v[i + 1] == '"' || v[i + 1] == '\\')) i++;
            out[n++] = v[i++];
        }
        i++;
    } else {
        while (i < len && v[i] != ';' && v[i] != ' ' && v[i] != '\t') out[n++] = v[i++];
    }
    *out_len = n;
    *at = i;
    return 1;
}

/* A client's name for a file, made harmless to show and to compare: what's after its last `/` or `\`, as some send a whole path, without control characters, the ones
 * that change which way text reads or take no room among them, and without the dots and spaces it ends in, so it's never `.` or `..`. It's still the client's choice of
 * name, and can be empty. */
static SlString *mp_filename(const char *raw, size_t len) {
    size_t from = 0;
    for (size_t i = 0; i < len; i++) {
        if (raw[i] == '/' || raw[i] == '\\') from = i + 1;
    }
    SlString *valid = sl_string_copy_valid(raw + from, (int64_t)(len - from));
    const unsigned char *s = (const unsigned char *)valid->bytes;
    const size_t have = (size_t)valid->len;
    char *out = malloc(have + 1);
    if (!out) abort();
    size_t n = 0;
    /* It's UTF-8 by now, so a character's later bytes are there to look at. */
    for (size_t i = 0; i < have;) {
        size_t skip = 0;
        if (s[i] < 0x20 || s[i] == 0x7f) {
            skip = 1;
        } else if ((s[i] == 0xC2 && s[i + 1] >= 0x80 && s[i + 1] <= 0x9F) || (s[i] == 0xD8 && s[i + 1] == 0x9C)) {
            skip = 2; /* U+0080 to U+009F, and U+061C */
        } else if (s[i] == 0xE2 && s[i + 1] == 0x80 && ((s[i + 2] >= 0x8B && s[i + 2] <= 0x8F) || (s[i + 2] >= 0xA8 && s[i + 2] <= 0xAE))) {
            skip = 3; /* U+200B to U+200F, and U+2028 to U+202E */
        } else if ((s[i] == 0xE2 && s[i + 1] == 0x81 && s[i + 2] >= 0xA6 && s[i + 2] <= 0xA9) || (s[i] == 0xEF && s[i + 1] == 0xBB && s[i + 2] == 0xBF)) {
            skip = 3; /* U+2066 to U+2069, and U+FEFF */
        }
        if (skip) {
            i += skip;
        } else {
            out[n++] = (char)s[i++];
        }
    }
    while (n > 0 && (out[n - 1] == '.' || out[n - 1] == ' ')) n--;
    out[n] = 0;
    sl_release(valid);
    return sl_string_take(out, (int64_t)n);
}

static void mp_forget_part(HttpMultipart *m) {
    sl_release(m->name);
    sl_release(m->filename);
    sl_release(m->type);
    m->name = m->filename = m->type = NULL;
}

/* A part's header lines, each with its CRLF. Only `Content-Disposition` and `Content-Type` say anything here: RFC 7578 has no use for the rest, and says to pass over `filename*`. */
static int mp_parse_head(HttpMultipart *m, const char *h, size_t len) {
    mp_forget_part(m);
    char *scratch = malloc(len + 1);
    if (!scratch) abort();
    const char *wrong = NULL;
    bool disposed = false;
    size_t at = 0;
    while (at < len && !wrong) {
        const char *line = h + at;
        const size_t line_len = (size_t)(mp_find(line, len - at, MP_LINE_END, 2) - line);
        at += line_len + 2;
        const char *colon = memchr(line, ':', line_len);
        if (!colon || colon == line) {
            wrong = MP_NO_HEADER_NAME;
            break;
        }
        const char *v = colon + 1, *end = line + line_len;
        while (v < end && (*v == ' ' || *v == '\t')) v++;
        while (end > v && (end[-1] == ' ' || end[-1] == '\t')) end--;
        const size_t v_len = (size_t)(end - v);
        for (size_t i = 0; i < v_len; i++) {
            const unsigned char ch = (unsigned char)v[i];
            if ((ch < 0x20 && ch != '\t') || ch == 0x7f) wrong = MP_CONTROL;
        }
        if (wrong) break;
        const size_t name_len = (size_t)(colon - line);
        if (name_is(line, name_len, MP_DISPOSITION)) {
            if (disposed) {
                wrong = MP_TWO_DISPOSITIONS;
                break;
            }
            disposed = true;
            size_t i = 0;
            while (i < v_len && v[i] != ';' && v[i] != ' ' && v[i] != '\t') i++;
            if (!name_is(v, i, MP_FORM_DATA)) {
                wrong = MP_NOT_FORM_DATA;
                break;
            }
            for (;;) {
                const char *key;
                size_t key_len, n;
                const int found = mp_param(v, v_len, &i, &key, &key_len, scratch, &n);
                if (found == 0) break;
                if (found < 0) {
                    wrong = MP_UNREADABLE;
                    break;
                }
                /* Two of either could be read two ways, so neither is. */
                if (name_is(key, key_len, MP_NAME)) {
                    if (m->name) wrong = MP_TWO_NAMES;
                    else m->name = sl_string_copy_valid(scratch, (int64_t)n);
                } else if (name_is(key, key_len, MP_FILENAME)) {
                    if (m->filename) wrong = MP_TWO_FILE_NAMES;
                    else m->filename = mp_filename(scratch, n);
                }
                if (wrong) break;
            }
        } else if (name_is(line, name_len, MP_TYPE) && !m->type) {
            m->type = sl_string_copy_valid(v, (int64_t)v_len);
        }
    }
    free(scratch);
    if (!wrong && !m->name) wrong = MP_NO_NAME;
    return wrong ? mp_fail(m, MP_MALFORMED, 0, 0, wrong) : 0;
}

/* The boundary a `Content-Type` gives, into `out`, which has room for 70 and a NUL: its length, 0 if it has none that RFC 2046 allows, or -1 if it isn't `multipart/form-data`. */
static int mp_boundary(const char *v, size_t len, char *out) {
    size_t i = 0;
    while (i < len && v[i] != ';' && v[i] != ' ' && v[i] != '\t') i++;
    if (!name_is(v, i, MP_MULTIPART)) return -1;
    char *scratch = malloc(len + 1);
    if (!scratch) abort();
    int found, size = 0;
    const char *key;
    size_t key_len, n;
    while ((found = mp_param(v, len, &i, &key, &key_len, scratch, &n)) == 1) {
        if (!name_is(key, key_len, MP_BOUNDARY)) continue;
        if (size != 0 || n == 0 || n > 70) {
            size = 0;
            break;
        }
        for (size_t at = 0; at < n; at++) {
            const unsigned char ch = (unsigned char)scratch[at];
            if (ch <= 0x20 || ch >= 0x7f) n = 0; /* RFC 2046 allows a space inside one, which no client sends, and which a line's trailing spaces couldn't be told from */
        }
        if (n == 0) break;
        memcpy(out, scratch, n);
        size = (int)n;
    }
    free(scratch);
    return found < 0 ? 0 : size;
}

HttpMultipart *sl_http_mp_open(int64_t serial, SlString *head, SlString *body, int64_t max_total, int64_t max_parts, int64_t max_part_head, int64_t timeout_ms, SlString *dir) {
    HttpMultipart *m = calloc(1, sizeof *m);
    if (!m) abort();
    m->state = MP_CONTENT;
    m->start = true;
    m->max_parts = max_parts;
    m->max_part_head = max_part_head;
    sl_retain(dir);
    m->dir = dir;
    const char *type;
    size_t type_len;
    char boundary[71];
    const int size = ws_header(head, MP_CONTENT_TYPE, &type, &type_len) ? mp_boundary(type, type_len, boundary) : -1;
    if (size < 0) {
        mp_fail(m, MP_NOT_MULTIPART, 0, 0, NULL);
        return m;
    }
    if (size == 0) {
        mp_fail(m, MP_MALFORMED, 0, 0, MP_BAD_BOUNDARY);
        return m;
    }
    m->delim_len = (size_t)size + 4;
    m->delim = malloc(m->delim_len);
    if (!m->delim) abort();
    memcpy(m->delim, MP_DASHES, 4);
    memcpy(m->delim + 4, boundary, (size_t)size);
    HttpConn *c = answering(serial);
    if (c && c->large > 0) {
        if (c->large_taken) {
            mp_fail(m, MP_NOT_SAVED, 0, 0, MP_TAKEN);
        } else if (!c->head.chunked && c->large != INT64_MAX && c->large > max_total) { /* INT64_MAX: an HTTP/2 body of no stated length */
            mp_fail(m, MP_TOO_LARGE, MP_LIMIT_TOTAL, max_total, NULL);
        } else {
            c->large_taken = true;
            m->c = c;
            m->id = c->large_id;
            m->deadline = sl_deadline_ms(timeout_ms);
            m->max_total = max_total;
            if (c->head.chunked) mp_dechunk(m); /* what arrived with the head, which `sl_http_next` didn't look at */
        }
    } else if (body->len > max_total) { /* all here, as it was within maxBody */
        mp_fail(m, MP_TOO_LARGE, MP_LIMIT_TOTAL, max_total, NULL);
    } else {
        sl_retain(body);
        m->body = body;
    }
    return m;
}

/* Moves to the next part, past whatever's unread of this one: 1 with it, 0 if there are no more, or -1. After the last, the rest of the body is what RFC 2046 calls the
 * epilogue, which is read and dropped, so the connection is at its next request. A `_charset_` field is passed over, since text here is UTF-8 whatever it says. */
int64_t sl_http_mp_next(HttpMultipart *m) {
    for (;;) {
        if (!mp_alive(m)) return -1;
        if (m->state == MP_DONE) return 0;
        const char *d;
        size_t have;
        while (m->state == MP_CONTENT) {
            if (mp_piece(m, &d, &have, SIZE_MAX) < 0) return -1;
        }
        if (m->state == MP_EPILOGUE) {
            for (;;) {
                (void)mp_data(m, &have);
                mp_used(m, have);
                const int more = mp_more(m);
                if (more < 0) return -1;
                if (more == 0) break;
            }
            mp_forget_part(m);
            m->state = MP_DONE;
            if (m->c) m->c->head.keep_alive = m->c->large_keep_alive;
            return 0;
        }
        if (++m->parts > m->max_parts) return mp_fail(m, MP_TOO_LARGE, MP_LIMIT_PARTS, m->max_parts, NULL);
        for (;;) {
            d = mp_data(m, &have);
            /* The blank line that ends them, which is the first thing there for a part with none. */
            const bool none = have >= 2 && d[0] == '\r' && d[1] == '\n';
            const char *blank = none ? d : mp_find(d, have, MP_BLANK_LINE, 4);
            if (blank) {
                const size_t lines = none ? 0 : (size_t)(blank + 2 - d);
                if ((int64_t)lines + 2 > m->max_part_head) return mp_fail(m, MP_TOO_LARGE, MP_LIMIT_PART_HEAD, m->max_part_head, NULL);
                if (mp_parse_head(m, d, lines) < 0) return -1;
                mp_used(m, lines + 2);
                break;
            }
            if ((int64_t)have >= m->max_part_head) return mp_fail(m, MP_TOO_LARGE, MP_LIMIT_PART_HEAD, m->max_part_head, NULL);
            const int more = mp_more(m);
            if (more < 0) return -1;
            if (more == 0) return mp_fail(m, MP_MALFORMED, 0, 0, MP_IN_HEADERS);
        }
        m->state = MP_CONTENT;
        m->part_read = 0;
        if (!m->filename && m->name->len == 9 && memcmp(m->name->bytes, MP_CHARSET, 9) == 0) continue;
        return 1;
    }
}

static bool mp_in_part(HttpMultipart *m) { return mp_alive(m) && m->state == MP_CONTENT && m->parts > 0; }

SlString *sl_http_mp_name(HttpMultipart *m) {
    if (!m->name) return &EMPTY;
    sl_retain(m->name);
    return m->name;
}

SlString *sl_http_mp_filename(HttpMultipart *m) {
    if (m->filename) sl_retain(m->filename);
    return m->filename;
}

SlString *sl_http_mp_type(HttpMultipart *m) {
    if (m->type) sl_retain(m->type);
    return m->type;
}

/* The next piece of this part, of at most `most` bytes, or nothing at its end or once the reader has failed. All of a part's pieces together can be `limit` long,
 * which is the limit `which` says. */
SlString *sl_http_mp_read(HttpMultipart *m, int64_t most, int64_t which, int64_t limit) {
    const char *d;
    size_t len;
    if (!mp_in_part(m) || mp_piece(m, &d, &len, (size_t)most) <= 0) return &EMPTY;
    m->part_read += (int64_t)len;
    if (m->part_read > limit) {
        mp_fail(m, MP_TOO_LARGE, (int)which, limit, NULL);
        return &EMPTY;
    }
    return sl_string_copy(d, (int64_t)len);
}

typedef struct MpWrite {
    int fd;
    const char *from;
    size_t len;
    int error;
} MpWrite;

static void mp_write(void *arg) {
    MpWrite *w = arg;
    while (w->len > 0) {
        const ssize_t wrote = write(w->fd, w->from, w->len);
        if (wrote < 0) {
            if (errno == EINTR) continue;
            w->error = errno;
            return;
        }
        w->from += wrote;
        w->len -= (size_t)wrote;
    }
}

static int mp_not_saved(HttpMultipart *m, const char *doing, int code) {
    snprintf(m->why_text, sizeof m->why_text, MP_BECAUSE, doing, strerror(code));
    return mp_fail(m, MP_NOT_SAVED, 0, 0, m->why_text);
}

/* What's left of this part goes to a new file, which only this user can read, in a directory made for this reader, and nothing a client sent is in its path. Its path,
 * or nothing having said why not, and then there's no file. It's written a piece at a time on the pool, so a file can be any size up to `limit` and nobody waits on the disk. */
SlString *sl_http_mp_save(HttpMultipart *m, int64_t limit) {
    if (!mp_in_part(m)) return &EMPTY;
    char path[PATH_MAX];
    if (!m->own_dir) {
        const char *under = m->dir->len ? m->dir->bytes : getenv(MP_TMPDIR);
        if (!under || !*under) under = MP_TMP;
        /* `TMPDIR` can be any bytes, and the path this returns is text, so one that isn't UTF-8 can't be where they go. */
        if (snprintf(path, sizeof path, MP_DIR_NAME, under) >= (int)sizeof path - 24 || (size_t)m->dir->len != strlen(m->dir->bytes) || !sl_utf8_valid(path, (int64_t)strlen(path))) {
            mp_fail(m, MP_NOT_SAVED, 0, 0, MP_BAD_DIR);
            return &EMPTY;
        }
        if (!mkdtemp(path)) {
            mp_not_saved(m, MP_NO_DIR, errno);
            return &EMPTY;
        }
        m->own_dir = strdup(path);
        if (!m->own_dir) abort();
    }
    snprintf(path, sizeof path, MP_FILE_NAME, m->own_dir, (long long)m->saved);
    const int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        mp_not_saved(m, MP_NO_FILE, errno);
        return &EMPTY;
    }
    m->saved++;
    for (;;) {
        const char *d;
        size_t len;
        const int got = mp_piece(m, &d, &len, SIZE_MAX);
        if (got <= 0) break;
        m->part_read += (int64_t)len;
        if (m->part_read > limit) {
            mp_fail(m, MP_TOO_LARGE, MP_LIMIT_FILE, limit, NULL);
            break;
        }
        MpWrite job = {fd, d, len, 0};
        sl_blocking_fs(mp_write, &job);
        if (sl_unwinding) {
            mp_fail(m, MP_CUT_SHORT, 0, 0, MP_CANCELLED);
            break;
        }
        if (job.error) {
            mp_not_saved(m, MP_NO_WRITE, job.error);
            break;
        }
    }
    close(fd);
    if (m->failed) {
        unlink(path);
        return &EMPTY;
    }
    m->saved_size = m->part_read;
    return sl_string_copy(path, (int64_t)strlen(path));
}

int64_t sl_http_mp_saved_size(HttpMultipart *m) { return m->saved_size; }
int64_t sl_http_mp_failed(HttpMultipart *m) { return m->failed; }
int64_t sl_http_mp_limit(HttpMultipart *m) { return m->limit; }
int64_t sl_http_mp_most(HttpMultipart *m) { return m->most; }
SlString *sl_http_mp_why(HttpMultipart *m) { return m->why ? sl_string_copy(m->why, (int64_t)strlen(m->why)) : &EMPTY; }

/*
 * A body read a piece at a time as it arrives, for a route that takes `Incoming`: the reader above without the parts. A body within `maxBody` is in `body`
 * already, and a longer one, or one of no stated length, is still on its connection, as for an upload. Over HTTP/2 its stream's window is given back as pieces
 * are taken, so a handler that reads slowly holds its client back. `stream` is the request's connection, from an event stream's, for a reader made on a task
 * other than the one answering, or 0 to find it from the request's number.
 */
HttpMultipart *sl_http_in_open(int64_t stream, int64_t serial, SlString *body, int64_t max_total, int64_t wait_ms) {
    HttpMultipart *m = calloc(1, sizeof *m);
    if (!m) abort();
    m->raw = true;
    m->state = MP_CONTENT;
    m->wait_ms = wait_ms;
    HttpConn *c = stream ? (HttpConn *)(intptr_t)stream : answering(serial);
    if (c && c->large > 0) {
        if (c->large_taken) {
            mp_fail(m, MP_NOT_SAVED, 0, 0, MP_TAKEN);
        } else if (!c->head.chunked && c->large != INT64_MAX && c->large > max_total) {
            mp_fail(m, MP_TOO_LARGE, MP_LIMIT_TOTAL, max_total, NULL);
        } else {
            c->large_taken = true;
            m->c = c;
            m->id = c->large_id;
            m->deadline = UINT64_MAX;
            m->max_total = max_total;
            if (c->head.chunked) mp_dechunk(m); /* what arrived with the head, as in `sl_http_mp_open` */
        }
    } else if (body->len > max_total) {
        mp_fail(m, MP_TOO_LARGE, MP_LIMIT_TOTAL, max_total, NULL);
    } else {
        sl_retain(body);
        m->body = body;
    }
    return m;
}

/*
 * What gRPC holds of a request's body once it's been given out, which is otherwise uncounted for a body read as it comes, still on its connection when its
 * handler starts: the message it's putting together, or for a request read whole over HTTP/1.1, all of it. It goes in the budget beside what `hold` counts,
 * `now` being all this reader would hold, and is refused as `hold` refuses, unless all that's held is this request's.
 *
 * Over HTTP/2, `now` is more than what's arrived by what the stream's window can still bring, and that part is only granted as far as there's room for it: in
 * the connection's own count, up to its `maxBuffered`, and in the server's, up to a quarter of `maxBodiesHeld`. What isn't granted isn't counted, and nothing
 * is refused for it, so one connection's calls are answered as they were before any of this was counted, and a client that says it will send large messages
 * and doesn't, on however many connections, holds a quarter of the budget at most. What's arrived is all that's held against the rest, so that's all a call is
 * refused for. A body read whole is counted by `hold` already, from its first byte to the end of its request.
 */
/* Of each server's `held`, what gRPC counts ahead of what's arrived, from its streams' windows, which is held to a quarter of `max_held`. Apart from `Bound`, so
 * a server without gRPC is as it was; only the pages used cost anything. */
static _Atomic int64_t bound_ahead[MOST_BOUND];

static bool keep(HttpMultipart *m, int64_t now) {
    Bound *first = &bound_first[m->kept_id];
    _Atomic int64_t *const all_ahead = &bound_ahead[m->kept_id];
    if (m->kept_h2) {
        int64_t ahead = now > m->given ? now - m->given : 0;
        if (ahead > m->ahead) {
            const int64_t room = first->max_held / 4 - (atomic_load_explicit(all_ahead, memory_order_relaxed) - m->ahead);
            if (ahead > room) ahead = room > m->ahead ? room : m->ahead;
        }
        ahead = sl_http_h2_ops->reserve(m->kept_c, ahead, m->ahead);
        atomic_fetch_add_explicit(all_ahead, ahead - m->ahead, memory_order_relaxed);
        m->ahead = ahead;
        now = (now > m->given ? m->given : now) + ahead;
    }
    const int64_t more = now - m->kept;
    const int64_t all = atomic_fetch_add_explicit(&first->held, more, memory_order_relaxed) + more;
    const int64_t arrived = all - atomic_load_explicit(all_ahead, memory_order_relaxed);
    m->kept = now;
    return more <= 0 || arrived <= first->max_held || all == now + (m->c ? m->c->held : 0);
}

/* What's counted for what's given out, and for a message whose size is known, what more of it can arrive before it's read: over HTTP/2, what the stream's
 * window lets the client send. Over HTTP/1.1 nothing more is, as nothing arrives but what's read into the connection's buffer, which `hold` counts while it
 * waits. So a prefix that says a message is large, with nothing after it, holds no more than the bytes that came, and a window, where setting all of it aside
 * let a hundred prefixes of a few bytes each take the whole budget. */
static int64_t counted(const HttpMultipart *m) {
    if (m->whole <= m->given) return m->given;
    const int64_t can = m->kept_h2 ? sl_http_h2_ops->window(m->kept_c) : 0;
    return m->whole - m->given < can ? m->whole : m->given + can;
}

/* `counted`, kept: false, having failed the reader, if the budget hasn't room for it. */
static bool recount(HttpMultipart *m) {
    const int64_t was = m->kept;
    if (keep(m, counted(m))) return true;
    (void)keep(m, was);
    m->held_back = true;
    mp_fail(m, MP_CUT_SHORT, 0, 0, MP_HELD_BACK);
    return false;
}

static void unkeep(HttpMultipart *m) {
    m->given = m->whole = 0;
    if (m->kept) (void)keep(m, 0);
}

/* What's arrived, up to `most`, waiting for some if nothing has: "" at the end, or once it's failed, which `sl_http_mp_failed` says. For gRPC, `counts`,
 * what's given out is counted, once `sl_http_in_pace` has been told, and refused if there's no room for it. */
__attribute__((always_inline)) static inline SlString *in_read(HttpMultipart *m, int64_t most, bool counts) {
    for (;;) {
        if (m->state == MP_DONE || !mp_alive(m)) return &EMPTY;
        size_t have;
        const char *d = mp_data(m, &have);
        if (have > 0) {
            if (have > (size_t)most) have = (size_t)most;
            if (counts && m->counts && m->c) {
                m->given += (int64_t)have;
                if (!recount(m)) return &EMPTY;
            }
            SlString *piece = sl_string_copy(d, (int64_t)have);
            mp_used(m, have);
            return piece;
        }
        const int more = mp_more(m);
        if (more < 0) return &EMPTY;
        if (more == 0) {
            m->state = MP_DONE;
            /* All of it was read, so the connection can carry another request. */
            if (m->c) m->c->head.keep_alive = m->c->large_keep_alive;
            return &EMPTY;
        }
    }
}

SlString *sl_http_in_read(HttpMultipart *m, int64_t most) { return in_read(m, most, false); }

SlString *sl_http_in_take(HttpMultipart *m, int64_t most) { return in_read(m, most, true); }

/* Its handler has returned, and the request may be over: nothing more is read. */
void sl_http_in_end(HttpMultipart *m) {
    if (m->c) mp_fail(m, MP_CUT_SHORT, 0, 0, MP_OVER);
    m->c = NULL;
}

/* `sl_http_in_end` for gRPC's reader, whose call is over, so nothing it gave out is held: let go of while its stream is still there to be told. */
void sl_http_in_done(HttpMultipart *m) {
    unkeep(m);
    sl_http_in_end(m);
}

/* Whether a piece was refused as the server holds as much of requests' bodies as `maxBodiesHeld` lets it. */
bool sl_http_in_held_back(HttpMultipart *m) { return m->held_back; }

bool sl_http_answering_h2(int64_t serial) {
    HttpConn *c = answering(serial);
    return c && c->h2s;
}

/* How long what's still to come of a gRPC request has, from now, as its reader is about to wait for `size`: -1 for a message to start or the
 * request to end, a message's size once its prefix has come, or -2 for all of a request that streams, read to its end at once, which has
 * `other_ms`. A request that doesn't stream, `once`, has `readTimeout` for all of it, as any body has, or `other_ms`, an upload's time, once
 * its message is seen to be longer than `maxBody`. One that streams has `gap_ms` between messages, or `readTimeout` if that's 0, and each
 * message the time a body of its size has. Each piece has `readTimeout`, or the gap if that's longer while one is waited on. Once the time
 * has passed, the reader has failed as timed out, and stays so. */
void sl_http_in_pace(HttpMultipart *m, int64_t size, bool once, int64_t gap_ms, int64_t other_ms) {
    HttpConn *c = m->c;
    if (!c) return;
    /* What it gives out from here on is counted, until the request ends, or for one that streams, until it waits again, when all it gave before is messages
     * handed over, and the one it's in is counted from here as a whole. So a stream is counted a message at a time however its messages come. */
    if (!m->counts) {
        m->counts = true;
        m->kept_id = c->id;
        m->kept_c = c;
        m->kept_h2 = c->h2s != NULL;
        if (m->kept_h2 && !atomic_load_explicit(&ahead_counted, memory_order_relaxed)) atomic_store_explicit(&ahead_counted, bound_ahead, memory_order_relaxed);
    }
    if (!once && size >= -1) unkeep(m);
    if (size >= 0) {
        /* A message that couldn't all be held now, beside what others have arrived, is turned away at its prefix, before any more of it is sent, as most
         * callers of a burst then are. Only what can arrive is counted, as `counted` says. */
        Bound *first = &bound_first[m->kept_id];
        const int64_t all = atomic_load_explicit(&first->held, memory_order_relaxed) - atomic_load_explicit(&bound_ahead[m->kept_id], memory_order_relaxed) -
                            (m->kept - m->ahead) + 5 + size;
        m->whole = 5 + size;
        if ((all > first->max_held && all != 5 + size + c->held) || !recount(m)) {
            if (!m->held_back) {
                m->held_back = true;
                mp_fail(m, MP_CUT_SHORT, 0, 0, MP_HELD_BACK);
            }
            return;
        }
    }
    const int64_t read = c->read_timeout_ms;
    const int64_t gap = gap_ms > 0 ? gap_ms : read;
    const bool longer = size >= 0 && size > c->max_body - 5;
    if (once) {
        if (!m->paced) {
            m->paced = true;
            m->deadline = sl_deadline_ms(read);
            m->wait_ms = read;
        }
        if (longer && !m->paced_long) {
            m->paced_long = true;
            m->deadline = sl_deadline_ms(other_ms);
        }
    } else if (size < 0) {
        m->deadline = sl_deadline_ms(size == -2 ? other_ms : gap);
        m->wait_ms = gap > read ? gap : read;
    } else {
        m->deadline = sl_deadline_ms(longer ? other_ms : read);
        m->wait_ms = read;
    }
}

static void json_string(SlBuilder *b, const SlString *text);

/* An `UploadError` as the problem a typed route would send for it, written here so a server whose upload routes aren't typed carries no JSON writer for it:
 * its `limit` and `max` if it has a limit, or its `detail` if it has one. */
SlString *sl_http_upload_problem(int64_t status, SlString *code, SlString *limit, int64_t most, SlString *detail) {
    static const char START[] = "{\"type\":\"about:blank\",\"title\":\"";
    static const char STATUS[] = "\",\"status\":";
    static const char CODE[] = ",\"code\":";
    static const char LIMIT[] = ",\"limit\":";
    static const char MOST[] = ",\"max\":";
    static const char DETAIL[] = ",\"detail\":";
    const char *title = status_text(status);
    SlBuilder b;
    sl_b_init(&b);
    sl_b_bytes(&b, START, sizeof START - 1);
    sl_b_bytes(&b, title, (int64_t)strlen(title));
    sl_b_bytes(&b, STATUS, sizeof STATUS - 1);
    sl_b_int(&b, status);
    sl_b_bytes(&b, CODE, sizeof CODE - 1);
    json_string(&b, code);
    if (limit->len) {
        sl_b_bytes(&b, LIMIT, sizeof LIMIT - 1);
        json_string(&b, limit);
        sl_b_bytes(&b, MOST, sizeof MOST - 1);
        sl_b_int(&b, most);
    }
    if (detail->len) {
        sl_b_bytes(&b, DETAIL, sizeof DETAIL - 1);
        json_string(&b, detail);
    }
    sl_b_bytes(&b, "}", 1);
    return sl_b_finish(&b);
}

/* Removes the files it saved that are still where it put them, and their directory. One that's been moved away isn't there to remove. */
void sl_http_mp_end(HttpMultipart *m) {
    if (!m->own_dir) return;
    char path[PATH_MAX];
    for (int64_t i = 0; i < m->saved; i++) {
        snprintf(path, sizeof path, MP_FILE_NAME, m->own_dir, (long long)i);
        unlink(path);
    }
    rmdir(m->own_dir);
    free(m->own_dir);
    m->own_dir = NULL;
    m->saved = 0;
}

void sl_http_mp_free(HttpMultipart *m) {
    sl_http_mp_end(m);
    mp_forget_part(m);
    sl_release(m->body);
    sl_release(m->dir);
    free(m->delim);
    free(m);
}

/* Two routes on a pattern can have the same method, which is named once. */
SlString *sl_http_allowing(SlString *allowed, SlString *method) {
    for (const char *at = allowed->bytes, *end = at + allowed->len; at < end;) {
        const char *comma = memchr(at, ',', (size_t)(end - at));
        const char *stop = comma ? comma : end;
        if (stop - at == method->len && memcmp(at, method->bytes, (size_t)method->len) == 0) {
            sl_retain(allowed);
            return allowed;
        }
        at = stop + 2;
    }
    const size_t had = allowed->len > 0 ? (size_t)allowed->len + 2 : 0, len = had + (size_t)method->len;
    char *joined = sl_buf_alloc(len + 1);
    if (!joined) __builtin_abort();
    memcpy(joined, allowed->bytes, (size_t)allowed->len);
    memcpy(joined + allowed->len, ", ", had - (size_t)allowed->len);
    memcpy(joined + had, method->bytes, (size_t)method->len);
    joined[len] = 0;
    return sl_string_take(joined, (int64_t)len);
}

/* A route's pattern and a path are compared along their length, and a `:name` segment matches any one non-empty segment.
 * Patterns start with `/`, so looking one byte back from a `:` stays inside the string: `route` makes sure of that. */
bool sl_http_match(SlString *pattern, SlString *path) {
    const char *p = pattern->bytes, *q = path->bytes;
    const char *p_end = p + pattern->len, *q_end = q + path->len;
    while (p < p_end) {
        if (*p == '*' && p[-1] == '/') return true; /* `App.route` made sure this is the end of it */
        if (*p == ':' && p[-1] == '/') {
            while (p < p_end && *p != '/') p++;
            const char *from = q;
            while (q < q_end && *q != '/') q++;
            if (q == from) return false;
        } else {
            if (q == q_end || *p != *q) return false;
            p++;
            q++;
        }
    }
    return q == q_end;
}

/* Percent-decoded, and `+` means a space in a query. A `%` that isn't followed by two hex digits is left alone. */
static SlString *decoded(const char *text, size_t len, bool plus_is_space) {
    char *out = malloc(len + 1);
    if (!out) abort();
    size_t n = 0;
    for (size_t i = 0; i < len; i++) {
        char ch = text[i];
        if (ch == '%' && i + 2 < len && isxdigit((unsigned char)text[i + 1]) && isxdigit((unsigned char)text[i + 2])) {
            char pair[3] = {text[i + 1], text[i + 2], 0};
            ch = (char)strtol(pair, NULL, 16);
            i += 2;
        } else if (ch == '+' && plus_is_space) {
            ch = ' ';
        }
        out[n++] = ch;
    }
    out[n] = 0;
    return sl_string_make_valid(sl_string_take(out, (int64_t)n)); /* `%FF` can spell out anything */
}

SlString *sl_http_param(SlString *pattern, SlString *path, SlString *name) {
    const char *p = pattern->bytes, *q = path->bytes;
    const char *p_end = p + pattern->len, *q_end = q + path->len;
    while (p < p_end) {
        if (*p == '*' && p[-1] == '/') return name->len == 1 && name->bytes[0] == '*' ? decoded(q, (size_t)(q_end - q), false) : NULL;
        if (*p == ':' && p[-1] == '/') {
            const char *key = ++p;
            while (p < p_end && *p != '/') p++;
            const char *from = q;
            while (q < q_end && *q != '/') q++;
            if ((int64_t)(p - key) == name->len && memcmp(key, name->bytes, (size_t)name->len) == 0) return decoded(from, (size_t)(q - from), false);
        } else {
            if (q == q_end) return NULL;
            p++;
            q++;
        }
    }
    return NULL;
}

/* Finds the index-th header line in a head's header block. */
static bool nth_header(SlString *head, int64_t index, const char **name, size_t *name_len, const char **value, size_t *value_len) {
    const char *at = head->bytes, *end = at + head->len;
    for (int64_t i = 0; at < end; i++) {
        const char *line_end = memchr(at, '\r', (size_t)(end - at));
        if (!line_end) return false;
        if (i == index) {
            const char *colon = memchr(at, ':', (size_t)(line_end - at));
            if (!colon) return false;
            const char *from = colon + 1, *to = line_end;
            while (from < to && (*from == ' ' || *from == '\t')) from++;
            while (to > from && (to[-1] == ' ' || to[-1] == '\t')) to--;
            *name = at;
            *name_len = (size_t)(colon - at);
            *value = from;
            *value_len = (size_t)(to - from);
            return true;
        }
        at = line_end + 2;
    }
    return false;
}

SlString *sl_http_header(SlString *head, SlString *name) {
    const char *key, *value;
    size_t key_len, value_len;
    for (int64_t i = 0; nth_header(head, i, &key, &key_len, &value, &value_len); i++) {
        if ((int64_t)key_len == name->len && strncasecmp(key, name->bytes, key_len) == 0) return sl_string_copy(value, (int64_t)value_len);
    }
    return NULL;
}

/* Every value of the headers of that name, ignoring case, in the order sent and with a comma between, which is what RFC 9110 5.3 has them mean together: one
 * pass over the head, where reading them a line at a time by index would start from the first line each time. */
SlString *sl_http_header_all(SlString *head, SlString *name) {
    char *out = NULL;
    size_t len = 0, cap = 0;
    bool any = false;
    const char *at = head->bytes, *end = at + head->len;
    while (at < end) {
        const char *line_end = memchr(at, '\r', (size_t)(end - at));
        const char *colon = line_end ? memchr(at, ':', (size_t)(line_end - at)) : NULL;
        if (!colon) break;
        if ((int64_t)(colon - at) == name->len && strncasecmp(at, name->bytes, (size_t)name->len) == 0) {
            const char *from = colon + 1, *to = line_end;
            while (from < to && (*from == ' ' || *from == '\t')) from++;
            while (to > from && (to[-1] == ' ' || to[-1] == '\t')) to--;
            const size_t n = (size_t)(to - from);
            if (len + n + 1 > cap) {
                cap = (len + n + 1) * 2;
                out = realloc(out, cap);
                if (!out) abort();
            }
            if (any) out[len++] = ',';
            memcpy(out + len, from, n);
            len += n;
            any = true;
        }
        at = line_end + 2;
    }
    if (!any) return NULL;
    SlString *all = sl_string_copy(out ? out : "", (int64_t)len);
    free(out);
    return all;
}

SlString *sl_http_header_name(SlString *head, int64_t index) {
    const char *key, *value;
    size_t key_len, value_len;
    if (!nth_header(head, index, &key, &key_len, &value, &value_len)) return NULL;
    return sl_string_copy(key, (int64_t)key_len);
}

SlString *sl_http_header_value(SlString *head, int64_t index) {
    const char *key, *value;
    size_t key_len, value_len;
    if (!nth_header(head, index, &key, &key_len, &value, &value_len)) return NULL;
    return sl_string_copy(value, (int64_t)value_len);
}

SlString *sl_http_query_param(SlString *query, SlString *name) {
    const char *at = query->bytes, *end = at + query->len;
    while (at < end) {
        const char *amp = memchr(at, '&', (size_t)(end - at));
        const char *stop = amp ? amp : end;
        const char *equals = memchr(at, '=', (size_t)(stop - at));
        const char *key_end = equals ? equals : stop;
        SlString *key = decoded(at, (size_t)(key_end - at), true);
        bool same = sl_string_eq(key, name);
        sl_release(key);
        if (same) return equals ? decoded(equals + 1, (size_t)(stop - equals - 1), true) : &EMPTY;
        at = stop + 1;
    }
    return NULL;
}

static void json_string(SlBuilder *b, const SlString *text) {
    sl_b_text(b, "\"");
    for (int64_t i = 0; i < text->len; i++) {
        unsigned char ch = (unsigned char)text->bytes[i];
        switch (ch) {
        case '"': sl_b_text(b, "\\\""); break;
        case '\\': sl_b_text(b, "\\\\"); break;
        case '\n': sl_b_text(b, "\\n"); break;
        case '\r': sl_b_text(b, "\\r"); break;
        case '\t': sl_b_text(b, "\\t"); break;
        default:
            if (ch < 0x20) {
                char escape[8];
                sl_b_bytes(b, escape, snprintf(escape, sizeof escape, "\\u%04x", ch));
            } else {
                sl_b_bytes(b, (const char *)&ch, 1);
            }
        }
    }
    sl_b_text(b, "\"");
}

SlString *sl_http_json_string(SlString *text) {
    SlBuilder b;
    sl_b_init(&b);
    json_string(&b, text);
    return sl_b_finish(&b);
}

/* Just past the JSON string whose opening quote is at `at`, or `n` if it doesn't end. */
static int64_t json_string_end(const char *s, int64_t at, int64_t n) {
    for (at++; at < n && s[at] != '"'; at++) {
        if (s[at] == '\\') at++;
    }
    return at < n ? at + 1 : n;
}

/* A problem's JSON, `problem`, with the members of the object an error's type wrote, `written`, after its own four, but for any of the same
 * names, which can't replace them. Nothing if `written` isn't an object. It's JSON the writer made, so only where each member ends is found. */
SlString *sl_http_problem_beside(SlString *problem, SlString *written) {
    const char *s = written->bytes;
    const int64_t n = written->len;
    SlBuilder b;
    sl_b_init(&b);
    sl_b_bytes(&b, problem->bytes, problem->len - 1);
    for (int64_t at = 1; n > 2 && s[0] == '{' && at < n && s[at] == '"';) {
        const int64_t key_end = json_string_end(s, at, n);
        int64_t end = key_end;
        for (int depth = 0; end < n; end++) {
            const char c = s[end];
            if (c == '"') {
                end = json_string_end(s, end, n) - 1;
            } else if (c == '{' || c == '[') {
                depth++;
            } else if (c == '}' || c == ']') {
                if (depth == 0) break;
                depth--;
            } else if (c == ',' && depth == 0) {
                break;
            }
        }
        const char *key = s + at + 1;
        const int64_t len = key_end - at - 2;
        /* Letter by letter, and the `,` and `}` copied from what's there, so a program that never sends an error has no string of this in it. */
        const bool own = (len == 4 && key[0] == 't' && key[1] == 'y' && key[2] == 'p' && key[3] == 'e') ||
                         (len == 4 && key[0] == 'c' && key[1] == 'o' && key[2] == 'd' && key[3] == 'e') ||
                         (len == 5 && key[0] == 't' && key[1] == 'i' && key[2] == 't' && key[3] == 'l' && key[4] == 'e') ||
                         (len == 6 && key[0] == 's' && key[1] == 't' && key[2] == 'a' && key[3] == 't' && key[4] == 'u' && key[5] == 's');
        if (!own) {
            /* With the `{` or `,` before it, which is made a `,`. */
            sl_b_bytes(&b, s + at - 1, end - at + 1);
            b.bytes[b.len - (end - at) - 1] = ',';
        }
        at = end + 1;
    }
    sl_b_bytes(&b, problem->bytes + problem->len - 1, 1); /* the `}` */
    return sl_b_finish(&b);
}

/* What a status is called in a problem's `code`: its words in lower case with `_` between them, except for a 500, whose words say nothing a client can use. */
static size_t problem_code(char *out, const char *title, size_t len) {
    if (strcmp(title, "Internal Server Error") == 0) {
        memcpy(out, "internal", 8);
        return 8;
    }
    for (size_t i = 0; i < len; i++) {
        const char ch = title[i];
        out[i] = ch == ' ' || ch == '-' ? '_' : ch >= 'A' && ch <= 'Z' ? (char)(ch - 'A' + 'a') : ch;
    }
    return len;
}

/* `http.problemFor` for a status the server gives by itself, with its words from the status line's table, so a server that never calls `problemFor` carries no
 * other status's words, and no JSON writer. They're the same words. */
SlString *sl_http_own_problem(int64_t status) {
    const char *title = status_text(status);
    char code[64], out[256];
    const size_t code_len = problem_code(code, title, strlen(title));
    const int n = snprintf(out, sizeof out, "{\"type\":\"about:blank\",\"title\":\"%s\",\"status\":%d,\"code\":\"%.*s\"}", title, (int)status, (int)code_len, code);
    return sl_string_copy(out, n);
}

/* `sl_http_own_problem` with a `detail`, for a refusal that can say why. */
SlString *sl_http_own_problem_saying(int64_t status, SlString *detail) {
    SlString *plain = sl_http_own_problem(status);
    SlBuilder b;
    sl_b_init(&b);
    sl_b_bytes(&b, plain->bytes, plain->len - 1);
    sl_b_text(&b, ",\"detail\":");
    json_string(&b, detail);
    sl_b_text(&b, "}");
    sl_release(plain);
    return sl_b_finish(&b);
}

/* `http.problemFor`'s body, and a `detail` unless that's empty, so a server that reports no other problem carries no JSON writer, and nothing to change case. */
SlString *sl_http_problem(int64_t status, SlString *title, SlString *detail) {
    SlBuilder b;
    sl_b_init(&b);
    sl_b_text(&b, "{\"type\":\"about:blank\",\"title\":");
    json_string(&b, title);
    sl_b_text(&b, ",\"status\":");
    sl_b_int(&b, status);
    sl_b_text(&b, ",\"code\":\"");
    char code[64];
    sl_b_bytes(&b, code, (int64_t)problem_code(code, title->bytes, title->len < 64 ? (size_t)title->len : 64));
    sl_b_text(&b, "\"");
    if (detail->len) {
        sl_b_text(&b, ",\"detail\":");
        json_string(&b, detail);
    }
    sl_b_text(&b, "}");
    return sl_b_finish(&b);
}

/* A header built from a request's text mustn't be able to smuggle in another header, or a whole response. Nor can it say how long the
 * response is, which is the server's to say: a conflict there is how one response gets taken for two. */
static bool header_ok(const char *name, size_t name_len, const char *value, size_t value_len) {
    if (name_len == 0 || name_is(name, name_len, "content-length") || name_is(name, name_len, "transfer-encoding")) return false;
    for (size_t i = 0; i < name_len; i++) {
        if (!TCHAR[(unsigned char)name[i]]) return false;
    }
    for (size_t i = 0; i < value_len; i++) {
        unsigned char ch = (unsigned char)value[i];
        if ((ch < 0x20 && ch != '\t') || ch == 0x7f) return false;
    }
    return true;
}

bool sl_http_header_ok(SlString *name, SlString *value) { return header_ok(name->bytes, (size_t)name->len, value->bytes, (size_t)value->len); }
