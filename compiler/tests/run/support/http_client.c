/*
 * A raw TCP client, for testing the server from inside the same process. It's ordinary C to Sloppy: strings are C strings going in, and
 * what comes back is a C string it copies straight away, so a reply is kept here until the next one and can't hold a NUL.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "http.h"
#include "tasks.h"

#ifdef __APPLE__
#include <sys/event.h>
#endif

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS doesn't have it, and the server under test ignores SIGPIPE anyway */
#endif
#include "http_client.h"

struct Client {
    int fd;
};

Client *client_connect(int64_t port) {
    Client *c = malloc(sizeof *c);
    c->fd = socket(AF_INET, SOCK_STREAM, 0);
    fcntl(c->fd, F_SETFD, FD_CLOEXEC);
    fcntl(c->fd, F_SETFL, O_NONBLOCK);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    sl_fd_register(c->fd);
    if (connect(c->fd, (struct sockaddr *)&address, sizeof address) != 0 && errno == EINPROGRESS) sl_fd_wait(c->fd, true, sl_now_ns() + 1000000000ull);
    return c;
}

static void send_bytes(int fd, const char *bytes, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, bytes + sent, len - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += (size_t)n;
        } else if (n < 0 && errno == EAGAIN) {
            if (sl_fd_wait(fd, true, sl_now_ns() + 1000000000ull) != SL_FD_READY) return;
        } else {
            return;
        }
    }
}

void client_send(Client *c, const char *text) { send_bytes(c->fd, text, strlen(text)); }
void client_send_nul(Client *c) { send_bytes(c->fd, "", 1); }
void client_send_byte(Client *c, int64_t byte) { char b = (char)byte; send_bytes(c->fd, &b, 1); }
void client_finish_sending(Client *c) { shutdown(c->fd, SHUT_WR); }

typedef struct Reply {
    char *bytes;
    int64_t len;
} Reply;

static Reply read_until(int fd, int64_t limit, uint64_t deadline) {
    SlBuilder b;
    sl_b_init(&b);
    char chunk[16384];
    while (limit < 0 || b.len < limit) {
        size_t want = limit >= 0 && limit - b.len < (int64_t)sizeof chunk ? (size_t)(limit - b.len) : sizeof chunk;
        ssize_t n = read(fd, chunk, want);
        if (n > 0) {
            sl_b_bytes(&b, chunk, n);
        } else if (n < 0 && errno == EAGAIN) {
            if (sl_fd_wait(fd, false, deadline) != SL_FD_READY) break;
        } else {
            break;
        }
    }
    Reply reply = {malloc((size_t)b.len + 1), b.len};
    if (!reply.bytes) abort();
    memcpy(reply.bytes, b.bytes, (size_t)b.len);
    reply.bytes[b.len] = 0;
    sl_b_free(&b);
    return reply;
}

static char *kept_reply;

static const char *keep(Reply reply) {
    free(kept_reply);
    kept_reply = reply.bytes;
    return kept_reply;
}

const char *client_read_all(Client *c, int64_t timeout_ms) { return keep(read_until(c->fd, -1, sl_now_ns() + (uint64_t)timeout_ms * 1000000ull)); }
const char *client_read_some(Client *c, int64_t bytes, int64_t timeout_ms) { return keep(read_until(c->fd, bytes, sl_now_ns() + (uint64_t)timeout_ms * 1000000ull)); }

void client_close(Client *c) {
    sl_fd_forget(c->fd);
    close(c->fd);
    free(c);
}

void client_reset(Client *c) {
    struct linger hard = {.l_onoff = 1, .l_linger = 0};
    setsockopt(c->fd, SOL_SOCKET, SO_LINGER, &hard, sizeof hard);
    client_close(c);
}

const char *client_exchange(int64_t port, const char *request) {
    Client *c = client_connect(port);
    client_send(c, request);
    shutdown(c->fd, SHUT_WR);
    Reply reply = read_until(c->fd, -1, sl_now_ns() + 5000000000ull);
    client_close(c);
    return keep(reply);
}

int64_t client_now_ms(void) { return (int64_t)(sl_now_ns() / 1000000ull); }

void client_spin_ms(int64_t ms) {
    uint64_t until = sl_now_ns() + (uint64_t)ms * 1000000ull;
    while (sl_now_ns() < until) {}
}

static int blocking_connection(int64_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    if (fd < 0 || connect(fd, (struct sockaddr *)&address, sizeof address) != 0) abort();
    return fd;
}

#define MAX_FLOOD 1024
static int flood[MAX_FLOOD];
static int flood_count;
static int64_t flood_port, marks, backlog_at_first_mark = -1;

void client_flood(int64_t port, int64_t connections) {
    static const char REQUEST[] = "GET /mark HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n";
    flood_port = port;
    for (flood_count = 0; flood_count < connections && flood_count < MAX_FLOOD; flood_count++) {
        flood[flood_count] = blocking_connection(port);
        (void)!send(flood[flood_count], REQUEST, sizeof REQUEST - 1, MSG_NOSIGNAL);
    }
}

int64_t client_flood_refused(void) {
    int64_t refused = 0;
    for (int i = 0; i < flood_count; i++) {
        char start[12] = {0};
        if (recv(flood[i], start, sizeof start, MSG_DONTWAIT | MSG_PEEK) == sizeof start && memcmp(start + 9, "503", 3) == 0) refused++;
    }
    return refused;
}

void client_flood_close(void) {
    for (int i = 0; i < flood_count; i++) close(flood[i]);
    flood_count = 0;
}

/* How many are still waiting to be accepted: a listening socket's `unacked` is its accept queue. */
static int64_t backlog_of(int64_t port) {
    for (int fd = 3; fd < 4096; fd++) {
        struct sockaddr_in address;
        socklen_t size = sizeof address;
        int listening = 0;
        socklen_t flag_size = sizeof listening;
        if (getsockname(fd, (struct sockaddr *)&address, &size) != 0 || address.sin_family != AF_INET || ntohs(address.sin_port) != port) continue;
        if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &listening, &flag_size) != 0 || !listening) continue;
#ifdef __APPLE__
        /* A listener's read filter says how many are waiting. */
        struct kevent watch, seen;
        EV_SET(&watch, fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
        const int queue = kqueue();
        const struct timespec now = {0, 0};
        const int got = kevent(queue, &watch, 1, &seen, 1, &now);
        close(queue);
        return got == 1 ? (int64_t)seen.data : 0;
#else
        struct tcp_info info;
        socklen_t info_size = sizeof info;
        return getsockopt(fd, IPPROTO_TCP, TCP_INFO, &info, &info_size) == 0 ? (int64_t)info.tcpi_unacked : -1;
#endif
    }
    return -1;
}

void client_mark(void) {
    if (marks++ == 0) backlog_at_first_mark = backlog_of(flood_port);
}
int64_t client_marks(void) { return marks; }
int64_t client_backlog_at_first_mark(void) { return backlog_at_first_mark; }

/* ------------------------------------------------------------------------------------------------------- the fuzzers */

static const char *SEEDS[] = {
    "GET / HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET /users/42?a=1&b=two+words HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\nConnection: keep-alive\r\n\r\n",
    "POST /echo HTTP/1.1\r\nHost: a\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello",
    "POST /echo HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 0\r\n\r\n",
    "GET /users/a%20b HTTP/1.0\r\nConnection: keep-alive\r\nX-Long: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n\r\n",
    "HEAD /boom HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\n\r\nGET /json HTTP/1.1\r\nHost: a\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
    "\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n",
};
#define SEED_COUNT (sizeof SEEDS / sizeof SEEDS[0])

static uint64_t random_state;
static uint64_t next_random(void) {
    random_state ^= random_state << 13;
    random_state ^= random_state >> 7;
    random_state ^= random_state << 17;
    return random_state;
}

/* Writes a mutated seed to `out`, and says how long it is. Bytes that mean something to a parser come up more often than others. */
static size_t mutate(char *out, size_t cap) {
    static const char INTERESTING[] = "\r\n\0 :\t/%?&=#,\xff\x7f" "0123456789-+aZ";
    const char *seed = SEEDS[next_random() % SEED_COUNT];
    size_t len = strlen(seed);
    memcpy(out, seed, len);
    int rounds = 1 + (int)(next_random() % 4);
    for (int r = 0; r < rounds && len > 0; r++) {
        size_t at = next_random() % len;
        switch (next_random() % 7) {
        case 0:
            out[at] = INTERESTING[next_random() % (sizeof INTERESTING - 1)];
            break;
        case 1:
            out[at] = (char)next_random();
            break;
        case 2:
            if (len < cap) {
                memmove(out + at + 1, out + at, len - at);
                out[at] = INTERESTING[next_random() % (sizeof INTERESTING - 1)];
                len++;
            }
            break;
        case 3: {
            size_t n = 1 + next_random() % 8;
            if (n > len - at) n = len - at;
            memmove(out + at, out + at + n, len - at - n);
            len -= n;
            break;
        }
        case 4:
            len = at + 1;
            break;
        case 5: {
            size_t n = 1 + next_random() % 16;
            if (n > len - at) n = len - at;
            if (len + n <= cap) {
                memmove(out + at + n, out + at, len - at);
                len += n;
            }
            break;
        }
        case 6: {
            const char *other = SEEDS[next_random() % SEED_COUNT];
            size_t n = strlen(other);
            if (at + n <= cap) {
                memcpy(out + at, other, n);
                len = at + n;
            }
            break;
        }
        }
    }
    return len;
}

static int64_t accepted, rejected;
int64_t fuzz_accepted(void) { return accepted; }
int64_t fuzz_rejected(void) { return rejected; }

/* Each input gets an allocation of exactly its size, so reading one byte too far lands in ASan's redzone. */
int64_t fuzz_parser(int64_t seed, int64_t iterations) {
    random_state = (uint64_t)seed * 2 + 1;
    accepted = rejected = 0;
    int64_t bad = 0;
    char buffer[1024];
    for (int64_t i = 0; i < iterations; i++) {
        size_t len = mutate(buffer, sizeof buffer);
        char *exact = malloc(len ? len : 1);
        memcpy(exact, buffer, len);
        /* It's only meant to be given what sl_http_scan_head found, but it shouldn't depend on that to stay in bounds. */
        HttpHead raw;
        (void)sl_http_parse_head(exact, len, &raw);
        size_t from = 0;
        /* In two steps sometimes, as if it arrived in two reads. */
        size_t first = next_random() % (len + 1);
        int64_t found = sl_http_scan_head(exact, first, &from);
        if (found == 0) found = sl_http_scan_head(exact, len, &from);
        if (found > 2) {
            HttpHead head;
            int status = sl_http_parse_head(exact, (size_t)found, &head);
            if (status == 0) {
                accepted++;
                /* What it found has to be inside what it was given. */
                if (head.method_len == 0 || head.path_at + head.path_len > (size_t)found || head.query_at + head.query_len > (size_t)found) bad++;
                if (head.headers_at + head.headers_len > (size_t)found || head.content_length < 0) bad++;
                if (exact[head.path_at] != '/') bad++;
            } else {
                rejected++;
                if (status < 400 || status > 505) bad++;
            }
        } else if (found < 0) {
            rejected++;
        }
        free(exact);
    }
    return bad;
}

static const char *CHUNKED_SEEDS[] = {
    "5\r\nhello\r\n0\r\n\r\n",
    "1\r\na\r\n2;x=y\r\nbc\r\n000\r\nX-A: 1\r\nB:\r\n\r\nGET / HTTP/1.1\r\n",
    "A;a=\"q\\\"t\"\r\n0123456789\r\n0;e\r\n\r\n",
    "0000000000000003\r\n\r\n\r\r\n0\r\n\r\n",
};

/* What the decoder makes of `data`, given to it in pieces as a connection does: what's left over after each call is moved down to where the decoded bytes end,
 * and the next piece goes after it. Its status, and in `out` the decoded bytes and then what's after the body. The buffer is exactly as big as it has to be. */
static int dechunked(const char *data, size_t len, const size_t *cuts, int cut_count, char *out, size_t *out_len, size_t *body_len, int64_t *bad) {
    char *buf = malloc(len ? len : 1);
    HttpChunks s = {0};
    size_t have = 0, body = 0, fed = 0;
    int status = 0;
    for (int piece = 0; piece <= cut_count && status == 0; piece++) {
        const size_t until = piece < cut_count ? cuts[piece] : len;
        memcpy(buf + have, data + fed, until - fed);
        have += until - fed;
        fed = until;
        size_t in = body, at = body;
        status = sl_http_dechunk(&s, buf, have, &in, &at, 1000, 64);
        if (at > in || in > have || at < body) (*bad)++;
        memmove(buf + at, buf + in, have - in);
        have = at + (have - in);
        body = at;
    }
    memcpy(out, buf, have);
    memcpy(out + have, data + fed, len - fed);
    *out_len = have + len - fed;
    *body_len = body;
    free(buf);
    return status;
}

/* The decoder, given mangled chunked bodies whole and then in random pieces, has to say the same of each, decode the same bytes and end in the same place. */
int64_t fuzz_dechunk(int64_t seed, int64_t iterations) {
    random_state = (uint64_t)seed * 2 + 1;
    accepted = rejected = 0;
    int64_t bad = 0;
    char input[1024], whole[1100], split[1100];
    for (int64_t i = 0; i < iterations; i++) {
        const char *seed_text = CHUNKED_SEEDS[next_random() % (sizeof CHUNKED_SEEDS / sizeof CHUNKED_SEEDS[0])];
        size_t len = strlen(seed_text);
        memcpy(input, seed_text, len);
        static const char INTERESTING[] = "\r\n\0 ;=\"\\\t:0aFx+-";
        for (int r = 1 + (int)(next_random() % 3); r > 0 && len > 0 && len < sizeof input; r--) {
            size_t at = next_random() % len;
            switch (next_random() % 4) {
            case 0: input[at] = INTERESTING[next_random() % (sizeof INTERESTING - 1)]; break;
            case 1:
                memmove(input + at + 1, input + at, len - at);
                input[at] = INTERESTING[next_random() % (sizeof INTERESTING - 1)];
                len++;
                break;
            case 2:
                memmove(input + at, input + at + 1, len - at - 1);
                len--;
                break;
            default: len = at + 1;
            }
        }
        size_t whole_len, whole_body, split_len, split_body;
        const int said = dechunked(input, len, NULL, 0, whole, &whole_len, &whole_body, &bad);
        size_t cuts[4];
        const int cut_count = (int)(next_random() % 5);
        for (int c = 0; c < cut_count; c++) cuts[c] = len ? next_random() % (len + 1) : 0;
        for (int a = 0; a < cut_count; a++) { /* in order */
            for (int b = a + 1; b < cut_count; b++) {
                if (cuts[b] < cuts[a]) {
                    size_t t = cuts[a];
                    cuts[a] = cuts[b];
                    cuts[b] = t;
                }
            }
        }
        const int again = dechunked(input, len, cuts, cut_count, split, &split_len, &split_body, &bad);
        if (said != again || (said == 1 && (whole_len != split_len || whole_body != split_body || memcmp(whole, split, whole_len) != 0))) bad++;
        if (said == 1) accepted++;
        if (said > 1) rejected++;
    }
    return bad;
}

/* Over real sockets, through the whole server. Whatever arrives, the answer is an HTTP response or nothing. */
int64_t fuzz_socket(int64_t port, int64_t seed, int64_t iterations) {
    random_state = (uint64_t)seed * 2 + 1;
    accepted = rejected = 0;
    int64_t bad = 0;
    char buffer[1024];
    for (int64_t i = 0; i < iterations; i++) {
        size_t len = mutate(buffer, sizeof buffer);
        Client *c = client_connect(port);
        size_t first = next_random() % (len + 1);
        send_bytes(c->fd, buffer, first);
        if (next_random() % 4 == 0) sl_yield();
        send_bytes(c->fd, buffer + first, len - first);
        shutdown(c->fd, SHUT_WR);
        Reply reply = read_until(c->fd, -1, sl_now_ns() + 5000000000ull);
        client_close(c);
        if (reply.len == 0) {
            rejected++;
        } else if (reply.len < 9 || memcmp(reply.bytes, "HTTP/1.1 ", 9) != 0) {
            bad++;
        } else if (memcmp(reply.bytes + 9, "2", 1) == 0) {
            accepted++;
        } else {
            rejected++;
        }
        free(reply.bytes);
        if (sl_unwinding) break;
    }
    return bad;
}
