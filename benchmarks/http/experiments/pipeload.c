/*
 * A one-off: a load generator that pipelines, to see what batching writes is worth. Each connection sends DEPTH requests in one write, and sends the next
 * DEPTH when all of those are answered. It only reports requests per second, and anything other than a 200 as an error. Almost nothing real pipelines, so
 * this isn't in the tables: it only finds the most that corking responses together could ever give.
 *
 *   pipeload -p PORT -c CONNECTIONS -t THREADS -d SECONDS -w WARMUP -D DEPTH -u PATH
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

typedef struct Conn {
    int fd, left;
    size_t have;
    char buf[1 << 16];
} Conn;

static struct sockaddr_in server;
static char request[1 << 16];
static size_t request_len;
static int depth = 16, per_thread;
static volatile int running = 1, measuring;
static uint64_t completed[64], errors[64];

static void send_batch(Conn *c, int id) {
    c->left = depth;
    if (send(c->fd, request, request_len, MSG_NOSIGNAL) != (ssize_t)request_len) errors[id]++;
}

static void on_readable(Conn *c, int id) {
    ssize_t n = read(c->fd, c->buf + c->have, sizeof c->buf - c->have);
    if (n <= 0) {
        if (n == 0 || errno != EAGAIN) errors[id]++;
        return;
    }
    c->have += (size_t)n;
    size_t pos = 0;
    for (;;) {
        char *end = memmem(c->buf + pos, c->have - pos, "\r\n\r\n", 4);
        if (!end) break;
        size_t head_len = (size_t)(end - (c->buf + pos)) + 4;
        *end = 0;
        char *length = strcasestr(c->buf + pos, "content-length:");
        size_t body = length ? strtoull(length + 15, NULL, 10) : 0;
        bool ok = memcmp(c->buf + pos + 9, "200", 3) == 0 && length;
        if (c->have - pos < head_len + body) {
            *end = '\r';
            break;
        }
        if (!ok) errors[id]++;
        if (measuring) completed[id]++;
        pos += head_len + body;
        c->left--;
    }
    memmove(c->buf, c->buf + pos, c->have - pos);
    c->have -= pos;
    if (c->left == 0) send_batch(c, id);
}

static void *worker(void *arg) {
    int id = (int)(intptr_t)arg;
    int ep = epoll_create1(0);
    Conn *conns = calloc((size_t)per_thread, sizeof(Conn));
    for (int i = 0; i < per_thread; i++) {
        Conn *c = &conns[i];
        c->fd = socket(AF_INET, SOCK_STREAM, 0);
        if (connect(c->fd, (struct sockaddr *)&server, sizeof server) != 0) {
            perror("connect");
            exit(2);
        }
        int on = 1;
        setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
        fcntl(c->fd, F_SETFL, fcntl(c->fd, F_GETFL) | O_NONBLOCK);
        struct epoll_event e = {.events = EPOLLIN, .data.ptr = c};
        epoll_ctl(ep, EPOLL_CTL_ADD, c->fd, &e);
        send_batch(c, id);
    }
    struct epoll_event events[1024];
    while (running) {
        int n = epoll_wait(ep, events, 1024, 100);
        for (int i = 0; i < n; i++) on_readable(events[i].data.ptr, id);
    }
    return NULL;
}

int main(int argc, char **argv) {
    int port = 8080, connections = 64, threads = 4, duration = 5, warmup = 1, opt;
    const char *path = "/plaintext";
    while ((opt = getopt(argc, argv, "p:c:t:d:w:D:u:")) != -1) {
        switch (opt) {
        case 'p': port = atoi(optarg); break;
        case 'c': connections = atoi(optarg); break;
        case 't': threads = atoi(optarg); break;
        case 'd': duration = atoi(optarg); break;
        case 'w': warmup = atoi(optarg); break;
        case 'D': depth = atoi(optarg); break;
        case 'u': path = optarg; break;
        default: return 2;
        }
    }
    server.sin_family = AF_INET;
    server.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, "127.0.0.1", &server.sin_addr);
    char one[256];
    int one_len = snprintf(one, sizeof one, "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", path);
    for (int i = 0; i < depth; i++) {
        memcpy(request + request_len, one, (size_t)one_len);
        request_len += (size_t)one_len;
    }
    per_thread = connections / threads;
    pthread_t ids[64];
    for (int i = 0; i < threads; i++) pthread_create(&ids[i], NULL, worker, (void *)(intptr_t)i);
    sleep((unsigned)warmup);
    measuring = 1;
    sleep((unsigned)duration);
    measuring = 0;
    uint64_t total = 0, bad = 0;
    for (int i = 0; i < threads; i++) {
        total += completed[i];
        bad += errors[i];
    }
    printf("rps=%llu errors=%llu\n", (unsigned long long)(total / (uint64_t)duration), (unsigned long long)bad);
    fflush(stdout);
    _exit(0);
}
