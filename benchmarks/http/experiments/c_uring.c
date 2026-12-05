/*
 * A one-off: how much does io_uring buy over epoll, with nothing else in the way? The same app as ../c/server.c, cut down to /plaintext and a
 * 404, since the question is only about the system calls. One send and one recv go in per request, and a whole batch of them per
 * io_uring_enter. It uses liburing, the usual flags for a single-threaded server, and no registered buffers or multishot recv.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <liburing.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define PORT 18089
#define BUFFER 4096
enum { ACCEPT, RECV };

typedef struct Conn {
    int fd;
    char in[BUFFER];
    char out[512];
} Conn;

static struct io_uring ring;

static struct io_uring_sqe *next_sqe(void) {
    struct io_uring_sqe *sqe = io_uring_get_sqe(&ring);
    if (!sqe) {
        io_uring_submit(&ring);
        sqe = io_uring_get_sqe(&ring);
    }
    return sqe;
}

static void queue_recv(Conn *c) {
    struct io_uring_sqe *sqe = next_sqe();
    io_uring_prep_recv(sqe, c->fd, c->in, BUFFER, 0);
    io_uring_sqe_set_data64(sqe, (uint64_t)(uintptr_t)c | RECV);
}

static void respond(Conn *c, const char *request) {
    static char date[64];
    static time_t date_at;
    time_t now = time(NULL);
    if (now != date_at) {
        struct tm parts;
        gmtime_r(&now, &parts);
        strftime(date, sizeof date, "%a, %d %b %Y %H:%M:%S GMT", &parts);
        date_at = now;
    }
    bool found = memcmp(request, "GET /plaintext ", 15) == 0;
    const char *body = found ? "Hello, World!" : "Not Found\n";
    int n = snprintf(c->out, sizeof c->out, "HTTP/1.1 %s\r\nDate: %s\r\nContent-Length: %zu\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n%s", found ? "200 OK" : "404 Not Found", date, strlen(body), body);
    struct io_uring_sqe *sqe = next_sqe();
    io_uring_prep_send(sqe, c->fd, c->out, (size_t)n, MSG_NOSIGNAL);
    /* c->out stays put until the next request, which can't come until this has been read. So its completion isn't needed. */
    io_uring_sqe_set_flags(sqe, IOSQE_CQE_SKIP_SUCCESS);
    io_uring_sqe_set_data64(sqe, 0);
}

int main(void) {
    struct io_uring_params params = {.flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN | IORING_SETUP_CQSIZE, .cq_entries = 65536};
    int code = io_uring_queue_init_params(4096, &ring, &params);
    if (code != 0) {
        fprintf(stderr, "io_uring: %s\n", strerror(-code));
        return 1;
    }
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    int on = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(PORT)};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0 || listen(listener, 4096) != 0) {
        perror("can't listen");
        return 1;
    }
    struct io_uring_sqe *sqe = next_sqe();
    io_uring_prep_multishot_accept(sqe, listener, NULL, NULL, 0);
    io_uring_sqe_set_data64(sqe, ACCEPT);

    for (;;) {
        io_uring_submit_and_wait(&ring, 1);
        struct io_uring_cqe *cqe;
        unsigned head, seen = 0;
        io_uring_for_each_cqe(&ring, head, cqe) {
            seen++;
            uint64_t data = cqe->user_data;
            if (data == ACCEPT) {
                if (cqe->res >= 0) {
                    setsockopt(cqe->res, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
                    Conn *c = malloc(sizeof *c);
                    c->fd = cqe->res;
                    queue_recv(c);
                }
            } else if (data != 0) {
                Conn *c = (Conn *)(uintptr_t)(data & ~(uint64_t)1);
                if (cqe->res <= 0) {
                    close(c->fd);
                    free(c);
                } else {
                    respond(c, c->in);
                    queue_recv(c);
                }
            }
        }
        io_uring_cq_advance(&ring, seen);
    }
}
