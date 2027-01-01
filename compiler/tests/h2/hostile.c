/*
 * A client that breaks HTTP/2's rules, or uses them to hold a server: one connection each, to tests/h2/server.slop's plain port. It says what the server did, as one
 * line, which tests/h2/test.sh compares:
 *
 *   hostile PORT WHAT
 *
 * `goaway CODE` is the server ending the connection, `reset CODE` it resetting the stream asked about, `status N` an answer, `closed` the connection going with
 * neither, and `quiet` nothing at all for 15 seconds. `fuzz PORT SEED ROUNDS` instead sends that many connections' worth of frames that are mostly right, each
 * changed a little, and says how they ended.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "h2.h"
#include "hpack.h"

static int port;
static HpackEncoder encoder;
static HpackDecoder decoder;

static int dial(void) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, "127.0.0.1", &to.sin_addr);
    if (connect(fd, (struct sockaddr *)&to, sizeof to) != 0) {
        perror("connect");
        exit(2);
    }
    const int on = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    sl_hpack_encoder_free(&encoder);
    sl_hpack_decoder_free(&decoder);
    sl_hpack_encoder_init(&encoder, 4096);
    sl_hpack_decoder_init(&decoder, 4096);
    return fd;
}

/* All of it, or false once the server's closed: what it said by then is still there to read. */
static bool send_all(int fd, const void *data, size_t len) {
    const char *at = data;
    while (len > 0) {
        const ssize_t n = send(fd, at, len, MSG_NOSIGNAL);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        at += n;
        len -= (size_t)n;
    }
    return true;
}

static bool frame(int fd, uint8_t type, uint8_t flags, uint32_t stream, const void *payload, size_t len) {
    uint8_t head[H2_FRAME_HEAD];
    sl_h2_write_head(head, (uint32_t)len, type, flags, stream);
    return send_all(fd, head, sizeof head) && (len == 0 || send_all(fd, payload, len));
}

static bool u32_frame(int fd, uint8_t type, uint32_t stream, uint32_t value) {
    const uint8_t p[4] = {(uint8_t)(value >> 24), (uint8_t)(value >> 16), (uint8_t)(value >> 8), (uint8_t)value};
    return frame(fd, type, 0, stream, p, 4);
}

static bool start(int fd, uint32_t window) {
    uint8_t settings[12];
    size_t n = sl_h2_write_setting(settings, H2_SET_ENABLE_PUSH, 0);
    if (window != H2_DEFAULT_WINDOW) n += sl_h2_write_setting(settings + n, H2_SET_WINDOW, window);
    return send_all(fd, H2_PREFACE, H2_PREFACE_LEN) && frame(fd, H2_SETTINGS, 0, 0, settings, n);
}

/* A request's header block, with `extra` bytes of one more header to make it as big as wanted. */
static size_t request_block(uint8_t *out, const char *method, const char *path, size_t extra) {
    size_t n = sl_hpack_encode(&encoder, out, ":method", 7, method, strlen(method), HPACK_INDEXED);
    n += sl_hpack_encode(&encoder, out + n, ":scheme", 7, "http", 4, HPACK_INDEXED);
    n += sl_hpack_encode(&encoder, out + n, ":authority", 10, "localhost", 9, HPACK_INDEXED);
    n += sl_hpack_encode(&encoder, out + n, ":path", 5, path, strlen(path), HPACK_PLAIN);
    if (extra) {
        char *value = malloc(extra);
        memset(value, 'v', extra);
        n += sl_hpack_encode(&encoder, out + n, "x-padding", 9, value, extra, HPACK_PLAIN);
        free(value);
    }
    return n;
}

static bool request(int fd, uint32_t stream, const char *method, const char *path, bool ends) {
    uint8_t block[1024];
    const size_t n = request_block(block, method, path, 0);
    return frame(fd, H2_HEADERS, (uint8_t)(H2_END_HEADERS | (ends ? H2_END_STREAM : 0)), stream, block, n);
}

/* `len` bytes of a body in DATA frames, and with `ends` its end after them. */
static bool data(int fd, uint32_t stream, size_t len, bool ends) {
    static uint8_t piece[16384];
    memset(piece, 'd', sizeof piece);
    for (size_t at = 0; at < len; at += sizeof piece) {
        if (!frame(fd, H2_DATA, 0, stream, piece, len - at < sizeof piece ? len - at : sizeof piece)) return false;
    }
    return !ends || frame(fd, H2_DATA, H2_END_STREAM, stream, NULL, 0);
}

/* What the server says, a frame at a time, for up to `seconds`. */
typedef struct Heard {
    int goaway, reset, status, closed;
    uint32_t reset_stream;
    int resets, statuses;
    char why[200];
} Heard;

static int status_of;
static void on_field(void *arg, const char *name, size_t name_len, const char *value, size_t value_len) {
    (void)arg;
    if (name_len == 7 && memcmp(name, ":status", 7) == 0) status_of = atoi(value);
    (void)value_len;
}

static char in[1 << 20];
static size_t in_len;

/* Reads until the server goes, says GOAWAY, or `until` says what's wanted has come, acknowledging its SETTINGS and answering nothing else. */
static Heard listen_for(int fd, int seconds, bool (*until)(const Heard *, void *), void *arg) {
    Heard h = {.goaway = -1, .reset = -1, .status = -1};
    in_len = 0;
    const time_t end = time(NULL) + seconds;
    for (;;) {
        for (;;) {
            H2Frame f;
            uint32_t code;
            const char *why;
            const int64_t size = sl_h2_next_frame((uint8_t *)in, in_len, 1 << 20, &f, &code, &why);
            if (size <= 0) break;
            const uint8_t *p = (uint8_t *)in + H2_FRAME_HEAD;
            if (f.type == H2_SETTINGS && !(f.flags & H2_ACK)) (void)frame(fd, H2_SETTINGS, H2_ACK, 0, NULL, 0);
            if (f.type == H2_GOAWAY) {
                h.goaway = (int)((uint32_t)p[4] << 24 | (uint32_t)p[5] << 16 | (uint32_t)p[6] << 8 | p[7]);
                snprintf(h.why, sizeof h.why, "%.*s", (int)(f.length - 8), (const char *)p + 8);
            }
            if (f.type == H2_RST_STREAM) {
                h.reset = (int)((uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]);
                h.reset_stream = f.stream;
                h.resets++;
            }
            if (f.type == H2_HEADERS) {
                const uint8_t *content;
                size_t len;
                status_of = -1;
                if (sl_h2_frame_content(&f, p, &content, &len, &why) && !sl_hpack_decode(&decoder, content, len, on_field, NULL) && status_of > 0) {
                    h.status = status_of;
                    h.statuses++;
                }
            }
            memmove(in, in + size, in_len - (size_t)size);
            in_len -= (size_t)size;
            if (f.type == H2_GOAWAY) return h;
        }
        if (until && until(&h, arg)) return h;
        const time_t now = time(NULL);
        if (now >= end) return h;
        struct pollfd p = {fd, POLLIN, 0};
        if (poll(&p, 1, (int)(end - now) * 1000) <= 0) return h;
        const ssize_t got = recv(fd, in + in_len, sizeof in - in_len, 0);
        if (got <= 0) {
            h.closed = 1;
            return h;
        }
        in_len += (size_t)got;
    }
}

static void say(const Heard *h) {
    if (h->goaway >= 0) {
        printf("goaway %s (%s)\n", sl_h2_error_name((uint32_t)h->goaway), h->why);
    } else if (h->status >= 0) {
        printf("status %d\n", h->status);
    } else if (h->reset >= 0) {
        printf("reset %s\n", sl_h2_error_name((uint32_t)h->reset));
    } else if (h->closed) {
        printf("closed\n");
    } else {
        printf("quiet\n");
    }
}

static bool has_status(const Heard *h, void *arg) {
    (void)arg;
    return h->status >= 0 || h->reset >= 0;
}

static bool has_statuses(const Heard *h, void *arg) { return h->statuses + h->resets >= *(int *)arg; }

/* Floods with one kind of frame, not reading any of the answers. */
static void flood(int fd, uint8_t type, uint8_t flags, uint32_t stream, const void *payload, size_t len, int times) {
    for (int i = 0; i < times; i++) {
        if (!frame(fd, type, flags, stream, payload, len)) break;
    }
}

static uint64_t seed = 88172645463325252ull;
static uint64_t next(void) {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

/* A connection's worth of frames that are mostly right, some changed a little. */
static void fuzz_one(void) {
    const int fd = dial();
    struct timeval wait = {0, 300000};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, sizeof wait);
    uint8_t out[1 << 16];
    size_t n = 0;
    memcpy(out, H2_PREFACE, H2_PREFACE_LEN);
    n = H2_PREFACE_LEN;
    const int frames = 1 + (int)(next() % 12);
    uint32_t stream = 1;
    for (int i = 0; i < frames && n < sizeof out - 4096; i++) {
        uint8_t payload[2048];
        size_t len = 0;
        uint8_t type = 0, flags = 0;
        uint32_t id = 0;
        switch (i == 0 ? 0 : next() % 10) {
        case 0:
            type = H2_SETTINGS;
            len = sl_h2_write_setting(payload, (uint16_t)(1 + next() % 7), (uint32_t)(next() % 3 == 0 ? next() : next() % 70000));
            break;
        case 1:
        case 2:
            type = H2_HEADERS;
            flags = (uint8_t)(H2_END_HEADERS | (next() % 2 ? H2_END_STREAM : 0));
            id = stream;
            stream += 2;
            len = request_block(payload, next() % 3 ? "GET" : "POST", next() % 2 ? "/" : "/echo", next() % 4 == 0 ? next() % 300 : 0);
            break;
        case 3:
            type = H2_DATA;
            flags = next() % 2 ? H2_END_STREAM : 0;
            id = stream > 1 ? stream - 2 : 1;
            len = next() % 300;
            memset(payload, 'd', len);
            break;
        case 4:
            type = H2_WINDOW_UPDATE;
            id = next() % 2 ? 0 : stream - 2;
            len = 4;
            payload[0] = (uint8_t)(next() % 2 ? 0x7f : 0);
            payload[1] = (uint8_t)next(), payload[2] = (uint8_t)next(), payload[3] = (uint8_t)next();
            break;
        case 5:
            type = H2_RST_STREAM;
            id = stream > 1 ? stream - 2 : 1;
            len = 4;
            memset(payload, 0, 4);
            payload[3] = (uint8_t)(next() % 14);
            break;
        case 6:
            type = H2_PING;
            len = 8;
            memset(payload, 'p', 8);
            break;
        case 7:
            type = H2_CONTINUATION;
            id = stream > 1 ? stream - 2 : 1;
            flags = next() % 2 ? H2_END_HEADERS : 0;
            len = next() % 100;
            for (size_t k = 0; k < len; k++) payload[k] = (uint8_t)next();
            break;
        case 8:
            type = (uint8_t)(next() % 12);
            id = (uint32_t)(next() % 8);
            flags = (uint8_t)next();
            len = next() % 64;
            for (size_t k = 0; k < len; k++) payload[k] = (uint8_t)next();
            break;
        default:
            type = H2_PRIORITY;
            id = stream;
            len = 5;
            memset(payload, 0, 5);
            break;
        }
        sl_h2_write_head(out + n, (uint32_t)len, type, flags, id);
        memcpy(out + n + H2_FRAME_HEAD, payload, len);
        const size_t start = n;
        n += H2_FRAME_HEAD + len;
        /* Then a few bytes of it changed, anywhere but the preface. */
        if (next() % 3 == 0) {
            const int changes = 1 + (int)(next() % 3);
            for (int k = 0; k < changes; k++) out[start + next() % (n - start)] ^= (uint8_t)(1u << (next() % 8));
        }
        if (next() % 5 == 0 && n > start + 1) n -= next() % (n - start); /* cut short */
    }
    (void)send_all(fd, out, n);
    /* Whatever it says, until it's quiet for a moment. */
    struct pollfd p = {fd, POLLIN, 0};
    static char sink[65536];
    while (poll(&p, 1, 100) > 0 && recv(fd, sink, sizeof sink, 0) > 0) {}
    close(fd);
}

static long ms_since(const struct timespec *from) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (now.tv_sec - from->tv_sec) * 1000 + (now.tv_nsec - from->tv_nsec) / 1000000;
}

/*
 * A body as fast as the windows let it go, to a route that waits `first` ms before it reads any and then reads slowly: how much went before the stream's
 * window was first given back, how long that took, and what came back, as `held at N for M ms, status S, B back`. What it reads back is given back at once.
 */
static void slow_reader(const char *path, size_t total) {
    const int fd = dial();
    start(fd, H2_DEFAULT_WINDOW);
    H2Settings peer;
    sl_h2_settings_default(&peer);
    int64_t conn_window = H2_DEFAULT_WINDOW, stream_window = H2_DEFAULT_WINDOW;
    bool seen = false, ended = false, updated = false;
    size_t sent = 0, held = 0, back = 0;
    long held_ms = -1;
    int status = -1;
    struct timespec began;
    for (;;) {
        for (;;) {
            H2Frame f;
            uint32_t code;
            const char *why;
            const int64_t size = sl_h2_next_frame((uint8_t *)in, in_len, 1 << 20, &f, &code, &why);
            if (size <= 0) break;
            const uint8_t *p = (uint8_t *)in + H2_FRAME_HEAD;
            if (f.type == H2_SETTINGS && !(f.flags & H2_ACK)) {
                const uint32_t before = peer.window;
                (void)sl_h2_read_settings(p, f.length, &peer, &why);
                stream_window += (int64_t)peer.window - before;
                (void)frame(fd, H2_SETTINGS, H2_ACK, 0, NULL, 0);
                if (!seen) {
                    seen = true;
                    clock_gettime(CLOCK_MONOTONIC, &began);
                    (void)request(fd, 1, "POST", path, false);
                }
            } else if (f.type == H2_WINDOW_UPDATE) {
                const int64_t more = ((int64_t)p[0] << 24 | (int64_t)p[1] << 16 | (int64_t)p[2] << 8 | p[3]) & 0x7fffffff;
                if (f.stream == 0) {
                    conn_window += more;
                } else {
                    stream_window += more;
                    if (!updated) {
                        updated = true;
                        held = sent;
                        held_ms = ms_since(&began);
                    }
                }
            } else if (f.type == H2_HEADERS) {
                const uint8_t *content;
                size_t len;
                status_of = -1;
                if (sl_h2_frame_content(&f, p, &content, &len, &why) && !sl_hpack_decode(&decoder, content, len, on_field, NULL) && status_of > 0) status = status_of;
                if (f.flags & H2_END_STREAM) ended = true;
            } else if (f.type == H2_DATA) {
                back += f.length;
                if (f.length) {
                    (void)u32_frame(fd, H2_WINDOW_UPDATE, 0, f.length);
                    (void)u32_frame(fd, H2_WINDOW_UPDATE, 1, f.length);
                }
                if (f.flags & H2_END_STREAM) ended = true;
            } else if (f.type == H2_RST_STREAM || f.type == H2_GOAWAY) {
                printf("%s %s\n", f.type == H2_GOAWAY ? "goaway" : "reset", sl_h2_error_name((uint32_t)p[f.type == H2_GOAWAY ? 7 : 3]));
                return;
            }
            memmove(in, in + size, in_len - (size_t)size);
            in_len -= (size_t)size;
        }
        if (ended) break;
        while (seen && sent < total && conn_window > 0 && stream_window > 0) {
            static uint8_t piece[16384];
            size_t n = total - sent < sizeof piece ? total - sent : sizeof piece;
            if ((int64_t)n > conn_window) n = (size_t)conn_window;
            if ((int64_t)n > stream_window) n = (size_t)stream_window;
            memset(piece, 'a' + (int)(sent / 16384 % 26), n);
            if (!frame(fd, H2_DATA, sent + n == total ? H2_END_STREAM : 0, 1, piece, n)) break;
            sent += n;
            conn_window -= (int64_t)n;
            stream_window -= (int64_t)n;
        }
        struct pollfd w = {fd, POLLIN, 0};
        if (poll(&w, 1, 30000) <= 0) {
            printf("quiet, with %zu sent\n", sent);
            return;
        }
        const ssize_t got = recv(fd, in + in_len, sizeof in - in_len, 0);
        if (got <= 0) {
            printf("closed, with %zu sent\n", sent);
            return;
        }
        in_len += (size_t)got;
    }
    printf("held at %zu for %ld ms, status %d, %zu back\n", held, held_ms, status, back);
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: hostile PORT WHAT\n");
        return 2;
    }
    port = atoi(argv[1]);
    const char *what = argv[2];
    sl_hpack_encoder_init(&encoder, 4096);
    sl_hpack_decoder_init(&decoder, 4096);
    setvbuf(stdout, NULL, _IOLBF, 0);

    if (strcmp(what, "slow-reader") == 0) {
        slow_reader("/pieces?first=600&ms=5", 2097152);
        return 0;
    }
    if (strcmp(what, "reset-body") == 0) {
        /* Part of a body, then a reset with no END_STREAM before it, which node's `close` sends: the handler reading it hears it was cut short. */
        const int fd = dial();
        static uint8_t piece[16384];
        memset(piece, 'r', sizeof piece);
        bool sent = start(fd, H2_DEFAULT_WINDOW) && request(fd, 1, "POST", "/pieces?ms=10", false);
        for (int i = 0; sent && i < 3; i++) sent = frame(fd, H2_DATA, 0, 1, piece, sizeof piece);
        usleep(300000);
        sent = sent && u32_frame(fd, H2_RST_STREAM, 1, H2_CANCEL);
        usleep(300000);
        printf(sent ? "reset sent\n" : "closed\n");
        close(fd);
        return 0;
    }
    if (strcmp(what, "budget") == 0) {
        /* Against a server whose MAX_HELD is 300000, over three connections: the first holds 200000 bytes of a body and waits, so the second, whose body would
         * take what's held past that, gets a 503, the third, which fits, is answered, and then the first is reset. Each connection has HPACK tables of its own,
         * and this has one encoder, so nothing but DATA and RST_STREAM goes on the first once the others are open. */
        const int a = dial();
        bool sent = start(a, H2_DEFAULT_WINDOW) && request(a, 1, "POST", "/hold?ms=10", false) && data(a, 1, 200000, false);
        (void)listen_for(a, 1, NULL, NULL);
        const int b = dial();
        sent = sent && start(b, H2_DEFAULT_WINDOW) && request(b, 1, "POST", "/echo", false) && data(b, 1, 150000, true);
        const Heard over = listen_for(b, 15, has_status, NULL);
        close(b);
        usleep(200000);
        const int c = dial();
        sent = sent && start(c, H2_DEFAULT_WINDOW) && request(c, 1, "POST", "/echo", false) && data(c, 1, 50000, true);
        const Heard fits = listen_for(c, 15, has_status, NULL);
        sent = sent && u32_frame(a, H2_RST_STREAM, 1, H2_CANCEL);
        usleep(200000);
        printf(sent ? "status %d then %d\n" : "closed\n", over.status, fits.status);
        close(a);
        close(c);
        return 0;
    }
    if (strcmp(what, "cut-body") == 0) {
        /* Part of a body, then the connection closed with no reset or GOAWAY. */
        const int fd = dial();
        const bool sent = start(fd, H2_DEFAULT_WINDOW) && request(fd, 1, "POST", "/echo", false) && data(fd, 1, 100000, false);
        usleep(300000);
        printf(sent ? "cut\n" : "closed\n");
        close(fd);
        return 0;
    }
    if (strcmp(what, "fuzz") == 0) {
        seed ^= (uint64_t)atoll(argv[3]);
        const int rounds = atoi(argv[4]);
        for (int i = 0; i < rounds; i++) fuzz_one();
        printf("fuzzed %d connections\n", rounds);
        return 0;
    }

    const int fd = dial();
    Heard h;
    if (strcmp(what, "settings-flood") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        const uint8_t one[6] = {0, H2_SET_ENABLE_PUSH, 0, 0, 0, 0};
        flood(fd, H2_SETTINGS, 0, 0, one, 6, 200000);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "ping-flood") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        flood(fd, H2_PING, 0, 0, "12345678", 8, 200000);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "empty-data-flood") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/echo", false);
        flood(fd, H2_DATA, 0, 1, NULL, 0, 200000);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "priority-flood") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        const uint8_t p[5] = {0, 0, 0, 0, 16};
        flood(fd, H2_PRIORITY, 0, 3, p, 5, 200000);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "continuation-flood") == 0) {
        /* A header block that never ends, a kilobyte at a time. */
        start(fd, H2_DEFAULT_WINDOW);
        uint8_t block[1024];
        const size_t n = request_block(block, "GET", "/", 0);
        frame(fd, H2_HEADERS, 0, 1, block, n);
        uint8_t junk[1024];
        memset(junk, 0x40, sizeof junk);
        flood(fd, H2_CONTINUATION, 0, 1, junk, sizeof junk, 100000);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "empty-continuation-flood") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        uint8_t block[1024];
        const size_t n = request_block(block, "GET", "/", 0);
        frame(fd, H2_HEADERS, 0, 1, block, n);
        flood(fd, H2_CONTINUATION, 0, 1, NULL, 0, 100000);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "rapid-reset") == 0) {
        /* Each stream asks for something slow and is reset at once, which makes room for the next, CVE-2023-44487. */
        start(fd, H2_DEFAULT_WINDOW);
        for (uint32_t id = 1; id < 2 * 20000; id += 2) {
            if (!request(fd, id, "GET", "/slow?ms=3000", true) || !u32_frame(fd, H2_RST_STREAM, id, H2_CANCEL)) break;
            if (id % 200 == 1) usleep(1000); /* so some are handed out before they're reset */
        }
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "too-many-streams") == 0) {
        /* Past what SETTINGS said: refused, and the rest answered. */
        start(fd, H2_DEFAULT_WINDOW);
        for (uint32_t id = 1; id <= 2 * 120; id += 2) request(fd, id, "GET", "/slow?ms=500", true);
        int want = 120;
        h = listen_for(fd, 15, has_statuses, &want);
        printf("%d answered, %d refused, ", h.statuses, h.resets);
        h.status = h.reset = -1;
        if (h.resets > 0 && h.statuses + h.resets == 120 && h.goaway < 0) printf("as it should\n");
        else say(&h);
        close(fd);
        return 0;
    } else if (strcmp(what, "big-headers") == 0) {
        /* A header list past maxHead, in a HEADERS and CONTINUATIONs: a 431 for that stream, and the connection goes on. */
        start(fd, H2_DEFAULT_WINDOW);
        static uint8_t block[1 << 16];
        const size_t n = request_block(block, "GET", "/", 30000);
        size_t at = 0;
        while (at < n) {
            const size_t piece = n - at < 16384 ? n - at : 16384;
            frame(fd, at == 0 ? H2_HEADERS : H2_CONTINUATION, (uint8_t)((at + piece == n ? H2_END_HEADERS : 0) | (at == 0 ? H2_END_STREAM : 0)), 1, block + at, piece);
            at += piece;
        }
        h = listen_for(fd, 15, has_status, NULL);
        const int first = h.status;
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
        printf("status %d then %d\n", first, h.status);
        close(fd);
        return 0;
    } else if (strcmp(what, "zero-window") == 0) {
        /* No window to send in, ever: the stream's reset once nothing has moved for readTimeout, rather than kept. */
        start(fd, 0);
        request(fd, 1, "GET", "/big?n=100000", true);
        h = listen_for(fd, 30, has_status, NULL);
        if (h.status >= 0) h = listen_for(fd, 30, has_status, NULL);
    } else if (strcmp(what, "slow-headers") == 0) {
        /* A header block begun and never finished, after the server's SETTINGS are acknowledged, as nothing else can come in the middle of one. */
        start(fd, H2_DEFAULT_WINDOW);
        (void)listen_for(fd, 1, NULL, NULL);
        uint8_t block[1024];
        const size_t n = request_block(block, "GET", "/", 0);
        frame(fd, H2_HEADERS, 0, 1, block, n / 2);
        h = listen_for(fd, 30, NULL, NULL);
    } else if (strcmp(what, "slow-body") == 0) {
        /* A body begun and never finished: a 408. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/echo", false);
        frame(fd, H2_DATA, 0, 1, "abc", 3);
        h = listen_for(fd, 30, has_status, NULL);
    } else if (strcmp(what, "no-settings-ack") == 0) {
        /* Its own SETTINGS, but never an acknowledgement of the server's. */
        send_all(fd, H2_PREFACE, H2_PREFACE_LEN);
        frame(fd, H2_SETTINGS, 0, 0, NULL, 0);
        h = (Heard){.goaway = -1, .reset = -1, .status = -1};
        /* Reads without answering anything. */
        char buf[4096];
        struct timeval wait = {30, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof wait);
        size_t have = 0;
        static char all[65536];
        ssize_t got;
        while ((got = recv(fd, buf, sizeof buf, 0)) > 0 && have + (size_t)got < sizeof all) {
            memcpy(all + have, buf, (size_t)got);
            have += (size_t)got;
        }
        for (size_t at = 0; at + H2_FRAME_HEAD <= have;) {
            H2Frame f;
            uint32_t code;
            const char *why;
            const int64_t size = sl_h2_next_frame((uint8_t *)all + at, have - at, 1 << 20, &f, &code, &why);
            if (size <= 0) break;
            if (f.type == H2_GOAWAY) h.goaway = (int)((uint8_t)all[at + 13] << 24 | (uint8_t)all[at + 14] << 16 | (uint8_t)all[at + 15] << 8 | (uint8_t)all[at + 16]);
            at += (size_t)size;
        }
        if (h.goaway < 0 && got == 0) h.closed = 1;
    } else if (strcmp(what, "late-data") == 0 || strcmp(what, "late-data-past-window") == 0) {
        /* A body still coming after the server has answered and reset the stream, as a gRPC client's messages are when its call is ended under it:
         * as much as the stream's window let it send is passed over quietly, and past that it's a flood. */
        const bool past = strcmp(what, "late-data-past-window") == 0;
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/", false);
        h = listen_for(fd, 15, has_status, NULL);
        const int first = h.status;
        const int pieces = past ? 300000 : 20000;
        const size_t piece = past ? 1 : 5;
        for (int i = 0; i < pieces; i++) {
            if (!frame(fd, H2_DATA, 0, 1, "12345", piece)) break;
        }
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
        if (h.goaway >= 0 || h.status < 0) {
            say(&h);
        } else {
            printf("status %d then %d\n", first, h.status);
        }
        close(fd);
        return 0;
    } else if (strcmp(what, "late-data-two") == 0) {
        /* Two streams answered and reset under a client still sending, and what it had sent the first coming after the second's reset. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/", false);
        request(fd, 3, "POST", "/", false);
        int want = 4; /* a status and a reset for each */
        h = listen_for(fd, 15, has_statuses, &want);
        for (int i = 0; i < 20000; i++) {
            if (!frame(fd, H2_DATA, 0, 1, "12345", 5)) break;
        }
        request(fd, 5, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
        if (h.goaway >= 0 || h.status < 0) {
            say(&h);
        } else {
            printf("status %d\n", h.status);
        }
        close(fd);
        return 0;
    } else if (strcmp(what, "late-data-exact") == 0) {
        /* All of the window a reset stream had, to the byte, which is passed over, and then a thousand frames past it, which make a thousand that
         * did nothing and no more, so one more counted anywhere would be a flood. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/", false);
        int want = 2;
        h = listen_for(fd, 15, has_statuses, &want);
        static char full[16384];
        memset(full, 'f', sizeof full);
        for (int i = 0; i < 16; i++) frame(fd, H2_DATA, 0, 1, full, sizeof full);
        for (int i = 0; i < 1000; i++) frame(fd, H2_DATA, 0, 1, "1", 1);
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
        if (h.goaway >= 0 || h.status < 0) {
            say(&h);
        } else {
            printf("status %d\n", h.status);
        }
        close(fd);
        return 0;
    } else if (strcmp(what, "late-data-after-its-end") == 0) {
        /* A late body that ends, which is the last there can be for its stream, and then more frames for it, well inside the window it had, which
         * are a flood. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/", false);
        int want = 2;
        h = listen_for(fd, 15, has_statuses, &want);
        frame(fd, H2_DATA, H2_END_STREAM, 1, "end", 3);
        for (int i = 0; i < 1500; i++) frame(fd, H2_DATA, 0, 1, "1", 1);
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
    } else if (strcmp(what, "late-window-and-reset") == 0) {
        /* A WINDOW_UPDATE and a reset of its own for a stream the server reset, each sent before the client heard, and passed over, and then a
         * thousand frames that do nothing, which are no more than the limit. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/", false);
        int want = 2;
        h = listen_for(fd, 15, has_statuses, &want);
        u32_frame(fd, H2_WINDOW_UPDATE, 1, 100);
        u32_frame(fd, H2_RST_STREAM, 1, H2_CANCEL);
        for (int i = 0; i < 1000; i++) frame(fd, H2_DATA, 0, 1, "1", 1);
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
        if (h.goaway >= 0 || h.status < 0) {
            say(&h);
        } else {
            printf("status %d\n", h.status);
        }
        close(fd);
        return 0;
    } else if (strcmp(what, "late-reset-then-data") == 0) {
        /* A reset of its own for a stream the server reset, which is the last the client can send for it, and then a body for it anyway. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/", false);
        int want = 2;
        h = listen_for(fd, 15, has_statuses, &want);
        u32_frame(fd, H2_RST_STREAM, 1, H2_CANCEL);
        for (int i = 0; i < 1001; i++) frame(fd, H2_DATA, 0, 1, "1", 1);
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
    } else if (strcmp(what, "data-after-end") == 0) {
        /* DATA on a stream the client has ended, while its handler runs: the stream is reset, and what follows for it is a nuisance, as the client
         * had nothing left to send. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "GET", "/slow?ms=3000", true);
        frame(fd, H2_DATA, 0, 1, "x", 1);
        for (int i = 0; i < 2000; i++) frame(fd, H2_DATA, 0, 1, "1", 1);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "over-body") == 0) {
        /* A body past MAX_BODY with no length said: a 413 once that much has come. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/echo", false);
        data(fd, 1, 255000, true);
        h = listen_for(fd, 15, has_status, NULL);
    } else if (strcmp(what, "panic-body") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/panic", false);
        data(fd, 1, 30000, true);
        h = listen_for(fd, 15, has_status, NULL);
    } else if (strcmp(what, "goaway-body") == 0) {
        /* Part of a body on one stream, then a mistake that ends the connection with a GOAWAY. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "POST", "/echo", false);
        data(fd, 1, 100000, false);
        usleep(200000);
        request(fd, 2, "GET", "/", true);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "no-preface") == 0) {
        send_all(fd, H2_PREFACE, H2_PREFACE_LEN);
        send_all(fd, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", 27);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "unopened-stream") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        frame(fd, H2_DATA, 0, 7, "x", 1);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "even-stream") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 2, "GET", "/", true);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "window-overflow") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        u32_frame(fd, H2_WINDOW_UPDATE, 0, 0x7fffffff);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "bad-hpack") == 0) {
        start(fd, H2_DEFAULT_WINDOW);
        const uint8_t garbage[] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
        frame(fd, H2_HEADERS, H2_END_HEADERS | H2_END_STREAM, 1, garbage, sizeof garbage);
        h = listen_for(fd, 15, NULL, NULL);
    } else if (strcmp(what, "no-method") == 0) {
        /* A malformed request: a stream error, and the connection goes on. */
        start(fd, H2_DEFAULT_WINDOW);
        uint8_t block[256];
        size_t n = sl_hpack_encode(&encoder, block, ":scheme", 7, "http", 4, HPACK_INDEXED);
        n += sl_hpack_encode(&encoder, block + n, ":path", 5, "/", 1, HPACK_INDEXED);
        frame(fd, H2_HEADERS, H2_END_HEADERS | H2_END_STREAM, 1, block, n);
        h = listen_for(fd, 15, has_status, NULL);
        const int reset = h.reset;
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
        printf("reset %s then status %d\n", reset >= 0 ? sl_h2_error_name((uint32_t)reset) : "none", h.status);
        close(fd);
        return 0;
    } else if (strcmp(what, "host") == 0 || strcmp(what, "target") == 0) {
        /* `hostile PORT host AUTHORITY HOST...`: a request with that `:authority`, or none for `-`, and a `host` field for each HOST, then one that's fine.
         * `hostile PORT target PATH AUTHORITY HOST...` is the same with that `:path`, as an absolute one. */
        const bool target = strcmp(what, "target") == 0;
        const char *path = target && argc > 3 ? argv[3] : "/";
        const int from = target ? 4 : 3;
        start(fd, H2_DEFAULT_WINDOW);
        uint8_t block[1024];
        size_t n = sl_hpack_encode(&encoder, block, ":method", 7, "GET", 3, HPACK_INDEXED);
        n += sl_hpack_encode(&encoder, block + n, ":scheme", 7, "http", 4, HPACK_INDEXED);
        if (argc > from && strcmp(argv[from], "-") != 0) n += sl_hpack_encode(&encoder, block + n, ":authority", 10, argv[from], strlen(argv[from]), HPACK_PLAIN);
        n += sl_hpack_encode(&encoder, block + n, ":path", 5, path, strlen(path), HPACK_PLAIN);
        for (int i = from + 1; i < argc; i++) n += sl_hpack_encode(&encoder, block + n, "host", 4, argv[i], strlen(argv[i]), HPACK_PLAIN);
        frame(fd, H2_HEADERS, H2_END_HEADERS | H2_END_STREAM, 1, block, n);
        const Heard first = listen_for(fd, 15, has_status, NULL);
        request(fd, 3, "GET", "/", true);
        h = listen_for(fd, 15, has_status, NULL);
        if (first.reset >= 0) {
            printf("reset %s then status %d\n", sl_h2_error_name((uint32_t)first.reset), h.status);
        } else {
            printf("status %d then %d\n", first.status, h.status);
        }
        close(fd);
        return 0;
    } else if (strcmp(what, "cancelled-writer") == 0) {
        /* An event stream whose task waits for the socket, which this isn't reading, and a big answer whose task waits behind it. The event stream is reset, so
         * its task is cancelled where it waits, and then everything is read: the big answer goes on at once, rather than its task sleeping until its time is up. */
        start(fd, 0x7fffffff);
        u32_frame(fd, H2_WINDOW_UPDATE, 0, 0x7fffffff - H2_DEFAULT_WINDOW);
        request(fd, 1, "GET", "/events?n=100000000&every=0", true);
        usleep(1000000);
        request(fd, 3, "GET", "/big?n=4000000", true);
        usleep(300000);
        u32_frame(fd, H2_RST_STREAM, 1, H2_CANCEL);
        usleep(300000);
        struct timespec began;
        clock_gettime(CLOCK_MONOTONIC, &began);
        size_t back = 0;
        const char *ended = NULL;
        uint32_t code = 0;
        while (!ended) {
            for (;;) {
                H2Frame f;
                const char *why;
                const int64_t size = sl_h2_next_frame((uint8_t *)in, in_len, 1 << 20, &f, &code, &why);
                if (size <= 0) break;
                const uint8_t *p = (uint8_t *)in + H2_FRAME_HEAD;
                if (f.type == H2_SETTINGS && !(f.flags & H2_ACK)) (void)frame(fd, H2_SETTINGS, H2_ACK, 0, NULL, 0);
                if (f.stream == 3 && f.type == H2_DATA) back += f.length;
                if (f.stream == 3 && (f.type == H2_DATA || f.type == H2_HEADERS) && (f.flags & H2_END_STREAM)) ended = "ended";
                if ((f.stream == 3 && f.type == H2_RST_STREAM) || f.type == H2_GOAWAY) {
                    ended = f.type == H2_GOAWAY ? "goaway" : "reset";
                    code = (uint32_t)p[f.type == H2_GOAWAY ? 7 : 3];
                }
                memmove(in, in + size, in_len - (size_t)size);
                in_len -= (size_t)size;
            }
            struct pollfd w = {fd, POLLIN, 0};
            if (ended || poll(&w, 1, 30000) <= 0) break;
            const ssize_t got = recv(fd, in + in_len, sizeof in - in_len, 0);
            if (got <= 0) break;
            in_len += (size_t)got;
        }
        if (ended && strcmp(ended, "ended") == 0) {
            printf("ended, %zu back in %ld ms\n", back, ms_since(&began));
        } else if (ended) {
            printf("%s %s, with %zu back\n", ended, sl_h2_error_name(code), back);
        } else {
            printf("quiet, with %zu back\n", back);
        }
        close(fd);
        return 0;
    } else if (strcmp(what, "dribble") == 0) {
        /* A big answer, with the windows given back a byte at a time once the first 64 KB have gone, CVE-2019-9511: what comes back is a few frames of
         * a few KB each, rather than a frame of a byte for each byte. */
        start(fd, H2_DEFAULT_WINDOW);
        request(fd, 1, "GET", "/big?n=1000000", true);
        size_t back = 0, frames = 0;
        bool dribbled = false;
        for (;;) {
            for (;;) {
                H2Frame f;
                uint32_t code;
                const char *why;
                const int64_t size = sl_h2_next_frame((uint8_t *)in, in_len, 1 << 20, &f, &code, &why);
                if (size <= 0) break;
                if (f.type == H2_SETTINGS && !(f.flags & H2_ACK)) (void)frame(fd, H2_SETTINGS, H2_ACK, 0, NULL, 0);
                if (f.type == H2_DATA && dribbled) {
                    back += f.length;
                    frames++;
                } else if (f.type == H2_DATA) {
                    back += f.length;
                }
                memmove(in, in + size, in_len - (size_t)size);
                in_len -= (size_t)size;
            }
            if (!dribbled && back >= H2_DEFAULT_WINDOW) {
                dribbled = true;
                back = 0;
                for (int i = 0; i < 20000; i++) {
                    u32_frame(fd, H2_WINDOW_UPDATE, 0, 1);
                    u32_frame(fd, H2_WINDOW_UPDATE, 1, 1);
                }
            }
            struct pollfd w = {fd, POLLIN, 0};
            if (poll(&w, 1, dribbled ? 1000 : 15000) <= 0) break;
            const ssize_t got = recv(fd, in + in_len, sizeof in - in_len, 0);
            if (got <= 0) break;
            in_len += (size_t)got;
        }
        printf("%zu frames for %zu bytes\n", frames, back);
        close(fd);
        return 0;
    } else if (strcmp(what, "unread") == 0) {
        /* Asks for a lot and reads none of it: the server gives up once nothing's moved for readTimeout. */
        start(fd, H2_DEFAULT_WINDOW);
        frame(fd, H2_SETTINGS, H2_ACK, 0, NULL, 0); /* unread, but the server sends its SETTINGS first */
        u32_frame(fd, H2_WINDOW_UPDATE, 0, 0x7fffffff - H2_DEFAULT_WINDOW);
        uint8_t big_window[6];
        sl_h2_write_setting(big_window, H2_SET_WINDOW, 0x7fffffff);
        frame(fd, H2_SETTINGS, 0, 0, big_window, 6);
        for (uint32_t id = 1; id < 40; id += 2) request(fd, id, "GET", "/big?n=4000000", true);
        sleep(8);
        /* By now the server's closed, and reading finds that once what was already on its way has been read. */
        h = (Heard){.goaway = -1, .reset = -1, .status = -1};
        struct timeval wait = {10, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof wait);
        static char buf[1 << 20];
        ssize_t got;
        while ((got = recv(fd, buf, sizeof buf, 0)) > 0) {}
        h.closed = got == 0 || (got < 0 && errno != EAGAIN && errno != EWOULDBLOCK);
        if (!h.closed) printf("still open\n");
        else printf("closed\n");
        close(fd);
        return 0;
    } else {
        fprintf(stderr, "no such thing: %s\n", what);
        return 2;
    }
    say(&h);
    close(fd);
    return 0;
}
