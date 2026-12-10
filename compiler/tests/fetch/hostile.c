/*
 * A server that's wrong on purpose, for `tests/fetch/test.sh`: what it does is what a request's path asks for, so that a client under test can go through all of it one request at a
 * time. It only ever listens on loopback, and it has a thread for each connection, so one that holds on forever costs nothing.
 *
 *   hostile                 prints `port N` and `blackhole N`, a port where connecting never finishes
 *   hostile cert key        over TLS, which prints only `port N`
 *   hostile make-expired cert key subject-alt-name    writes a certificate that ran out years ago, which `openssl req` won't do
 *
 * A path that isn't listed is a 404, so a mistake in a test can't pass for what it was looking for.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>

static SSL_CTX *tls;

typedef struct Conn {
    int fd;
    SSL *ssl;
    char buf[1 << 17];
    size_t len;
    int served;
} Conn;

static bool out(Conn *c, const void *data, size_t n) {
    if (c->ssl) return n == 0 || SSL_write(c->ssl, data, (int)n) > 0;
    const char *at = data;
    while (n > 0) {
        const ssize_t sent = send(c->fd, at, n, MSG_NOSIGNAL);
        if (sent <= 0) return false;
        at += sent;
        n -= (size_t)sent;
    }
    return true;
}
static bool outs(Conn *c, const char *text) { return out(c, text, strlen(text)); }
static ssize_t in(Conn *c, void *into, size_t room) { return c->ssl ? SSL_read(c->ssl, into, (int)room) : read(c->fd, into, room); }
static void pause_ms(int ms) {
    const struct timespec wait = {ms / 1000, (long)(ms % 1000) * 1000000};
    nanosleep(&wait, NULL);
}

/* Until the other side has gone, which is the longest it could be wanted for. */
static void hold(Conn *c) {
    char junk[4096];
    while (in(c, junk, sizeof junk) > 0) {}
}

#define OK_HEAD "HTTP/1.1 200 OK\r\n"
#define CHUNKED OK_HEAD "Transfer-Encoding: chunked\r\n\r\n"

/* What comes after one of these. */
enum { THEN_KEEP, THEN_CLOSE, THEN_HOLD };

#define FIXED(path, text, then) {path, text, sizeof text - 1, then}
static const struct {
    const char *path, *text;
    size_t len;
    int then;
} FIXED_ANSWERS[] = {
    FIXED("/ok", OK_HEAD "Content-Length: 2\r\n\r\nhi", THEN_KEEP),
    FIXED("/truncated", OK_HEAD "Content-Length: 100\r\n\r\nonly a bit", THEN_CLOSE),
    FIXED("/close-mid-head", OK_HEAD "Content-Le", THEN_CLOSE),
    FIXED("/close-at-once", "", THEN_CLOSE),
    FIXED("/chunk-bad", CHUNKED "zz\r\n", THEN_HOLD),
    FIXED("/chunk-empty-size", CHUNKED "\r\nhi\r\n", THEN_HOLD),
    FIXED("/chunk-overflow", CHUNKED "FFFFFFFFFFFFFFFFFFFF\r\n", THEN_HOLD),
    FIXED("/chunk-wrap", CHUNKED "10000000000000002\r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-negative", CHUNKED "-1\r\n", THEN_HOLD),
    FIXED("/chunk-space", CHUNKED "2 \r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-no-crlf", CHUNKED "2\r\nhiXX3\r\nabc\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-lf", CHUNKED "2\nhi\n0\n\n", THEN_HOLD),
    FIXED("/chunk-only-lf-after", CHUNKED "2\r\nhiX\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-ext-control", CHUNKED "2;a\x01=b\r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-ext-space", CHUNKED "2;a b\r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-ext-no-value", CHUNKED "2;a=\r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-ext-open-quote", CHUNKED "2;a=\"b\r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-ext-quoted", CHUNKED "2;a=\"b \\\"c\";d\r\nhi\r\n0\r\n\r\n", THEN_KEEP),
    FIXED("/chunk-16-digits", CHUNKED "0000000000000002\r\nhi\r\n0\r\n\r\n", THEN_KEEP),
    FIXED("/chunk-17-digits", CHUNKED "00000000000000002\r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-truncated", CHUNKED "5\r\nhe", THEN_CLOSE),
    FIXED("/chunk-no-end", CHUNKED "2\r\nhi\r\n", THEN_CLOSE),
    FIXED("/chunk-no-final-line", CHUNKED "2\r\nhi\r\n0\r\n", THEN_CLOSE),
    FIXED("/chunk-bad-trailer", CHUNKED "0\r\nnot a trailer\r\n\r\n", THEN_HOLD),
    FIXED("/chunk-ok", CHUNKED "2\r\nhi\r\n3;ext=1\r\nyou\r\n0\r\nTrailer: x\r\n\r\n", THEN_KEEP),
    FIXED("/bad-status-word", "HTTP/1.1 abc OK\r\n\r\n", THEN_HOLD),
    FIXED("/bad-status-garbage", "hello there\r\n\r\n", THEN_HOLD),
    FIXED("/bad-status-http2", "HTTP/2.0 200 OK\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/bad-status-http09", "HTTP/0.9 200 OK\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/bad-status-low", "HTTP/1.1 99 Low\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/bad-status-long", "HTTP/1.1 2000 Big\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/bad-status-nospace", "HTTP/1.1200 OK\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/bad-status-control", "HTTP/1.1 200 O\x01K\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/status-no-reason", "HTTP/1.1 204\r\n\r\n", THEN_KEEP),
    FIXED("/bare-lf", "HTTP/1.1 200 OK\nContent-Length: 0\n\n", THEN_HOLD),
    FIXED("/bare-lf-unfinished", "HTTP/1.1 200 OK\n", THEN_HOLD),
    FIXED("/obs-fold", OK_HEAD "X: a\r\n b\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/space-colon", OK_HEAD "X : a\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/empty-name", OK_HEAD ": a\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/no-colon", OK_HEAD "just words\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/ctl-header", OK_HEAD "X: a\x01"
                                 "b\r\nContent-Length: 0\r\n\r\n",
          THEN_HOLD),
    FIXED("/nul-header", OK_HEAD "X: a\0b\r\nContent-Length: 0\r\n\r\n", THEN_HOLD),
    FIXED("/cl-two", OK_HEAD "Content-Length: 2\r\nContent-Length: 3\r\n\r\nhiX", THEN_HOLD),
    FIXED("/cl-te", OK_HEAD "Content-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/cl-neg", OK_HEAD "Content-Length: -1\r\n\r\n", THEN_HOLD),
    FIXED("/cl-plus", OK_HEAD "Content-Length: +2\r\n\r\nhi", THEN_HOLD),
    FIXED("/cl-hex", OK_HEAD "Content-Length: 0x2\r\n\r\nhi", THEN_HOLD),
    FIXED("/cl-list", OK_HEAD "Content-Length: 2, 2\r\n\r\nhi", THEN_HOLD),
    FIXED("/cl-empty", OK_HEAD "Content-Length:\r\n\r\nhi", THEN_HOLD),
    FIXED("/cl-20-digits", OK_HEAD "Content-Length: 99999999999999999999\r\n\r\nhi", THEN_HOLD),
    FIXED("/te-gzip", OK_HEAD "Transfer-Encoding: gzip\r\n\r\nxx", THEN_HOLD),
    FIXED("/te-two", OK_HEAD "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/te-http10", "HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", THEN_HOLD),
    FIXED("/switching", "HTTP/1.1 101 Switching Protocols\r\nUpgrade: anything\r\n\r\n", THEN_HOLD),
    FIXED("/extra-bytes", OK_HEAD "Content-Length: 2\r\n\r\nhiEXTRA", THEN_HOLD),
    FIXED("/pipelined", OK_HEAD "Content-Length: 2\r\n\r\nhi" OK_HEAD "Content-Length: 8\r\n\r\nSMUGGLED", THEN_HOLD),
    FIXED("/no-content-body", "HTTP/1.1 204 No Content\r\n\r\nBODY", THEN_HOLD),
    FIXED("/chunk-then-extra", CHUNKED "0\r\n\r\nEXTRA", THEN_HOLD),
    FIXED("/interim", "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: x\r\n\r\n" OK_HEAD "Content-Length: 2\r\n\r\nok", THEN_KEEP),
    FIXED("/no-length", OK_HEAD "\r\nuntil close", THEN_CLOSE),
    FIXED("/http10", "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nhi", THEN_HOLD),
    FIXED("/http10-keep", "HTTP/1.0 200 OK\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\nhi", THEN_KEEP),
    FIXED("/says-close", OK_HEAD "Connection: Close\r\nContent-Length: 2\r\n\r\nhi", THEN_HOLD),
    FIXED("/invalid-utf8", OK_HEAD "Content-Length: 2\r\n\r\n\xff\xfe", THEN_KEEP),
    FIXED("/big-length", OK_HEAD "Content-Length: 1000000000\r\n\r\n", THEN_HOLD),
    FIXED("/silent", "", THEN_HOLD),
    FIXED("/no-read", "", THEN_HOLD),
    FIXED("/partial-head", OK_HEAD "X:", THEN_HOLD),
    FIXED("/partial-body", OK_HEAD "Content-Length: 10\r\n\r\nabc", THEN_HOLD),
    FIXED("/partial-chunk", CHUNKED "5\r\nab", THEN_HOLD),
    FIXED("/early-answer", "HTTP/1.1 413 Content Too Large\r\nConnection: close\r\nContent-Length: 2\r\n\r\nno", THEN_HOLD),
    FIXED("/two-cookies", OK_HEAD "Set-Cookie: a=1\r\nset-cookie: b=2\r\nContent-Length: 0\r\n\r\n", THEN_KEEP),
};

/* Requests whose paths start with `/close-`, by method, for how many times something was really sent. Only ever a few, and threads can't lose a count this small a test looks at. */
static int count_get, count_post, count_put, count_delete, count_patch;
static int close_rest_seen;
static pthread_mutex_t counts = PTHREAD_MUTEX_INITIALIZER;

static void count(const char *method) {
    pthread_mutex_lock(&counts);
    if (strcmp(method, "GET") == 0) count_get++;
    if (strcmp(method, "POST") == 0) count_post++;
    if (strcmp(method, "PUT") == 0) count_put++;
    if (strcmp(method, "DELETE") == 0) count_delete++;
    if (strcmp(method, "PATCH") == 0) count_patch++;
    pthread_mutex_unlock(&counts);
}

/* Takes one request off the connection: false if it's gone. Its head is left in `head`, without its body, which is only read if `/no-read` and the like aren't asking not to. */
static bool next_request(Conn *c, char *method, char *path, char *head, size_t head_room, size_t *head_len) {
    for (;;) {
        char *end = c->len >= 4 ? memmem(c->buf, c->len, "\r\n\r\n", 4) : NULL;
        if (end) {
            size_t len = (size_t)(end - c->buf) + 4;
            if (len >= head_room) return false;
            memcpy(head, c->buf, len);
            head[len] = 0;
            *head_len = len;
            memmove(c->buf, c->buf + len, c->len - len);
            c->len -= len;
            if (sscanf(head, "%15s %1023s", method, path) != 2) return false;
            path[strcspn(path, "?")] = 0;
            const char *length = strcasestr(head, "\r\nContent-Length:");
            size_t left = length ? strtoull(length + 17, NULL, 10) : 0;
            if (strncmp(path, "/no-read", 8) == 0 || strncmp(path, "/early-answer", 13) == 0) return true;
            while (left > 0) {
                if (c->len == 0) {
                    const ssize_t got = in(c, c->buf, sizeof c->buf);
                    if (got <= 0) return false;
                    c->len = (size_t)got;
                }
                const size_t take = c->len < left ? c->len : left;
                memmove(c->buf, c->buf + take, c->len - take);
                c->len -= take;
                left -= take;
            }
            return true;
        }
        if (c->len == sizeof c->buf) return false;
        const ssize_t got = in(c, c->buf + c->len, sizeof c->buf - c->len);
        if (got <= 0) return false;
        c->len += (size_t)got;
    }
}

static const char *FUZZ_SEEDS[] = {
    OK_HEAD "Content-Length: 5\r\nX-A: b\r\n\r\nhello",
    CHUNKED "5\r\nhello\r\n6;a=b\r\n world\r\n0\r\nT: v\r\n\r\n",
    "HTTP/1.0 200 OK\r\nConnection: keep-alive\r\nContent-Length: 0\r\n\r\n",
    OK_HEAD "\r\nuntil close",
    "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n",
};

/* The same bytes for the same number, as a failure wants repeating. */
static void fuzz_answer(Conn *c, uint64_t n) {
    uint64_t state = n * 0x9E3779B97F4A7C15ull + 1;
    const char *seed = FUZZ_SEEDS[n % (sizeof FUZZ_SEEDS / sizeof *FUZZ_SEEDS)];
    char text[512];
    size_t len = strlen(seed);
    memcpy(text, seed, len);
    const int changes = (int)(n % 7) + 1;
    for (int i = 0; i < changes; i++) {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        const size_t at = state % len;
        switch ((state >> 32) % 4) {
        case 0: text[at] = (char)(state >> 40); break;
        case 1: text[at] = "\r\n:; 0\xff"[(state >> 40) % 7]; break;
        case 2:
            memmove(text + at, text + at + 1, len - at - 1);
            if (len > 1) len--;
            break;
        case 3:
            if (len + 1 < sizeof text) {
                memmove(text + at + 1, text + at, len - at);
                text[at] = (char)(state >> 40);
                len++;
            }
            break;
        }
    }
    out(c, text, len);
}

static void flood(Conn *c, const char *first, const char *each) {
    if (!outs(c, first)) return;
    while (outs(c, each)) {}
}

/* True if the connection should carry on with its next request. */
static bool answer(Conn *c, const char *method, const char *path, const char *head, size_t head_len) {
    for (size_t i = 0; i < sizeof FIXED_ANSWERS / sizeof *FIXED_ANSWERS; i++) {
        if (strcmp(path, FIXED_ANSWERS[i].path) != 0) continue;
        if (!out(c, FIXED_ANSWERS[i].text, FIXED_ANSWERS[i].len)) return false;
        if (FIXED_ANSWERS[i].then == THEN_HOLD) hold(c);
        return FIXED_ANSWERS[i].then == THEN_KEEP;
    }
    char text[1024];
    long long n = 0;
    if (strcmp(path, "/echo-head") == 0 || strcmp(path, "/") == 0) {
        snprintf(text, sizeof text, OK_HEAD "Content-Length: %zu\r\n\r\n", head_len);
        return outs(c, text) && out(c, head, head_len);
    }
    /* The name it was asked for by, with TLS. */
    if (strcmp(path, "/sni") == 0) {
        const char *name = c->ssl ? SSL_get_servername(c->ssl, TLSEXT_NAMETYPE_host_name) : NULL;
        const size_t len = name ? strlen(name) : 0;
        snprintf(text, sizeof text, OK_HEAD "Content-Length: %zu\r\n\r\n", len);
        return outs(c, text) && out(c, name ? name : "", len);
    }
    if (strcmp(path, "/counts") == 0) {
        pthread_mutex_lock(&counts);
        int body = snprintf(text + 128, sizeof text - 128, "GET=%d POST=%d PUT=%d DELETE=%d PATCH=%d", count_get, count_post, count_put, count_delete, count_patch);
        count_get = count_post = count_put = count_delete = count_patch = close_rest_seen = 0;
        pthread_mutex_unlock(&counts);
        char first[128];
        snprintf(first, sizeof first, OK_HEAD "Content-Length: %d\r\n\r\n", body);
        return outs(c, first) && outs(c, text + 128);
    }
    /* Answers the first thing on a connection, and closes on being asked anything else, which from the other side is a kept connection going stale just as it's used. */
    if (strcmp(path, "/close-on-second") == 0) {
        count(method);
        if (c->served > 0) return false;
        return outs(c, strcmp(method, "HEAD") == 0 ? OK_HEAD "Content-Length: 2\r\n\r\n" : OK_HEAD "Content-Length: 2\r\n\r\nhi");
    }
    /* The same, having started to answer. */
    if (strcmp(path, "/close-on-second-partial") == 0) {
        count(method);
        if (c->served > 0) {
            outs(c, OK_HEAD "Content-Le");
            return false;
        }
        return outs(c, OK_HEAD "Content-Length: 2\r\n\r\nhi");
    }
    /* The first ever is answered and all the rest are closed on, whatever connection they're on. */
    if (strcmp(path, "/close-rest") == 0) {
        count(method);
        pthread_mutex_lock(&counts);
        const int seen = close_rest_seen++;
        pthread_mutex_unlock(&counts);
        return seen == 0 && outs(c, OK_HEAD "Content-Length: 2\r\n\r\nhi");
    }
    /* Keeps the connection open and then says it's over, a moment later. */
    if (strcmp(path, "/closes-later") == 0) {
        outs(c, OK_HEAD "Content-Length: 2\r\n\r\nhi");
        pause_ms(50);
        return false;
    }
    if (strcmp(path, "/goodbye-later") == 0) {
        outs(c, OK_HEAD "Content-Length: 2\r\n\r\nhi");
        pause_ms(50);
        if (c->ssl) SSL_shutdown(c->ssl);
        return false;
    }
    if (strcmp(path, "/no-length-goodbye") == 0) {
        outs(c, OK_HEAD "\r\nto the end");
        if (c->ssl) SSL_shutdown(c->ssl);
        return false;
    }
    /* A response nobody would call wrong, then another one nobody asked for, in time for the next request on this connection. */
    if (strcmp(path, "/pipelined-late") == 0) {
        outs(c, OK_HEAD "Content-Length: 5\r\n\r\nfirst");
        pause_ms(100);
        outs(c, OK_HEAD "Content-Length: 8\r\n\r\nSMUGGLED");
        hold(c);
        return false;
    }
    if (strcmp(path, "/reset") == 0) {
        outs(c, OK_HEAD "Content-Length: 10\r\n\r\nabc");
        pause_ms(20);
        struct linger now = {1, 0};
        setsockopt(c->fd, SOL_SOCKET, SO_LINGER, &now, sizeof now);
        return false;
    }
    if (strcmp(path, "/head-giant") == 0) {
        flood(c, OK_HEAD, "X-Junk: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n");
        return false;
    }
    if (strcmp(path, "/head-one-line") == 0) {
        flood(c, OK_HEAD "X-Junk: ", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        return false;
    }
    if (strcmp(path, "/chunk-endless") == 0) {
        flood(c, CHUNKED, "10\r\naaaaaaaaaaaaaaaa\r\n");
        return false;
    }
    if (strcmp(path, "/chunk-ext-giant") == 0) {
        flood(c, CHUNKED "1;", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        return false;
    }
    if (strcmp(path, "/trailer-endless") == 0) {
        flood(c, CHUNKED "0\r\n", "X-Trailer: yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\r\n");
        return false;
    }
    if (strcmp(path, "/no-length-endless") == 0) {
        flood(c, OK_HEAD "\r\n", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        return false;
    }
    if (strcmp(path, "/interim-endless") == 0) {
        while (outs(c, "HTTP/1.1 100 Continue\r\n\r\n")) pause_ms(1);
        return false;
    }
    if (strcmp(path, "/drip") == 0) {
        const char *at = OK_HEAD;
        for (;;) {
            if (!out(c, at++, 1)) return false;
            if (!*at) at = "X: yyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\r\n";
            pause_ms(20);
        }
    }
    if (strcmp(path, "/drip-body") == 0) {
        outs(c, OK_HEAD "Content-Length: 60000\r\n\r\n");
        while (outs(c, "x")) pause_ms(20);
        return false;
    }
    if (sscanf(path, "/length-n/%lld", &n) == 1) {
        snprintf(text, sizeof text, OK_HEAD "Content-Length: %lld\r\n\r\n", n);
        if (!outs(c, text)) return false;
        static char block[65536];
        memset(block, 'x', sizeof block);
        while (n > 0) {
            const size_t now = n < (long long)sizeof block ? (size_t)n : sizeof block;
            if (!out(c, block, now)) return false;
            n -= (long long)now;
        }
        return true;
    }
    /* Too big to come in with the head, so what's past it is still in the socket when the body's been read. */
    if (sscanf(path, "/length-extra/%lld", &n) == 1) {
        snprintf(text, sizeof text, OK_HEAD "Content-Length: %lld\r\n\r\n", n);
        char *all = malloc((size_t)n + 5);
        memset(all, 'x', (size_t)n);
        memcpy(all + n, "EXTRA", 5);
        const bool sent = outs(c, text) && out(c, all, (size_t)n + 5);
        free(all);
        if (sent) hold(c);
        return false;
    }
    if (sscanf(path, "/chunked-n/%lld", &n) == 1) {
        if (!outs(c, CHUNKED)) return false;
        static char block[4096];
        memset(block, 'x', sizeof block);
        while (n > 0) {
            const size_t now = n < (long long)sizeof block ? (size_t)n : sizeof block;
            snprintf(text, sizeof text, "%zx\r\n", now);
            if (!outs(c, text) || !out(c, block, now) || !outs(c, "\r\n")) return false;
            n -= (long long)now;
        }
        return outs(c, "0\r\n\r\n");
    }
    /* All in one call, which keeps the socket full for as long as it lasts, however fast it's read. */
    if (sscanf(path, "/bulk/%lld", &n) == 1) {
        char *all = malloc((size_t)n);
        memset(all, 'x', (size_t)n);
        if (outs(c, OK_HEAD "\r\n") && out(c, all, (size_t)n) && c->ssl) SSL_shutdown(c->ssl);
        free(all);
        return false;
    }
    /* A head and a body of that length in one call, so they arrive together however busy the machine is. */
    if (sscanf(path, "/length-bulk/%lld", &n) == 1) {
        char *all = malloc((size_t)n + 128);
        const int head = sprintf(all, OK_HEAD "Content-Length: %lld\r\n\r\n", n);
        memset(all + head, 'x', (size_t)n);
        const bool sent = out(c, all, (size_t)head + (size_t)n);
        free(all);
        return sent;
    }
    /* The same in chunks of 1000 bytes, of the alphabet over and over, so a chunk's framing taken out in the wrong place shows. */
    if (sscanf(path, "/bulk-chunked/%lld", &n) == 1) {
        char *all = malloc((size_t)n + (size_t)n / 1000 * 16 + 64);
        size_t len = 0;
        for (long long at = 0; at < n; at += 1000) {
            const long long now = n - at < 1000 ? n - at : 1000;
            len += (size_t)sprintf(all + len, "%llx\r\n", now);
            for (long long i = 0; i < now; i++) all[len++] = (char)('a' + (at + i) % 26);
            len += (size_t)sprintf(all + len, "\r\n");
        }
        len += (size_t)sprintf(all + len, "0\r\n\r\n");
        const bool sent = outs(c, CHUNKED) && out(c, all, len);
        free(all);
        return sent;
    }
    /* Chunks of a byte, each with an extension of 4000 more, which as framing goes is far more than its data allows for. */
    if (strcmp(path, "/chunk-ext-flood") == 0) {
        static char one[4100];
        memset(one, 'a', sizeof one);
        memcpy(one, "1;a=", 4);
        memcpy(one + 4004, "\r\nx\r\n", 5);
        if (!outs(c, CHUNKED)) return false;
        for (int i = 0; i < 8; i++) {
            if (!out(c, one, 4009)) return false;
        }
        return outs(c, "0\r\n\r\n");
    }
    /* A head of N header lines, `Content-Length` among them. */
    if (sscanf(path, "/many-headers/%lld", &n) == 1) {
        if (!outs(c, OK_HEAD)) return false;
        for (long long i = 1; i < n; i++) {
            snprintf(text, sizeof text, "X-%lld: %lld\r\n", i, i);
            if (!outs(c, text)) return false;
        }
        return outs(c, "Content-Length: 2\r\n\r\nhi");
    }
    if (sscanf(path, "/no-length-n/%lld", &n) == 1) {
        if (!outs(c, OK_HEAD "\r\n")) return false;
        /* In blocks, as a byte at a time was a million writes, and a million TLS records, for the biggest: a second against curl, and past the client's
         * 30 s under ASan on a busy machine. */
        static char block[16384];
        memset(block, 'x', sizeof block);
        while (n > 0) {
            const size_t now = n < (long long)sizeof block ? (size_t)n : sizeof block;
            if (!out(c, block, now)) break;
            n -= (long long)now;
        }
        if (c->ssl) SSL_shutdown(c->ssl);
        return false;
    }
    /* A head of exactly that many bytes, through its blank line. */
    if (sscanf(path, "/head-exact/%lld", &n) == 1) {
        const char *start = OK_HEAD "Content-Length: 0\r\nX: ";
        long long pad = n - (long long)strlen(start) - 4;
        if (pad < 0 || !outs(c, start)) return false;
        while (pad-- > 0) {
            if (!out(c, "y", 1)) return false;
        }
        return outs(c, "\r\n\r\n");
    }
    if (sscanf(path, "/fuzz/%lld", &n) == 1) {
        fuzz_answer(c, (uint64_t)n);
        return false;
    }
    outs(c, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
    return true;
}

static void *serve(void *arg) {
    Conn *c = arg;
    bool usable = true;
    if (tls) {
        c->ssl = SSL_new(tls);
        SSL_set_fd(c->ssl, c->fd);
        usable = SSL_accept(c->ssl) == 1;
    }
    char method[16], path[1024], head[1 << 16];
    size_t head_len = 0;
    while (usable && next_request(c, method, path, head, sizeof head, &head_len)) {
        usable = answer(c, method, path, head, head_len);
        c->served++;
    }
    /* Going without a word, which over TLS is what a connection being cut looks like. */
    if (c->ssl) SSL_free(c->ssl);
    close(c->fd);
    free(c);
    return NULL;
}

static int listening(int backlog) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    const int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof address) != 0 || listen(fd, backlog) != 0) {
        perror("can't listen");
        exit(1);
    }
    return fd;
}

static int port_of(int fd) {
    struct sockaddr_in address;
    socklen_t size = sizeof address;
    getsockname(fd, (struct sockaddr *)&address, &size);
    return ntohs(address.sin_port);
}

/* A queue that's full, so that the kernel drops what else comes and connecting takes as long as it's given. */
static void blackhole(void) {
    const int fd = listening(0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons((uint16_t)port_of(fd))};
    for (int i = 0; i < 8; i++) {
        const int filler = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
        (void)!connect(filler, (struct sockaddr *)&address, sizeof address);
        pause_ms(5);
    }
    printf("blackhole %d\n", port_of(fd));
}

static int make_expired(const char *cert_path, const char *key_path, const char *alt_names) {
    EVP_PKEY *key = EVP_EC_gen("P-256");
    X509 *cert = X509_new();
    X509_set_version(cert, 2);
    ASN1_INTEGER_set(X509_get_serialNumber(cert), 2);
    /* From ten years ago until a day after that. */
    X509_gmtime_adj(X509_getm_notBefore(cert), -10l * 365 * 24 * 3600);
    X509_gmtime_adj(X509_getm_notAfter(cert), -10l * 365 * 24 * 3600 + 24 * 3600);
    X509_set_pubkey(cert, key);
    X509_NAME *name = X509_get_subject_name(cert);
    X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)"localhost", -1, -1, 0);
    X509_set_issuer_name(cert, name);
    X509V3_CTX context;
    X509V3_set_ctx_nodb(&context);
    X509V3_set_ctx(&context, cert, cert, NULL, NULL, 0);
    X509_EXTENSION *alt = X509V3_EXT_conf_nid(NULL, &context, NID_subject_alt_name, alt_names);
    X509_EXTENSION *ca = X509V3_EXT_conf_nid(NULL, &context, NID_basic_constraints, "critical,CA:TRUE");
    X509_add_ext(cert, alt, -1);
    X509_add_ext(cert, ca, -1);
    X509_sign(cert, key, EVP_sha256());
    FILE *out_cert = fopen(cert_path, "w"), *out_key = fopen(key_path, "w");
    if (!out_cert || !out_key || !PEM_write_X509(out_cert, cert) || !PEM_write_PrivateKey(out_key, key, NULL, NULL, 0, NULL, NULL)) return 1;
    fclose(out_cert);
    fclose(out_key);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 5 && strcmp(argv[1], "make-expired") == 0) return make_expired(argv[2], argv[3], argv[4]);
    signal(SIGPIPE, SIG_IGN);
    if (argc == 3) {
        tls = SSL_CTX_new(TLS_server_method());
        if (SSL_CTX_use_certificate_chain_file(tls, argv[1]) != 1 || SSL_CTX_use_PrivateKey_file(tls, argv[2], SSL_FILETYPE_PEM) != 1) {
            ERR_print_errors_fp(stderr);
            return 1;
        }
    }
    const int server = listening(128);
    /* The blackhole's line first, as test.sh reads every line once it sees `port`, and musl writes the first line at once, before it knows stdout is a file. */
    if (!tls) blackhole();
    printf("port %d\n", port_of(server));
    fflush(stdout);
    for (;;) {
        const int fd = accept(server, NULL, NULL);
        if (fd < 0) continue;
        Conn *c = calloc(1, sizeof *c);
        c->fd = fd;
        pthread_t thread;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&thread, &attr, serve, c) != 0) {
            close(fd);
            free(c);
        }
        pthread_attr_destroy(&attr);
    }
}
