/*
 * Keeps asking a server for something, as fast as it's answered, until a file appears, and says how each request ended. For what a restart does to clients.
 *
 *   hammer PORT THREADS STOP_FILE [keep]
 *
 * Each thread makes a new connection for each request, or with `keep`, keeps one for as long as the server does. Printed at the end, on one line:
 *
 *   ok N refused N reset N short N closed N slowest_ms N bodies A,B,...
 *
 * `refused` is a connect that failed, `reset` a read or write that did, and `short` a connection that ended before the whole answer did. With `keep`, one that
 * ended with no answer at all, on a connection that had already been used, is `closed`, and it's tried again, as RFC 9112 says a client should be ready to do.
 * Anything but `ok` and `closed` is a request that failed. `bodies` is every different body seen, in the order they were first seen.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static struct sockaddr_in address;
static const char *stop_file;
static bool keep;
static atomic_long ok, refused, reset, short_answers, closed, slowest_ms;
static pthread_mutex_t seen_lock = PTHREAD_MUTEX_INITIALIZER;
static char seen[64][64];
static int seen_count;

static long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void saw_body(const char *body, size_t length) {
    char text[64];
    if (length >= sizeof text) length = sizeof text - 1;
    memcpy(text, body, length);
    text[length] = 0;
    pthread_mutex_lock(&seen_lock);
    bool known = false;
    for (int i = 0; i < seen_count; i++) known = known || strcmp(seen[i], text) == 0;
    if (!known && seen_count < 64) strcpy(seen[seen_count++], text);
    pthread_mutex_unlock(&seen_lock);
}

static int connected(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct timeval limit = {.tv_sec = 30};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    int on = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        const int why = errno;
        close(fd);
        errno = why;
        return -1;
    }
    return fd;
}

/* The whole of one answer, by its Content-Length, whatever comes after it. How it ended goes in the counters, and true is that the connection can be used again. */
static bool one_request(int fd, bool reused, const char *request, size_t request_length) {
    char buffer[4096];
    size_t have = 0;
    if (send(fd, request, request_length, MSG_NOSIGNAL) != (ssize_t)request_length) {
        if (reused) closed++;
        else reset++;
        return false;
    }
    for (;;) {
        ssize_t got = recv(fd, buffer + have, sizeof buffer - have - 1, 0);
        if (got <= 0) {
            /* What a client reusing a connection takes as "try again", as long as nothing of an answer has come. */
            if (reused && have == 0) closed++;
            else if (got < 0) reset++;
            else short_answers++;
            return false;
        }
        have += (size_t)got;
        buffer[have] = 0;
        char *end = strstr(buffer, "\r\n\r\n");
        if (!end) continue;
        const char *length_at = strcasestr(buffer, "content-length:");
        size_t length = length_at ? strtoul(length_at + 15, NULL, 10) : 0;
        size_t body_at = (size_t)(end + 4 - buffer);
        if (have < body_at + length) continue;
        saw_body(end + 4, length);
        ok++;
        return strcasestr(buffer, "connection: close") == NULL;
    }
}

static void *hammer(void *unused) {
    (void)unused;
    static const char once[] = "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
    static const char again[] = "GET / HTTP/1.1\r\nHost: x\r\n\r\n";
    const char *request = keep ? again : once;
    const size_t request_length = keep ? sizeof again - 1 : sizeof once - 1;
    int fd = -1;
    bool reused = false;
    while (access(stop_file, F_OK) != 0) {
        const long from = now_ms();
        if (fd < 0) {
            fd = connected();
            reused = false;
            if (fd < 0) {
                if (errno == ECONNREFUSED) refused++;
                else reset++;
                usleep(1000);
                continue;
            }
        }
        if (one_request(fd, reused, request, request_length) && keep) {
            reused = true;
        } else {
            close(fd);
            fd = -1;
        }
        long took = now_ms() - from, slowest = slowest_ms;
        while (took > slowest && !atomic_compare_exchange_weak(&slowest_ms, &slowest, took)) {}
    }
    if (fd >= 0) close(fd);
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 4) return 2;
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)atoi(argv[1]));
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    const int threads = atoi(argv[2]);
    stop_file = argv[3];
    keep = argc > 4 && strcmp(argv[4], "keep") == 0;
    pthread_t *all = calloc((size_t)threads, sizeof *all);
    for (int i = 0; i < threads; i++) pthread_create(&all[i], NULL, hammer, NULL);
    for (int i = 0; i < threads; i++) pthread_join(all[i], NULL);
    printf("ok %ld refused %ld reset %ld short %ld closed %ld slowest_ms %ld bodies ", ok + 0L, refused + 0L, reset + 0L, short_answers + 0L, closed + 0L, slowest_ms + 0L);
    for (int i = 0; i < seen_count; i++) printf("%s%s", i ? "," : "", seen[i]);
    printf("\n");
    return 0;
}
