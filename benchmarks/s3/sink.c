/*
 * The other end of the S3 benchmark: just enough of S3 for `put`, `get`, `stream` and `putFile`, with no hashing and nothing kept, so what's measured is the
 * client. And a client in C that only sends, to show what the sink itself can take.
 *
 *   sink serve PORT [CERT KEY]          serves on 127.0.0.1:PORT, over TLS if given a certificate, a thread per connection. A body is read and thrown away; a
 *                                       GET is answered with SINK_GET_SIZE bytes (8 MiB), the same buffer each time
 *   sink blast PORT COUNT SIZE [tls]    PUTs COUNT bodies of SIZE bytes on one connection, from one buffer, 1 MiB to a write(), or to an SSL_write over TLS
 *                                       without checking the certificate; prints the rate and its own CPU time
 *
 * What it answers: PUT of a bucket or object is 200 with an ETag; POST ?uploads is an UploadId; POST ?uploadId= is a finished upload; DELETE is 204; GET and
 * HEAD of anything are the one object. An `Expect: 100-continue` gets its 100 first, as curl sends one for a big body.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/ssl.h>

#define ROOM (1 << 20)
#define HEAD_ROOM 65536

static SSL_CTX *server_tls;
static char *object;
static size_t object_size = 8 << 20;

typedef struct Conn {
    int fd;
    SSL *ssl;
    char head[HEAD_ROOM];
    size_t have; /* bytes in head[] */
} Conn;

static ssize_t conn_read(Conn *c, char *into, size_t room) {
    if (c->ssl) {
        size_t got = 0;
        if (SSL_read_ex(c->ssl, into, room, &got) == 1) return (ssize_t)got;
        return SSL_get_error(c->ssl, 0) == SSL_ERROR_ZERO_RETURN ? 0 : -1;
    }
    for (;;) {
        const ssize_t got = read(c->fd, into, room);
        if (got >= 0 || errno != EINTR) return got;
    }
}

static bool conn_write(Conn *c, const char *from, size_t len) {
    while (len > 0) {
        size_t wrote = 0;
        if (c->ssl) {
            if (SSL_write_ex(c->ssl, from, len, &wrote) != 1) return false;
        } else {
            const ssize_t n = send(c->fd, from, len, MSG_NOSIGNAL);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
            wrote = (size_t)n;
        }
        from += wrote;
        len -= wrote;
    }
    return true;
}

static const char *header(const char *head, size_t len, const char *name, size_t *value_len) {
    const size_t n = strlen(name);
    for (const char *at = head; at < head + len;) {
        const char *end = memmem(at, (size_t)(head + len - at), "\r\n", 2);
        if (!end) break;
        if ((size_t)(end - at) > n + 1 && strncasecmp(at, name, n) == 0 && at[n] == ':') {
            const char *v = at + n + 1;
            while (*v == ' ') v++;
            *value_len = (size_t)(end - v);
            return v;
        }
        at = end + 2;
    }
    return NULL;
}

static void *serve_one(void *arg) {
    Conn *c = arg;
    char *body = malloc(ROOM);
    char reply[1024];
    for (;;) {
        char *end = NULL;
        while (!(end = memmem(c->head, c->have, "\r\n\r\n", 4))) {
            if (c->have == HEAD_ROOM) goto done;
            const ssize_t got = conn_read(c, c->head + c->have, HEAD_ROOM - c->have);
            if (got <= 0) goto done;
            c->have += (size_t)got;
        }
        const size_t head_len = (size_t)(end - c->head) + 4;
        size_t vlen = 0;
        const char *v = header(c->head, head_len, "content-length", &vlen);
        uint64_t length = v ? strtoull(v, NULL, 10) : 0;
        const bool expect = header(c->head, head_len, "expect", &vlen) != NULL;
        char method[16] = {0};
        sscanf(c->head, "%15s", method);
        const char *target = strchr(c->head, ' ');
        const char *target_end = target ? strchr(target + 1, ' ') : NULL;
        const bool uploads = target && target_end && memmem(target, (size_t)(target_end - target), "?uploads", 8);
        const bool upload_id = target && target_end && memmem(target, (size_t)(target_end - target), "uploadId=", 9);
        /* What came with the head is the body's start. */
        size_t extra = c->have - head_len;
        memmove(c->head, c->head + head_len, extra);
        c->have = extra;
        if (expect && !conn_write(c, "HTTP/1.1 100 Continue\r\n\r\n", 25)) goto done;
        uint64_t taken = extra < length ? extra : length;
        c->have -= (size_t)taken;
        memmove(c->head, c->head + taken, c->have);
        while (taken < length) {
            const uint64_t want = length - taken < ROOM ? length - taken : ROOM;
            const ssize_t got = conn_read(c, body, (size_t)want);
            if (got <= 0) goto done;
            taken += (uint64_t)got;
        }
        int n;
        if (strcmp(method, "GET") == 0 || strcmp(method, "HEAD") == 0) {
            n = snprintf(reply, sizeof reply,
                         "HTTP/1.1 200 OK\r\nContent-Length: %zu\r\nContent-Type: application/octet-stream\r\nETag: \"0123456789abcdef\"\r\n"
                         "Last-Modified: Wed, 21 Oct 2015 07:28:00 GMT\r\nx-amz-request-id: SINK\r\n\r\n",
                         object_size);
            if (!conn_write(c, reply, (size_t)n)) goto done;
            if (strcmp(method, "GET") == 0 && !conn_write(c, object, object_size)) goto done;
            continue;
        }
        const char *xml = "";
        if (strcmp(method, "POST") == 0 && uploads) {
            xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><InitiateMultipartUploadResult><Bucket>bench</Bucket><Key>k</Key><UploadId>SINKUPLOAD</UploadId></InitiateMultipartUploadResult>";
        } else if (strcmp(method, "POST") == 0 && upload_id) {
            xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><CompleteMultipartUploadResult><Bucket>bench</Bucket><Key>k</Key><ETag>\"x-1\"</ETag></CompleteMultipartUploadResult>";
        }
        const char *status = strcmp(method, "DELETE") == 0 ? "204 No Content" : "200 OK";
        n = snprintf(reply, sizeof reply, "HTTP/1.1 %s\r\nContent-Length: %zu\r\nETag: \"0123456789abcdef\"\r\nx-amz-request-id: SINK\r\n\r\n%s", status, strlen(xml), xml);
        if (!conn_write(c, reply, (size_t)n)) goto done;
    }
done:
    if (c->ssl) SSL_free(c->ssl);
    close(c->fd);
    free(body);
    free(c);
    return NULL;
}

static int listen_on(int port) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    const int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (bind(fd, (struct sockaddr *)&at, sizeof at) != 0 || listen(fd, 128) != 0) {
        perror("listen");
        exit(1);
    }
    return fd;
}

static int serve(int port, const char *cert, const char *key) {
    if (cert) {
        server_tls = SSL_CTX_new(TLS_server_method());
        SSL_CTX_set_min_proto_version(server_tls, TLS1_3_VERSION);
        if (SSL_CTX_use_certificate_chain_file(server_tls, cert) != 1 || SSL_CTX_use_PrivateKey_file(server_tls, key, SSL_FILETYPE_PEM) != 1) {
            ERR_print_errors_fp(stderr);
            return 1;
        }
    }
    const char *size = getenv("SINK_GET_SIZE");
    if (size) object_size = strtoull(size, NULL, 10);
    object = malloc(object_size);
    for (size_t i = 0; i < object_size; i++) object[i] = (char)(i * 2654435761u >> 24);
    const int listener = listen_on(port);
    for (;;) {
        const int fd = accept(listener, NULL, NULL);
        if (fd < 0) continue;
        const int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        Conn *c = calloc(1, sizeof *c);
        c->fd = fd;
        if (server_tls) {
            c->ssl = SSL_new(server_tls);
            SSL_set_fd(c->ssl, fd);
            if (SSL_accept(c->ssl) != 1) {
                SSL_free(c->ssl);
                close(fd);
                free(c);
                continue;
            }
        }
        pthread_t thread;
        pthread_create(&thread, NULL, serve_one, c);
        pthread_detach(thread);
    }
}

static int blast(int port, long count, size_t size, bool tls) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (connect(fd, (struct sockaddr *)&at, sizeof at) != 0) {
        perror("connect");
        return 1;
    }
    /* As fetch does, or the last short piece of each body waits on the other end's delayed ACK. */
    const int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    Conn *c = calloc(1, sizeof *c);
    c->fd = fd;
    if (tls) {
        SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
        c->ssl = SSL_new(ctx);
        SSL_set_fd(c->ssl, fd);
        if (SSL_connect(c->ssl) != 1) {
            ERR_print_errors_fp(stderr);
            return 1;
        }
    }
    char *data = malloc(size);
    memset(data, 'x', size);
    char head[256];
    struct timespec began, ended;
    clock_gettime(CLOCK_MONOTONIC, &began);
    for (long i = 0; i < count; i++) {
        const int n = snprintf(head, sizeof head, "PUT /bench/obj-%ld HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %zu\r\n\r\n", i % 16, size);
        if (!conn_write(c, head, (size_t)n)) return 1;
        for (size_t sent = 0; sent < size; sent += ROOM) {
            if (!conn_write(c, data + sent, size - sent < ROOM ? size - sent : ROOM)) return 1;
        }
        /* The answer, which is one small read. */
        char *end = NULL;
        while (!(end = memmem(c->head, c->have, "\r\n\r\n", 4))) {
            const ssize_t got = conn_read(c, c->head + c->have, HEAD_ROOM - c->have);
            if (got <= 0) return 1;
            c->have += (size_t)got;
        }
        c->have = 0; /* the answer's body is empty */
    }
    clock_gettime(CLOCK_MONOTONIC, &ended);
    const double seconds = (double)(ended.tv_sec - began.tv_sec) + (double)(ended.tv_nsec - began.tv_nsec) / 1e9;
    struct rusage used;
    getrusage(RUSAGE_SELF, &used);
    const double bytes = (double)count * (double)size;
    printf("mode=blast tls=%d requests=%ld bytes=%.0f seconds=%.3f mib_per_s=%.1f user_s=%.3f system_s=%.3f\n", tls, count, bytes, seconds, bytes / seconds / 1048576.0,
           (double)used.ru_utime.tv_sec + (double)used.ru_utime.tv_usec / 1e6, (double)used.ru_stime.tv_sec + (double)used.ru_stime.tv_usec / 1e6);
    return 0;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (argc >= 3 && strcmp(argv[1], "serve") == 0) return serve(atoi(argv[2]), argc >= 5 ? argv[3] : NULL, argc >= 5 ? argv[4] : NULL);
    if (argc >= 5 && strcmp(argv[1], "blast") == 0) return blast(atoi(argv[2]), atol(argv[3]), strtoull(argv[4], NULL, 10), argc >= 6);
    fprintf(stderr, "sink serve PORT [CERT KEY] | sink blast PORT COUNT SIZE [tls]\n");
    return 2;
}
