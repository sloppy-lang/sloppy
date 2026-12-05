/*
 * The other end of the sendfile benchmarks, in C so that what it costs stays out of what's measured.
 *
 *   peer get PORT PATH COUNT         GETs PATH from 127.0.0.1:PORT that many times on one connection, and prints the rate
 *   peer gettls PORT PATH COUNT      the same over TLS, without checking the server's certificate
 *   peer serve CONTROL SINK          two servers: on CONTROL, `GET /get?PORT/PATH` makes that GET and answers with how many bytes came; on SINK,
 *                                    any request's body is read and thrown away, and answered with a 200
 *
 * Bodies are read into one buffer, over and over, so the client side copies each byte once, as a kernel has to.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <openssl/ssl.h>

#define ROOM (1 << 20)

typedef struct Conn {
    int fd;
    SSL *ssl; /* for `gettls` */
    char head[16384];
    size_t have; /* bytes in `head` not yet used */
} Conn;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static int dial(int port) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&to, sizeof to) != 0) {
        perror("connect");
        exit(1);
    }
    const int on = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    return fd;
}

static int listen_on(int port) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    const int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&at, sizeof at) != 0 || listen(fd, 64) != 0) {
        perror("listen");
        exit(1);
    }
    return fd;
}

static void send_all(int fd, const char *from, size_t len) {
    while (len > 0) {
        const ssize_t n = send(fd, from, len, MSG_NOSIGNAL);
        if (n <= 0) return;
        from += n;
        len -= (size_t)n;
    }
}

static ssize_t pull(Conn *c, void *into, size_t want) {
    if (!c->ssl) return recv(c->fd, into, want, 0);
    size_t got = 0;
    return SSL_read_ex(c->ssl, into, want, &got) == 1 ? (ssize_t)got : -1;
}

/* A head into c->head, and its length through the blank line, or 0 if the connection ended. What came after it stays in the buffer. */
static size_t read_head(Conn *c) {
    for (;;) {
        char *end = memmem(c->head, c->have, "\r\n\r\n", 4);
        if (end) return (size_t)(end - c->head) + 4;
        if (c->have == sizeof c->head) return 0;
        const ssize_t n = pull(c, c->head + c->have, sizeof c->head - c->have);
        if (n <= 0) return 0;
        c->have += (size_t)n;
    }
}

static long long content_length(const char *head, size_t len) {
    for (const char *p = head; p < head + len; p++) {
        if ((p == head || p[-1] == '\n') && strncasecmp(p, "content-length:", 15) == 0) return atoll(p + 15);
    }
    return 0;
}

/* Reads and drops `len` bytes of body, some of which may be in the head's buffer already. */
static long long drain(Conn *c, size_t used, long long len, char *room) {
    long long got = 0;
    const size_t extra = c->have - used;
    const size_t mine = (long long)extra < len ? extra : (size_t)len;
    got += (long long)mine;
    memmove(c->head, c->head + used + mine, extra - mine);
    c->have = extra - mine;
    while (got < len) {
        const size_t want = len - got < ROOM ? (size_t)(len - got) : ROOM;
        const ssize_t n = pull(c, room, want);
        if (n <= 0) break;
        got += n;
    }
    return got;
}

static long long get(Conn *c, const char *path, char *room) {
    char request[1024];
    const int n = snprintf(request, sizeof request, "GET %s HTTP/1.1\r\nHost: bench\r\n\r\n", path);
    if (c->ssl) {
        size_t wrote;
        if (SSL_write_ex(c->ssl, request, (size_t)n, &wrote) != 1) return -1;
    } else {
        send_all(c->fd, request, (size_t)n);
    }
    const size_t used = read_head(c);
    if (!used) return -1;
    return drain(c, used, content_length(c->head, used), room);
}

static void *sink(void *arg) {
    Conn *c = arg;
    char *room = malloc(ROOM);
    for (;;) {
        const size_t used = read_head(c);
        if (!used) break;
        drain(c, used, content_length(c->head, used), room);
        static const char OK[] = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
        send_all(c->fd, OK, sizeof OK - 1);
    }
    close(c->fd);
    free(room);
    free(c);
    return NULL;
}

static void *sinks(void *arg) {
    const int listener = (int)(intptr_t)arg;
    for (;;) {
        Conn *c = calloc(1, sizeof *c);
        c->fd = accept(listener, NULL, NULL);
        if (c->fd < 0) continue;
        pthread_t t;
        pthread_create(&t, NULL, sink, c);
        pthread_detach(t);
    }
}

/* One control connection at a time, each kept until its client closes it, with one connection to each port it's asked about. */
static void control(int listener) {
    char *room = malloc(ROOM);
    Conn *servers[65536] = {0};
    for (;;) {
        Conn ctl = {.fd = accept(listener, NULL, NULL)};
        if (ctl.fd < 0) continue;
        for (;;) {
            const size_t used = read_head(&ctl);
            if (!used) break;
            int port = 0;
            char path[512] = "";
            if (sscanf(ctl.head, "GET /get?%d%511s", &port, path) != 2 || port <= 0 || port > 65535) break;
            memmove(ctl.head, ctl.head + used, ctl.have - used);
            ctl.have -= used;
            if (!servers[port]) {
                servers[port] = calloc(1, sizeof(Conn));
                servers[port]->fd = dial(port);
            }
            const long long got = get(servers[port], path, room);
            if (got < 0) {
                close(servers[port]->fd);
                free(servers[port]);
                servers[port] = NULL;
            }
            char body[32], answer[128];
            const int blen = snprintf(body, sizeof body, "%lld", got);
            const int alen = snprintf(answer, sizeof answer, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s", blen, body);
            send_all(ctl.fd, answer, (size_t)alen);
        }
        close(ctl.fd);
    }
}

int main(int argc, char **argv) {
    if (argc == 5 && (strcmp(argv[1], "get") == 0 || strcmp(argv[1], "gettls") == 0)) {
        char *room = malloc(ROOM);
        Conn c = {.fd = dial(atoi(argv[2]))};
        if (argv[1][3] == 't') {
            SSL_CTX *context = SSL_CTX_new(TLS_client_method());
            c.ssl = context ? SSL_new(context) : NULL;
            if (!c.ssl || SSL_set_fd(c.ssl, c.fd) != 1 || SSL_connect(c.ssl) != 1) {
                fprintf(stderr, "no TLS handshake\n");
                return 1;
            }
            fprintf(stderr, "%s %s\n", SSL_get_version(c.ssl), SSL_get_cipher(c.ssl));
        }
        const int count = atoi(argv[4]);
        long long total = 0;
        const double began = now();
        for (int i = 0; i < count; i++) {
            const long long got = get(&c, argv[3], room);
            if (got < 0) {
                fprintf(stderr, "the connection ended after %d\n", i);
                return 1;
            }
            total += got;
        }
        const double took = now() - began;
        printf("bytes=%lld seconds=%.3f mb_per_s=%.1f\n", total, took, (double)total / took / 1e6);
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "serve") == 0) {
        const int ctl = listen_on(atoi(argv[2])), sunk = listen_on(atoi(argv[3]));
        pthread_t t;
        pthread_create(&t, NULL, sinks, (void *)(intptr_t)sunk);
        printf("ready\n");
        fflush(stdout);
        control(ctl);
    }
    fprintf(stderr, "peer get PORT PATH COUNT | peer gettls PORT PATH COUNT | peer serve CONTROL SINK\n");
    return 2;
}
