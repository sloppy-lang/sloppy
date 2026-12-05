/*
 * A small load generator: a fixed number of keep-alive connections, each sending its next request as soon as the last answer has
 * arrived, on epoll, on a few threads. It reports requests per second and latency percentiles.
 *
 *   loadgen -p PORT -c CONNECTIONS -t THREADS -d SECONDS -w WARMUP_SECONDS [-m METHOD] [-u PATH] [-b BODY]
 *   loadgen --startup -p PORT -u PATH -- COMMAND...   how long from exec to the first answer, in ms
 *
 * Closed loop, like wrk: a slow server gets fewer requests rather than a queue, so latencies under overload are flattering (coordinated
 * omission). Compare servers at the same connection count.
 *
 * Built with -DLOADGEN_TLS, which the plain tables don't use, every connection does TLS 1.3 first, the same way for every server: ALPN http/1.1, X25519 and
 * AES-128-GCM. It also has:
 *   -N   a new connection for each request, on one blocking thread per connection, for what a handshake costs
 *   -R   with -N, resuming the last session on each thread, and saying on stderr how many really were
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef LOADGEN_TLS
#include <openssl/err.h>
#include <openssl/ssl.h>
static SSL_CTX *tls_config;
#endif

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* Latencies in buckets that are at most 1/64 wide (about 1.6%), from 1 ns up, so percentiles cost no allocation or sorting. */
#define SUB_BITS 6
#define BUCKETS (64 << SUB_BITS)

static inline int bucket_of(uint64_t v) {
    if (v < (1u << SUB_BITS)) return (int)v;
    int top = 63 - __builtin_clzll(v);
    return ((top - SUB_BITS + 1) << SUB_BITS) + (int)((v >> (top - SUB_BITS)) & ((1u << SUB_BITS) - 1));
}

static inline uint64_t value_of(int b) {
    if (b < (1 << SUB_BITS)) return (uint64_t)b;
    int shift = (b >> SUB_BITS) - 1;
    return ((uint64_t)(1u << SUB_BITS) + (uint64_t)(b & ((1 << SUB_BITS) - 1))) << shift;
}

typedef struct Conn {
    int fd;
#ifdef LOADGEN_TLS
    SSL *ssl;
#endif
    uint64_t sent_at;
    size_t head_have; /* how much of the response head is in `head` */
    int64_t body_left; /* -1 while the head is still arriving */
    char head[8192];
} Conn;

typedef struct Worker {
    int connections;
    pthread_t thread;
    uint64_t completed, errors, non_ok, max_ns;
    uint64_t histogram[BUCKETS];
} Worker;

static struct sockaddr_in server;
static char *request;
static size_t request_len;
static volatile int running = 1;
static volatile int measuring = 0;

static void fatal(const char *what) {
    perror(what);
    exit(2);
}

static ssize_t conn_read(Conn *c, void *into, size_t room) {
#ifdef LOADGEN_TLS
    const int got = SSL_read(c->ssl, into, (int)room);
    if (got > 0) return got;
    const int why = SSL_get_error(c->ssl, got);
    ERR_clear_error();
    if (why == SSL_ERROR_ZERO_RETURN) return 0;
    errno = why == SSL_ERROR_WANT_READ ? EAGAIN : ECONNRESET;
    return -1;
#else
    return read(c->fd, into, room);
#endif
}

static ssize_t conn_write(Conn *c, const void *from, size_t len) {
#ifdef LOADGEN_TLS
    const int sent = SSL_write(c->ssl, from, (int)len);
    if (sent <= 0) ERR_clear_error();
    return sent;
#else
    return send(c->fd, from, len, MSG_NOSIGNAL);
#endif
}

/* A request fits in an empty socket buffer, since the last answer has just been read. */
static void start_request(Conn *c, Worker *w) {
    c->sent_at = now_ns();
    c->head_have = 0;
    c->body_left = -1;
    if (conn_write(c, request, request_len) != (ssize_t)request_len) w->errors++;
}

static void finish_response(Conn *c, Worker *w, bool ok) {
    if (measuring) {
        uint64_t took = now_ns() - c->sent_at;
        w->completed++;
        w->histogram[bucket_of(took)]++;
        if (took > w->max_ns) w->max_ns = took;
        if (!ok) w->non_ok++;
    }
    start_request(c, w);
}

/* The status has to be 200, and the framing a Content-Length: anything else counts as an error rather than being guessed at. */
static int64_t parse_head(const char *head, size_t len, bool *ok) {
    *ok = len > 12 && memcmp(head + 9, "200", 3) == 0;
    const char *at = head;
    const char *end = head + len;
    while (at < end) {
        const char *line_end = memmem(at, (size_t)(end - at), "\r\n", 2);
        if (!line_end) break;
        if ((size_t)(line_end - at) > 15 && strncasecmp(at, "content-length:", 15) == 0) return strtoll(at + 15, NULL, 10);
        at = line_end + 2;
    }
    return -1;
}

static void on_readable(Conn *c, Worker *w, int ep) {
    static _Thread_local char scratch[65536];
    ssize_t n;
    for (;;) {
        if (c->body_left < 0) {
            n = conn_read(c, c->head + c->head_have, sizeof c->head - c->head_have);
            if (n <= 0) goto failed;
            size_t searched_from = c->head_have >= 3 ? c->head_have - 3 : 0;
            c->head_have += (size_t)n;
            char *end = memmem(c->head + searched_from, c->head_have - searched_from, "\r\n\r\n", 4);
            if (!end) {
                if (c->head_have == sizeof c->head) goto bad;
                continue;
            }
            size_t head_len = (size_t)(end - c->head) + 4;
            bool ok;
            int64_t length = parse_head(c->head, head_len, &ok);
            if (length < 0) goto bad;
            int64_t have = (int64_t)(c->head_have - head_len);
            if (have > length) goto bad; /* nothing's pipelined, so nothing should follow it */
            if (have == length) {
                finish_response(c, w, ok);
                return; /* the next answer can't be here yet */
            }
            c->body_left = length - have;
            c->head[0] = ok ? 'H' : 'x';
        } else {
            size_t want = (size_t)c->body_left < sizeof scratch ? (size_t)c->body_left : sizeof scratch;
            n = conn_read(c, scratch, want);
            if (n <= 0) goto failed;
            c->body_left -= n;
            if (c->body_left == 0) {
                finish_response(c, w, c->head[0] == 'H');
                return;
            }
        }
    }
failed:
    if (n < 0 && errno == EAGAIN) return;
bad:
    w->errors++;
    epoll_ctl(ep, EPOLL_CTL_DEL, c->fd, NULL);
    close(c->fd);
    c->fd = -1;
}

#ifdef LOADGEN_TLS
static void tls_setup(void) {
    tls_config = SSL_CTX_new(TLS_client_method());
    if (!tls_config) fatal("SSL_CTX_new");
    SSL_CTX_set_min_proto_version(tls_config, TLS1_3_VERSION);
    SSL_CTX_set_max_proto_version(tls_config, TLS1_3_VERSION);
    SSL_CTX_set_ciphersuites(tls_config, "TLS_AES_128_GCM_SHA256");
    SSL_CTX_set1_groups_list(tls_config, "X25519");
    SSL_CTX_set_alpn_protos(tls_config, (const unsigned char *)"\x08http/1.1", 9);
}

static bool want_resume;
static _Atomic uint64_t resumed_total, connected_total;

/* A new connection for each request. Blocking, so only for measuring the server's handshake: this is one thread per connection. */
static void *new_connections(void *arg) {
    Worker *w = arg;
    SSL_SESSION *session = NULL;
    static _Thread_local char reply[65536];
    while (running) {
        const uint64_t began = now_ns();
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) fatal("socket");
        /* No TIME_WAIT left behind, or this runs out of ports long before the server runs out of anything. */
        struct linger now = {1, 0};
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, sizeof now);
        int on = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
        bool ok = connect(fd, (struct sockaddr *)&server, sizeof server) == 0;
        SSL *ssl = SSL_new(tls_config);
        SSL_set_fd(ssl, fd);
        if (session) SSL_set_session(ssl, session);
        ok = ok && SSL_connect(ssl) == 1 && SSL_write(ssl, request, (int)request_len) == (int)request_len;
        size_t have = 0;
        int64_t want = -1;
        bool status_ok = false;
        while (ok && (want < 0 || (int64_t)have < want)) {
            const int got = SSL_read(ssl, reply + have, (int)(sizeof reply - have));
            if (got <= 0) {
                ok = false;
                break;
            }
            have += (size_t)got;
            char *end = memmem(reply, have, "\r\n\r\n", 4);
            if (want < 0 && end) {
                const size_t head_len = (size_t)(end - reply) + 4;
                want = (int64_t)head_len + parse_head(reply, head_len, &status_ok);
            }
        }
        if (ok && want_resume) {
            /* What came with the answer has the new tickets in it. */
            SSL_SESSION *fresh = SSL_get1_session(ssl);
            if (session) SSL_SESSION_free(session);
            session = fresh;
        }
        if (ok) {
            connected_total++;
            if (SSL_session_reused(ssl)) resumed_total++;
            (void)SSL_shutdown(ssl);
        }
        ERR_clear_error();
        SSL_free(ssl);
        close(fd);
        if (measuring) {
            if (!ok) {
                w->errors++;
            } else {
                const uint64_t took = now_ns() - began;
                w->completed++;
                w->histogram[bucket_of(took)]++;
                if (took > w->max_ns) w->max_ns = took;
                if (!status_ok) w->non_ok++;
            }
        }
    }
    if (session) SSL_SESSION_free(session);
    return NULL;
}
#endif

static void *worker(void *arg) {
    Worker *w = arg;
    int ep = epoll_create1(0);
    if (ep < 0) fatal("epoll_create1");
    Conn *conns = calloc((size_t)w->connections, sizeof(Conn));
    if (!conns) fatal("calloc");
    for (int i = 0; i < w->connections; i++) {
        Conn *c = &conns[i];
        c->fd = socket(AF_INET, SOCK_STREAM, 0);
        if (c->fd < 0) fatal("socket");
        if (connect(c->fd, (struct sockaddr *)&server, sizeof server) != 0) fatal("connect");
        int on = 1;
        setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
#ifdef LOADGEN_TLS
        c->ssl = SSL_new(tls_config);
        SSL_set_fd(c->ssl, c->fd);
        if (SSL_connect(c->ssl) != 1) fatal("SSL_connect");
#endif
        fcntl(c->fd, F_SETFL, fcntl(c->fd, F_GETFL) | O_NONBLOCK);
        struct epoll_event e = {.events = EPOLLIN, .data.ptr = c};
        epoll_ctl(ep, EPOLL_CTL_ADD, c->fd, &e);
    }
    for (int i = 0; i < w->connections; i++) start_request(&conns[i], w);

    struct epoll_event events[1024];
    while (running) {
        int n = epoll_wait(ep, events, 1024, 100);
        for (int i = 0; i < n; i++) {
            Conn *c = events[i].data.ptr;
            if (events[i].events & (EPOLLIN | EPOLLHUP | EPOLLERR)) on_readable(c, w, ep);
        }
    }
    for (int i = 0; i < w->connections; i++) {
#ifdef LOADGEN_TLS
        SSL_free(conns[i].ssl);
#endif
        if (conns[i].fd >= 0) close(conns[i].fd);
    }
    free(conns);
    close(ep);
    return NULL;
}

static uint64_t percentile(const uint64_t *histogram, uint64_t total, double p) {
    uint64_t want = (uint64_t)(p * (double)total);
    if (want >= total) want = total - 1;
    uint64_t seen = 0;
    for (int b = 0; b < BUCKETS; b++) {
        seen += histogram[b];
        if (seen > want) return value_of(b);
    }
    return 0;
}

static void build_request(const char *method, const char *path, const char *body) {
    size_t body_len = body ? strlen(body) : 0;
    request = malloc(1024 + body_len);
    if (body) {
        request_len = (size_t)sprintf(request, "%s %s HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\n\r\n%s", method, path, body_len, body);
    } else {
        request_len = (size_t)sprintf(request, "%s %s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", method, path);
    }
}

/* Runs the command, and polls the port until it answers. */
static int startup(const char *path, char **command) {
    build_request("GET", path, NULL);
    uint64_t started = now_ns();
    pid_t child = fork();
    if (child == 0) {
        execvp(command[0], command);
        perror(command[0]);
        _exit(127);
    }
    int code = 1;
    while (now_ns() - started < 20000000000ull) {
        int status;
        if (waitpid(child, &status, WNOHANG) == child) {
            fprintf(stderr, "the server exited during startup\n");
            return 1;
        }
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        struct timespec nap = {0, 100000};
        if (connect(fd, (struct sockaddr *)&server, sizeof server) == 0 && send(fd, request, request_len, MSG_NOSIGNAL) > 0) {
            char reply[32];
            ssize_t n = recv(fd, reply, sizeof reply, 0);
            if (n > 12 && memcmp(reply + 9, "200", 3) == 0) {
                printf("%.2f\n", (double)(now_ns() - started) / 1e6);
                code = 0;
                close(fd);
                break;
            }
        }
        close(fd);
        nanosleep(&nap, NULL);
    }
    kill(child, SIGTERM);
    struct timespec grace = {0, 200000000};
    nanosleep(&grace, NULL);
    kill(child, SIGKILL);
    waitpid(child, NULL, 0);
    return code;
}

int main(int argc, char **argv) {
    int port = 8080, connections = 64, threads = 4, duration = 10, warmup = 2;
    const char *method = "GET", *path = "/", *body = NULL;
    bool startup_mode = false, new_each = false, resume = false;
    static struct option long_options[] = {{"startup", no_argument, 0, 'S'}, {0, 0, 0, 0}};
    int opt;
    while ((opt = getopt_long(argc, argv, "+p:c:t:d:w:m:u:b:NR", long_options, NULL)) != -1) {
        switch (opt) {
        case 'p': port = atoi(optarg); break;
        case 'c': connections = atoi(optarg); break;
        case 't': threads = atoi(optarg); break;
        case 'd': duration = atoi(optarg); break;
        case 'w': warmup = atoi(optarg); break;
        case 'm': method = optarg; break;
        case 'u': path = optarg; break;
        case 'b': body = optarg; break;
        case 'S': startup_mode = true; break;
        case 'N': new_each = true; break;
        case 'R': resume = true; break;
        default: return 2;
        }
    }
    server.sin_family = AF_INET;
    server.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, "127.0.0.1", &server.sin_addr);
    if (startup_mode) return startup(path, argv + optind);
    build_request(method, path, body);
    if (threads > connections) threads = connections;
#ifdef LOADGEN_TLS
    tls_setup();
    want_resume = resume;
    if (new_each) threads = connections;
#else
    if (new_each || resume) {
        fprintf(stderr, "-N and -R need -DLOADGEN_TLS\n");
        return 2;
    }
#endif

    Worker *workers = calloc((size_t)threads, sizeof(Worker));
    if (!workers) fatal("calloc");
    for (int i = 0; i < threads; i++) {
        workers[i].connections = connections / threads + (i < connections % threads);
#ifdef LOADGEN_TLS
        if (new_each) {
            pthread_create(&workers[i].thread, NULL, new_connections, &workers[i]);
            continue;
        }
#endif
        pthread_create(&workers[i].thread, NULL, worker, &workers[i]);
    }
    sleep((unsigned)warmup);
    measuring = 1;
    uint64_t started = now_ns();
    sleep((unsigned)duration);
    measuring = 0;
    double seconds = (double)(now_ns() - started) / 1e9;
    running = 0;

    static uint64_t histogram[BUCKETS];
    uint64_t completed = 0, errors = 0, non_ok = 0, max_ns = 0;
    for (int i = 0; i < threads; i++) {
        pthread_join(workers[i].thread, NULL);
        completed += workers[i].completed;
        errors += workers[i].errors;
        non_ok += workers[i].non_ok;
        if (workers[i].max_ns > max_ns) max_ns = workers[i].max_ns;
        for (int b = 0; b < BUCKETS; b++) histogram[b] += workers[i].histogram[b];
    }
#ifdef LOADGEN_TLS
    if (new_each) fprintf(stderr, "resumed %llu of %llu\n", (unsigned long long)resumed_total, (unsigned long long)connected_total);
#endif
    if (completed == 0) {
        printf("rps=0 p50_us=0 p90_us=0 p99_us=0 p999_us=0 max_us=0 errors=%llu non_ok=%llu\n", (unsigned long long)errors, (unsigned long long)non_ok);
        return 1;
    }
    printf("rps=%.0f p50_us=%.1f p90_us=%.1f p99_us=%.1f p999_us=%.1f max_us=%.1f errors=%llu non_ok=%llu\n", (double)completed / seconds,
           (double)percentile(histogram, completed, 0.50) / 1e3, (double)percentile(histogram, completed, 0.90) / 1e3, (double)percentile(histogram, completed, 0.99) / 1e3,
           (double)percentile(histogram, completed, 0.999) / 1e3, (double)max_ns / 1e3, (unsigned long long)errors, (unsigned long long)non_ok);
    return 0;
}
