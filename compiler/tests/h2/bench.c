/*
 * Requests a second over loopback, for comparing HTTP/2 with HTTP/1.1 on the same server and handler. Not part of the suite: tests/h2/test.sh only builds it.
 *
 *   bench PORT h1 CONNECTIONS SECONDS          keep-alive, one request at a time on each connection
 *   bench PORT h2 CONNECTIONS STREAMS SECONDS  prior knowledge, that many streams going at once on each
 *
 * Every request is `GET /` and every answer is read whole. It says how many came back, and how many a second.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "h2.h"
#include "hpack.h"

typedef struct Conn {
    int fd;
    char in[1 << 16];
    size_t len;
    uint32_t next_id;
    int in_flight;
    HpackEncoder encoder;
    HpackDecoder decoder;
} Conn;

static long done;
static int depth;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static int dial(int port) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, "127.0.0.1", &to.sin_addr);
    if (connect(fd, (struct sockaddr *)&to, sizeof to) != 0) {
        perror("connect");
        exit(1);
    }
    const int on = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    return fd;
}

static void send_all(int fd, const void *data, size_t len) {
    const char *at = data;
    while (len > 0) {
        const ssize_t n = send(fd, at, len, MSG_NOSIGNAL);
        if (n <= 0) {
            perror("send");
            exit(1);
        }
        at += n;
        len -= (size_t)n;
    }
}

static const char H1_REQUEST[] = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";

/* One HTTP/1.1 answer, if it's all here: its length. */
static size_t h1_answer(const Conn *c) {
    const char *end = memmem(c->in, c->len, "\r\n\r\n", 4);
    if (!end) return 0;
    const char *length = memmem(c->in, (size_t)(end - c->in), "Content-Length: ", 16);
    const size_t body = length ? (size_t)atol(length + 16) : 0;
    const size_t whole = (size_t)(end - c->in) + 4 + body;
    return c->len >= whole ? whole : 0;
}

static void h2_request(Conn *c) {
    uint8_t block[256], frame[H2_FRAME_HEAD + 256];
    size_t n = sl_hpack_encode(&c->encoder, block, ":method", 7, "GET", 3, HPACK_INDEXED);
    n += sl_hpack_encode(&c->encoder, block + n, ":scheme", 7, "http", 4, HPACK_INDEXED);
    n += sl_hpack_encode(&c->encoder, block + n, ":authority", 10, "localhost", 9, HPACK_INDEXED);
    n += sl_hpack_encode(&c->encoder, block + n, ":path", 5, "/", 1, HPACK_INDEXED);
    sl_h2_write_head(frame, (uint32_t)n, H2_HEADERS, H2_END_HEADERS | H2_END_STREAM, c->next_id);
    memcpy(frame + H2_FRAME_HEAD, block, n);
    send_all(c->fd, frame, H2_FRAME_HEAD + n);
    c->next_id += 2;
    c->in_flight++;
}

static void ignore(void *arg, const char *name, size_t name_len, const char *value, size_t value_len) { (void)arg, (void)name, (void)name_len, (void)value, (void)value_len; }

/* Takes the frames that are here: a stream that ends is one answer, and another is asked for. */
static void h2_frames(Conn *c) {
    size_t at = 0;
    for (;;) {
        H2Frame f;
        uint32_t code;
        const char *why;
        const int64_t size = sl_h2_next_frame((uint8_t *)c->in + at, c->len - at, 1 << 20, &f, &code, &why);
        if (size <= 0) break;
        const uint8_t *p = (uint8_t *)c->in + at + H2_FRAME_HEAD;
        if (f.type == H2_SETTINGS && !(f.flags & H2_ACK)) {
            uint8_t ack[H2_FRAME_HEAD];
            sl_h2_write_head(ack, 0, H2_SETTINGS, H2_ACK, 0);
            send_all(c->fd, ack, sizeof ack);
        } else if (f.type == H2_HEADERS) {
            const uint8_t *content;
            size_t len;
            if (sl_h2_frame_content(&f, p, &content, &len, &why)) (void)sl_hpack_decode(&c->decoder, content, len, ignore, NULL);
        } else if (f.type == H2_DATA && f.length > 0) {
            /* Window back for what came, so nothing ever waits for it. */
            uint8_t up[2 * (H2_FRAME_HEAD + 4)];
            const uint32_t n = f.length;
            for (int i = 0; i < 2; i++) {
                sl_h2_write_head(up + i * 13, 4, H2_WINDOW_UPDATE, 0, i == 0 ? 0 : f.stream);
                up[i * 13 + 9] = (uint8_t)(n >> 24), up[i * 13 + 10] = (uint8_t)(n >> 16), up[i * 13 + 11] = (uint8_t)(n >> 8), up[i * 13 + 12] = (uint8_t)n;
            }
            send_all(c->fd, up, sizeof up);
        } else if (f.type == H2_GOAWAY) {
            fprintf(stderr, "GOAWAY\n");
            exit(1);
        }
        if ((f.type == H2_DATA || f.type == H2_HEADERS) && (f.flags & H2_END_STREAM)) {
            done++;
            c->in_flight--;
            h2_request(c);
        }
        at += (size_t)size;
    }
    memmove(c->in, c->in + at, c->len - at);
    c->len -= at;
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: bench PORT h1 CONNECTIONS SECONDS | bench PORT h2 CONNECTIONS STREAMS SECONDS\n");
        return 2;
    }
    const int port = atoi(argv[1]);
    const int h2 = strcmp(argv[2], "h2") == 0;
    const int count = atoi(argv[3]);
    depth = h2 ? atoi(argv[4]) : 1;
    const double seconds = atof(argv[h2 ? 5 : 4]);
    Conn *conns = calloc((size_t)count, sizeof *conns);
    struct pollfd *polls = calloc((size_t)count, sizeof *polls);
    for (int i = 0; i < count; i++) {
        Conn *c = &conns[i];
        c->fd = dial(port);
        polls[i] = (struct pollfd){c->fd, POLLIN, 0};
        if (h2) {
            sl_hpack_encoder_init(&c->encoder, 4096);
            sl_hpack_decoder_init(&c->decoder, 4096);
            c->next_id = 1;
            uint8_t settings[H2_FRAME_HEAD + 6];
            sl_h2_write_head(settings, 6, H2_SETTINGS, 0, 0);
            sl_h2_write_setting(settings + H2_FRAME_HEAD, H2_SET_WINDOW, 1 << 30);
            send_all(c->fd, H2_PREFACE, H2_PREFACE_LEN);
            send_all(c->fd, settings, sizeof settings);
            for (int k = 0; k < depth; k++) h2_request(c);
        } else {
            send_all(c->fd, H1_REQUEST, sizeof H1_REQUEST - 1);
        }
    }
    const double start = now();
    double warm = 0;
    long at_warm = 0;
    while (now() - start < seconds) {
        if (!warm && now() - start > 0.5) {
            warm = now();
            at_warm = done;
        }
        if (poll(polls, (nfds_t)count, 100) <= 0) continue;
        for (int i = 0; i < count; i++) {
            if (!(polls[i].revents & POLLIN)) continue;
            Conn *c = &conns[i];
            const ssize_t got = recv(c->fd, c->in + c->len, sizeof c->in - c->len, 0);
            if (got <= 0) {
                fprintf(stderr, "connection %d closed\n", i);
                return 1;
            }
            c->len += (size_t)got;
            if (h2) {
                h2_frames(c);
            } else {
                size_t whole;
                while ((whole = h1_answer(c)) > 0) {
                    memmove(c->in, c->in + whole, c->len - whole);
                    c->len -= whole;
                    done++;
                    send_all(c->fd, H1_REQUEST, sizeof H1_REQUEST - 1);
                }
            }
        }
    }
    const double took = now() - warm;
    printf("%ld answers, %.0f a second\n", done - at_warm, (double)(done - at_warm) / took);
    return 0;
}
