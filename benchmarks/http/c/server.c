/*
 * The benchmark app in plain C, on epoll, with no framework. See ../README.md. It's the ceiling: what's left after the kernel, on the same
 * one read, one write and a share of epoll_wait per request that Sloppy makes.
 *
 * It's honest about HTTP as far as this load needs, and no further. It finds the end of the head and a Content-Length, and matches the
 * routes by comparing bytes. It doesn't validate the request, refuses a request bigger than its 4 KiB buffer, has no timeouts, and closes
 * a connection whose socket is full instead of waiting for it. Sloppy's server does all of that, so the gap isn't all waste.
 *
 * REUSEPORT=1 sets SO_REUSEPORT, so several copies can share the port. Built with -DWITH_TLS, it does TLS with the files named by TLS_CERT and TLS_KEY, with the
 * same OpenSSL settings as Sloppy's.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifdef WITH_TLS
#include <openssl/err.h>
#include <openssl/ssl.h>
static SSL_CTX *tls_config;
#endif

#define PORT 18086
#define BUFFER 4096

typedef struct Conn {
    int fd;
#ifdef WITH_TLS
    SSL *ssl;
#endif
    size_t len;
    char buf[BUFFER];
} Conn;

/* Sends one response, with the same headers Sloppy sends. False means the connection is finished. */
static bool respond(Conn *c, const char *status, const char *type, const char *body, size_t body_len) {
    static char date[64];
    static time_t date_at;
    time_t now = time(NULL);
    if (now != date_at) {
        struct tm parts;
        gmtime_r(&now, &parts);
        strftime(date, sizeof date, "%a, %d %b %Y %H:%M:%S GMT", &parts);
        date_at = now;
    }
    char out[256 + BUFFER];
    int n = snprintf(out, 256, "HTTP/1.1 %s\r\nDate: %s\r\nContent-Length: %zu\r\nContent-Type: %s\r\n\r\n", status, date, body_len, type);
    memcpy(out + n, body, body_len);
    size_t total = (size_t)n + body_len;
#ifdef WITH_TLS
    return SSL_write(c->ssl, out, (int)total) == (int)total;
#else
    return write(c->fd, out, total) == (ssize_t)total;
#endif
}

#define TEXT "text/plain; charset=utf-8"
#define JSON "application/json"

static bool starts(const char *data, size_t len, const char *with, size_t with_len) { return len >= with_len && memcmp(data, with, with_len) == 0; }
#define STARTS(data, len, text) starts(data, len, text, sizeof text - 1)

/* `POST /work`, as in the other servers, except that a few SKUs don't need a hash table, and C has none to reach for. So this is what C would do, and it's
 * a lower bound on the work. A malformed body isn't handled, as nothing else is here. */
typedef struct Tally {
    const char *sku;
    size_t sku_len;
    long quantity, cents;
} Tally;

static int by_cents_then_sku(const void *a, const void *b) {
    const Tally *x = a, *y = b;
    if (x->cents != y->cents) return x->cents > y->cents ? -1 : 1;
    size_t shared = x->sku_len < y->sku_len ? x->sku_len : y->sku_len;
    int order = memcmp(x->sku, y->sku, shared);
    return order != 0 ? order : (x->sku_len > y->sku_len) - (x->sku_len < y->sku_len);
}

static bool work(Conn *c, const char *body, size_t body_len) {
    unsigned long digest = 2166136261ul;
    for (int pass = 0; pass < 4; pass++) {
        for (size_t i = 0; i < body_len; i++) digest = ((digest ^ (unsigned char)body[i]) * 16777619ul) & 0xFFFFFFFFul;
    }
    Tally tallies[64];
    int count = 0;
    long lines = 0, total = 0;
    const char *at = body, *end = body + body_len;
    while (at < end) {
        const char *line_end = memchr(at, '\n', (size_t)(end - at));
        if (!line_end) line_end = end;
        if (line_end > at) {
            const char *comma = memchr(at, ',', (size_t)(line_end - at));
            if (!comma) return respond(c, "400 Bad Request", TEXT, "Bad Request\n", 12);
            char *rest;
            long quantity = strtol(comma + 1, &rest, 10);
            long cents = strtol(rest + 1, NULL, 10);
            size_t sku_len = (size_t)(comma - at);
            int found = 0;
            while (found < count && (tallies[found].sku_len != sku_len || memcmp(tallies[found].sku, at, sku_len) != 0)) found++;
            if (found == count) {
                if (count == 64) return respond(c, "400 Bad Request", TEXT, "Bad Request\n", 12);
                tallies[count++] = (Tally){at, sku_len, 0, 0};
            }
            tallies[found].quantity += quantity;
            tallies[found].cents += quantity * cents;
            lines++;
            total += quantity * cents;
        }
        at = line_end + 1;
    }
    qsort(tallies, (size_t)count, sizeof *tallies, by_cents_then_sku);
    char out[BUFFER];
    size_t n = (size_t)snprintf(out, sizeof out, "{\"lines\":%ld,\"total\":%ld,\"digest\":%lu,\"items\":[", lines, total, digest);
    for (int i = 0; i < count; i++) {
        n += (size_t)snprintf(out + n, sizeof out - n, "%s{\"sku\":\"%.*s\",\"quantity\":%ld,\"cents\":%ld}", i ? "," : "", (int)tallies[i].sku_len, tallies[i].sku, tallies[i].quantity, tallies[i].cents);
    }
    n += (size_t)snprintf(out + n, sizeof out - n, "]}");
    return respond(c, "200 OK", JSON, out, n);
}

/* Answers one request whose head and body are all here. */
static bool answer(Conn *c, const char *head, size_t head_len, const char *body, size_t body_len) {
    if (STARTS(head, head_len, "GET /plaintext ")) return respond(c, "200 OK", TEXT, "Hello, World!", 13);
    if (STARTS(head, head_len, "GET /json ")) {
        static const char message[] = "{\"message\":\"Hello, World!\"}";
        return respond(c, "200 OK", JSON, message, sizeof message - 1);
    }
    if (STARTS(head, head_len, "GET /users/")) {
        const char *id = head + 11;
        const char *end = memchr(id, ' ', head_len - 11);
        char json[128];
        if (!end || end == id || end - id > 64) return respond(c, "400 Bad Request", TEXT, "Bad Request\n", 12);
        /* Nothing is escaped or decoded, so anything that would need it is refused. */
        for (const char *at = id; at < end; at++) {
            if (*at == '"' || *at == '\\' || *at == '%' || *at == '/' || (unsigned char)*at < 0x20) return respond(c, "400 Bad Request", TEXT, "Bad Request\n", 12);
        }
        int n = snprintf(json, sizeof json, "{\"id\":\"%.*s\"}", (int)(end - id), id);
        return respond(c, "200 OK", JSON, json, (size_t)n);
    }
    if (STARTS(head, head_len, "POST /echo ")) return respond(c, "200 OK", TEXT, body, body_len);
    if (STARTS(head, head_len, "POST /work ")) return work(c, body, body_len);
    return respond(c, "404 Not Found", TEXT, "Not Found\n", 10);
}

/* The value of Content-Length, or 0. */
static size_t content_length(const char *head, size_t head_len) {
    const char *at = head, *end = head + head_len;
    while (at < end) {
        const char *line_end = memmem(at, (size_t)(end - at), "\r\n", 2);
        if (!line_end) break;
        if (line_end - at > 15 && strncasecmp(at, "content-length:", 15) == 0) return strtoull(at + 15, NULL, 10);
        at = line_end + 2;
    }
    return 0;
}

/* Answers everything complete in the buffer. False means the connection is finished. */
static bool answer_what_is_here(Conn *c) {
    size_t pos = 0;
    while (pos < c->len) {
        const char *end = memmem(c->buf + pos, c->len - pos, "\r\n\r\n", 4);
        if (!end) break;
        size_t head_len = (size_t)(end - (c->buf + pos)) + 4;
        size_t body_len = content_length(c->buf + pos, head_len);
        if (head_len + body_len > BUFFER) return false;
        if (c->len - pos < head_len + body_len) break;
        if (!answer(c, c->buf + pos, head_len, c->buf + pos + head_len, body_len)) return false;
        pos += head_len + body_len;
    }
    if (pos == c->len) {
        c->len = 0;
    } else if (pos > 0) {
        memmove(c->buf, c->buf + pos, c->len - pos);
        c->len -= pos;
    } else if (c->len == BUFFER) {
        return false;
    }
    return true;
}

#ifdef WITH_TLS
/* What OpenSSL has already read won't raise another event, so this goes on until it's asked for more. */
static bool on_readable(Conn *c) {
    if (!SSL_is_init_finished(c->ssl)) {
        const int done = SSL_do_handshake(c->ssl);
        if (done != 1) {
            const int why = SSL_get_error(c->ssl, done);
            ERR_clear_error();
            return why == SSL_ERROR_WANT_READ;
        }
    }
    for (;;) {
        const int got = SSL_read(c->ssl, c->buf + c->len, (int)(BUFFER - c->len));
        if (got <= 0) {
            const int why = SSL_get_error(c->ssl, got);
            ERR_clear_error();
            return why == SSL_ERROR_WANT_READ;
        }
        c->len += (size_t)got;
        if (!answer_what_is_here(c)) return false;
    }
}
#else
/* Reads once, and answers what that completes. */
static bool on_readable(Conn *c) {
    ssize_t got = read(c->fd, c->buf + c->len, BUFFER - c->len);
    if (got == 0) return false;
    if (got < 0) return errno == EAGAIN || errno == EINTR;
    c->len += (size_t)got;
    return answer_what_is_here(c);
}
#endif

int main(void) {
    signal(SIGPIPE, SIG_IGN); /* a client leaving in the middle of a response isn't a reason to die */
#ifdef WITH_TLS
    tls_config = SSL_CTX_new(TLS_server_method());
    if (SSL_CTX_use_certificate_chain_file(tls_config, getenv("TLS_CERT")) != 1 || SSL_CTX_use_PrivateKey_file(tls_config, getenv("TLS_KEY"), SSL_FILETYPE_PEM) != 1) {
        fprintf(stderr, "can't read the certificate or key\n");
        return 1;
    }
    SSL_CTX_set_session_cache_mode(tls_config, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_mode(tls_config, SSL_MODE_RELEASE_BUFFERS);
    SSL_CTX_set_read_ahead(tls_config, 1);
#endif
    int listener = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    int on = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    if (getenv("REUSEPORT")) setsockopt(listener, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(PORT)};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0 || listen(listener, 4096) != 0) {
        perror("can't listen");
        return 1;
    }
    int ep = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event event = {.events = EPOLLIN, .data.ptr = NULL};
    epoll_ctl(ep, EPOLL_CTL_ADD, listener, &event);
    struct epoll_event events[256];
    for (;;) {
        int n = epoll_wait(ep, events, 256, -1);
        for (int i = 0; i < n; i++) {
            Conn *c = events[i].data.ptr;
            if (!c) {
                int fd;
                while ((fd = accept4(listener, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC)) >= 0) {
                    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
                    c = malloc(sizeof *c);
                    if (!c) abort();
                    c->fd = fd;
                    c->len = 0;
#ifdef WITH_TLS
                    c->ssl = SSL_new(tls_config);
                    SSL_set_fd(c->ssl, fd);
                    SSL_set_accept_state(c->ssl);
#endif
                    struct epoll_event e = {.events = EPOLLIN, .data.ptr = c};
                    epoll_ctl(ep, EPOLL_CTL_ADD, fd, &e);
                }
            } else if (!on_readable(c)) {
#ifdef WITH_TLS
                SSL_free(c->ssl);
#endif
                close(c->fd);
                free(c);
            }
        }
    }
}
