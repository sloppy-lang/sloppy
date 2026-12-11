/* For tests/websocket/test.sh: a client faster than Python, to show whether a server's reader keeps other tasks on its thread from their turns.
 * flood PORT MODE SECONDS [SIZE]: opens a WebSocket to /sink on 127.0.0.1:PORT and sends as fast as it can for SECONDS, then closes.
 * MODE small: text frames of SIZE bytes (default 8), about a MiB of them to a write; big: text frames of SIZE bytes, each a write; ping: empty PINGs.
 * What comes back, PONGs and the close, is read and dropped by a second thread. Masked with a zero key, so a payload is sent as it is. Prints what it sent. */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int fd;
static volatile int done;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void *drain(void *arg) {
    (void)arg;
    char buf[65536];
    while (!done && read(fd, buf, sizeof buf) > 0) {}
    return NULL;
}

static size_t head(uint8_t *out, int opcode, uint64_t len) {
    size_t n = 0;
    out[n++] = 0x80 | opcode;
    if (len < 126) {
        out[n++] = 0x80 | (uint8_t)len;
    } else if (len < 65536) {
        out[n++] = 0x80 | 126;
        out[n++] = len >> 8;
        out[n++] = len;
    } else {
        out[n++] = 0x80 | 127;
        for (int i = 7; i >= 0; i--) out[n++] = (uint8_t)(len >> (8 * i));
    }
    memset(out + n, 0, 4);
    return n + 4;
}

static int send_all(const void *p, size_t len) {
    const char *d = p;
    while (len) {
        ssize_t w = write(fd, d, len);
        if (w <= 0) return 0;
        d += w;
        len -= (size_t)w;
    }
    return 1;
}

int main(int argc, char **argv) {
    if (argc < 4) return 2;
    signal(SIGPIPE, SIG_IGN);
    const int port = atoi(argv[1]);
    const char *mode = argv[2];
    const double seconds = atof(argv[3]);
    const uint64_t size = argc > 4 ? strtoull(argv[4], NULL, 10) : 8;
    fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) { perror("connect"); return 1; }
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    const char *hs = "GET /sink HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    send_all(hs, strlen(hs));
    char resp[4096];
    size_t got = 0;
    while (got < sizeof resp - 1) {
        ssize_t r = read(fd, resp + got, sizeof resp - 1 - got);
        if (r <= 0) { fprintf(stderr, "no answer\n"); return 1; }
        got += (size_t)r;
        resp[got] = 0;
        if (strstr(resp, "\r\n\r\n")) break;
    }
    if (strncmp(resp, "HTTP/1.1 101", 12) != 0) { fprintf(stderr, "answer: %.40s\n", resp); return 1; }
    pthread_t t;
    pthread_create(&t, NULL, drain, NULL);
    uint64_t frames = 0, bytes = 0;
    const double end = now() + seconds;
    if (!strcmp(mode, "big")) {
        uint8_t h[14];
        char *payload = calloc(1, size);
        memset(payload, 'b', size);
        while (now() < end) {
            size_t n = head(h, 1, size);
            if (!send_all(h, n) || !send_all(payload, size)) break;
            frames++;
            bytes += size;
        }
    } else {
        /* A write of about 1 MiB of frames at a time. */
        const int opcode = !strcmp(mode, "ping") ? 9 : 1;
        const uint64_t len = opcode == 9 ? 0 : size;
        uint8_t one_frame[64 + 65536];
        size_t n = head(one_frame, opcode, len);
        memset(one_frame + n, 'a', len);
        n += len;
        const size_t per = (1 << 20) / n + 1;
        uint8_t *batch = malloc(per * n);
        for (size_t i = 0; i < per; i++) memcpy(batch + i * n, one_frame, n);
        while (now() < end) {
            if (!send_all(batch, per * n)) break;
            frames += per;
            bytes += per * len;
        }
    }
    uint8_t close_frame[8] = {0x88, 0x82, 0, 0, 0, 0, 0x03, 0xe8};
    send_all(close_frame, sizeof close_frame);
    printf("sent %llu frames, %llu bytes in %.1f s\n", (unsigned long long)frames, (unsigned long long)bytes, seconds);
    sleep(1);
    done = 1;
    shutdown(fd, SHUT_RDWR);
    pthread_join(t, NULL);
    return 0;
}
