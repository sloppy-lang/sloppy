/*
 * A one-off: the part of c_uring_multishot.c that a runtime built around descriptors and readiness could take without being rebuilt. Connections are ordinary
 * descriptors. One receive is asked for per connection and goes on answering, into buffers the kernel picks from a ring of them, so what arrives costs no system call of
 * its own. The answer is sent with `send`, as the epoll server sends it. So it's one system call a request where epoll makes two, and a wait now and then.
 * It uses liburing, as c_uring.c does, and it's only /plaintext and a 404.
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

#define PORT 18091
#define BUFFERS 4096
#define BUFFER 2048
enum { ACCEPT, RECV };

static struct io_uring ring;
static struct io_uring_buf_ring *buffers;
static char *buffer_space;

static struct io_uring_sqe *next_sqe(void) {
    struct io_uring_sqe *sqe = io_uring_get_sqe(&ring);
    if (!sqe) {
        io_uring_submit(&ring);
        sqe = io_uring_get_sqe(&ring);
    }
    return sqe;
}

static void queue_recv(int fd) {
    struct io_uring_sqe *sqe = next_sqe();
    io_uring_prep_recv_multishot(sqe, fd, NULL, 0, 0);
    sqe->flags |= IOSQE_BUFFER_SELECT;
    sqe->buf_group = 0;
    io_uring_sqe_set_data64(sqe, (uint64_t)fd << 8 | RECV);
}

static bool respond(int fd, const char *request) {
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
    char out[256];
    int n = snprintf(out, sizeof out, "HTTP/1.1 %s\r\nDate: %s\r\nContent-Length: %zu\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n%s", found ? "200 OK" : "404 Not Found", date, strlen(body), body);
    return send(fd, out, (size_t)n, MSG_NOSIGNAL) == n;
}

int main(void) {
    struct io_uring_params params = {.flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN | IORING_SETUP_CQSIZE, .cq_entries = 65536};
    int code = io_uring_queue_init_params(4096, &ring, &params);
    if (code == 0) buffers = io_uring_setup_buf_ring(&ring, BUFFERS, 0, 0, &code);
    if (code != 0 || !buffers) {
        fprintf(stderr, "io_uring: %s\n", strerror(-code));
        return 1;
    }
    buffer_space = malloc((size_t)BUFFERS * BUFFER);
    for (int i = 0; i < BUFFERS; i++) io_uring_buf_ring_add(buffers, buffer_space + (size_t)i * BUFFER, BUFFER, (unsigned short)i, io_uring_buf_ring_mask(BUFFERS), i);
    io_uring_buf_ring_advance(buffers, BUFFERS);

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
            const uint64_t data = cqe->user_data;
            if (data == ACCEPT) {
                if (cqe->res >= 0) {
                    setsockopt(cqe->res, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
                    queue_recv(cqe->res);
                }
                continue;
            }
            const int fd = (int)(data >> 8);
            bool open = cqe->res > 0 || cqe->res == -ENOBUFS;
            if (cqe->flags & IORING_CQE_F_BUFFER) {
                const unsigned short id = (unsigned short)(cqe->flags >> IORING_CQE_BUFFER_SHIFT);
                if (cqe->res > 0 && !respond(fd, buffer_space + (size_t)id * BUFFER)) open = false;
                io_uring_buf_ring_add(buffers, buffer_space + (size_t)id * BUFFER, BUFFER, id, io_uring_buf_ring_mask(BUFFERS), 0);
                io_uring_buf_ring_advance(buffers, 1);
            }
            if (!open) {
                /* A receive that's still going holds the socket open past `close`, so it's shut down first, which ends that. What it then says is for a
                 * descriptor that may be someone else's by now, which a real server would have to tell apart and this doesn't. */
                if (cqe->flags & IORING_CQE_F_MORE) shutdown(fd, SHUT_RDWR);
                close(fd);
            } else if (!(cqe->flags & IORING_CQE_F_MORE)) {
                queue_recv(fd);
            }
        }
        io_uring_cq_advance(&ring, seen);
    }
}
