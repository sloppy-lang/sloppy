/*
 * A TLS client that misbehaves on purpose, in ways curl and openssl s_client won't, for tests/tls/test.sh. It drives OpenSSL through memory, so that it decides
 * exactly which bytes reach the socket and when.
 *
 *   client PORT hello-then-stall     sends its first flight, reads the answer, and never finishes the handshake
 *   client PORT half-record          finishes the handshake, sends half of one record, then closes
 *   client PORT half-record-hold N   the same, and stays for N seconds instead of closing
 *   client PORT stall-reading PATH N asks for PATH, doesn't read the answer for N seconds once it's started arriving, and then says how much of it there was
 *   client PORT read-slowly PATH     asks for PATH with `Connection: close`, waits until the answer stops piling up in the socket, and then reads it all
 *   client PORT trickle PATH         the same, reading 16 KiB at most each millisecond from the start, so the server's socket stays full to the end
 *   client PORT wait-for-goodbye     finishes the handshake, then waits to hear how the connection ends
 *   client PORT ask-to-close         asks for /hello with `Connection: close`, and says how the connection ends
 *   client PORT pipeline COUNT       sends COUNT requests in one go, as a record each, and counts the answers
 *   client PORT one-record COUNT     sends COUNT requests in one record, and counts the answers
 *   client PORT with-finished        sends a request in the same packet as the end of its handshake
 *   client PORT say-goodbye          says close_notify first, and waits to hear one back with the socket still open
 *   client PORT key-update           asks the server to change keys, and then asks it for something
 *   client PORT key-update-small     the same, having asked for records of at most 4096 bytes, which OpenSSL can't hand the kernel
 *   client PORT renegotiate          on TLS 1.2, asks for another handshake on the same connection
 *
 * It prints what it saw and exits with 0, or with 1 if it couldn't do its part.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

static int fd;
static SSL *ssl;
static BIO *to_server, *from_server;

/* Sends what OpenSSL wrote, or up to `limit` bytes of it. */
static void flush_to_server(size_t limit) {
    char buffer[65536];
    int waiting;
    while ((waiting = BIO_read(to_server, buffer, sizeof buffer)) > 0) {
        size_t send_now = (size_t)waiting < limit ? (size_t)waiting : limit;
        size_t sent = 0;
        while (sent < send_now) {
            ssize_t n = send(fd, buffer + sent, send_now - sent, MSG_NOSIGNAL);
            if (n <= 0) return;
            sent += (size_t)n;
        }
        limit -= send_now;
    }
}

static bool trickling; /* reading 16 KiB at most each millisecond */

/* Waits for bytes from the server for OpenSSL. False if it hung up, or had nothing to say within the time. */
static bool feed_from_server(int timeout_ms) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    if (poll(&p, 1, timeout_ms) != 1) return false;
    char buffer[65536];
    if (trickling) usleep(1000);
    ssize_t got = recv(fd, buffer, trickling ? 16384 : sizeof buffer, 0);
    if (got <= 0) return false;
    BIO_write(from_server, buffer, (int)got);
    return true;
}

/* Waits, without reading, until at least `least` bytes are in the socket and that hasn't changed for `quiet_ms`, or for 30 s at most. That's when the answer
 * has started to arrive, or when the server can't send any more of it, however long a loaded machine takes to get there. */
static void wait_for_waiting(int least, int quiet_ms) {
    int last = -1, still_ms = 0;
    for (int waited = 0; waited < 30000; waited += 10) {
        int waiting = 0;
        if (ioctl(fd, FIONREAD, &waiting) != 0) return;
        still_ms = waiting == last ? still_ms + 10 : 0;
        last = waiting;
        if (waiting >= least && still_ms >= quiet_ms) return;
        usleep(10000);
    }
}

static void ask_for_hello(const char *more) {
    char request[128];
    snprintf(request, sizeof request, "GET /hello HTTP/1.1\r\nHost: x\r\n%s\r\n", more);
    if (SSL_write(ssl, request, (int)strlen(request)) <= 0) {
        puts("can't write");
        exit(1);
    }
}

static int count_answers(void) {
    char *all = calloc(1, 1 << 20);
    size_t have = 0;
    for (;;) {
        int got = SSL_read(ssl, all + have, (1 << 20) - 1 - (int)have);
        if (got > 0) {
            have += (size_t)got;
        } else if (SSL_get_error(ssl, got) == SSL_ERROR_WANT_READ) {
            flush_to_server(SIZE_MAX);
            if (!feed_from_server(5000)) break;
        } else {
            break;
        }
    }
    int answers = 0;
    for (const char *at = all; (at = strstr(at, "hello over TLS")) != NULL; at++) answers++;
    free(all);
    return answers;
}

static void connect_to(int port) {
    fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        perror("connect");
        exit(1);
    }
    SSL_CTX *config = SSL_CTX_new(TLS_client_method());
    ssl = SSL_new(config);
    to_server = BIO_new(BIO_s_mem());
    from_server = BIO_new(BIO_s_mem());
    SSL_set_bio(ssl, from_server, to_server);
    SSL_set_connect_state(ssl);
}

/* Leaves the end of it unsent, for the caller to send with something else. */
static void finish_handshake_unsent(void) {
    while (SSL_do_handshake(ssl) != 1) {
        flush_to_server(SIZE_MAX);
        if (!feed_from_server(5000)) {
            puts("handshake failed");
            exit(1);
        }
    }
}

static void finish_handshake(void) {
    finish_handshake_unsent();
    flush_to_server(SIZE_MAX);
}

static void write_request(const char *text) {
    if (SSL_write(ssl, text, (int)strlen(text)) <= 0) {
        puts("can't write");
        exit(1);
    }
}

/* Hears the rest of the connection, and says how it ended. */
static void read_to_the_end(int timeout_ms, size_t *total) {
    char buffer[65536];
    for (;;) {
        int got = SSL_read(ssl, buffer, sizeof buffer);
        if (got > 0) {
            if (total) *total += (size_t)got;
            continue;
        }
        int error = SSL_get_error(ssl, got);
        if (error == SSL_ERROR_ZERO_RETURN) {
            puts("close_notify");
            return;
        }
        if (error != SSL_ERROR_WANT_READ) {
            puts("broken");
            return;
        }
        flush_to_server(SIZE_MAX);
        if (!feed_from_server(timeout_ms)) {
            puts("hung up without close_notify");
            return;
        }
    }
}

int main(int argc, char **argv) {
    if (argc < 3) return 1;
    connect_to(atoi(argv[1]));
    const char *what = argv[2];
    if (strcmp(what, "key-update-small") == 0) SSL_set_tlsext_max_fragment_length(ssl, TLSEXT_max_fragment_length_4096);
    if (strcmp(what, "hello-then-stall") == 0) {
        (void)SSL_do_handshake(ssl);
        flush_to_server(SIZE_MAX);
        if (!feed_from_server(5000)) {
            puts("no answer to the hello");
            return 1;
        }
        /* Everything after the server's flight is left unsent. The server has to give up on its own. */
        char buffer[4096];
        for (;;) {
            ssize_t got = recv(fd, buffer, sizeof buffer, 0);
            if (got <= 0) break;
        }
        puts("server hung up");
    } else if (strcmp(what, "half-record") == 0) {
        finish_handshake();
        write_request("GET /hello HTTP/1.1\r\nHost: x\r\n\r\n");
        flush_to_server(10);
    } else if (strcmp(what, "half-record-hold") == 0) {
        finish_handshake();
        write_request("GET /hello HTTP/1.1\r\nHost: x\r\n\r\n");
        flush_to_server(10);
        sleep((unsigned)atoi(argv[3]));
    } else if (strcmp(what, "with-finished") == 0) {
        finish_handshake_unsent();
        ask_for_hello("Connection: close\r\n");
        flush_to_server(SIZE_MAX);
        printf("%d answers\n", count_answers());
    } else if (strcmp(what, "say-goodbye") == 0) {
        finish_handshake();
        (void)SSL_shutdown(ssl);
        flush_to_server(SIZE_MAX);
        read_to_the_end(3000, NULL);
    } else if (strcmp(what, "key-update") == 0 || strcmp(what, "key-update-small") == 0) {
        finish_handshake();
        SSL_key_update(ssl, SSL_KEY_UPDATE_REQUESTED);
        ask_for_hello("Connection: close\r\n");
        flush_to_server(SIZE_MAX);
        printf("%d answers\n", count_answers());
    } else if (strcmp(what, "renegotiate") == 0) {
        SSL_set_max_proto_version(ssl, TLS1_2_VERSION);
        finish_handshake();
        SSL_renegotiate(ssl);
        bool again = false;
        for (int tries = 0; tries < 50 && !again; tries++) {
            again = SSL_do_handshake(ssl) == 1 && !SSL_renegotiate_pending(ssl);
            flush_to_server(SIZE_MAX);
            if (!again && !feed_from_server(300)) break;
        }
        puts(again ? "renegotiated" : "refused");
    } else if (strcmp(what, "stall-reading") == 0) {
        finish_handshake();
        char request[256];
        snprintf(request, sizeof request, "GET %s HTTP/1.1\r\nHost: x\r\n\r\n", argv[3]);
        write_request(request);
        flush_to_server(SIZE_MAX);
        /* From when the answer starts arriving, as making it can take a loaded machine longer than this waits. However long this takes, it isn't reading what
         * the server is trying to send. */
        wait_for_waiting(65536, 0);
        sleep((unsigned)atoi(argv[4]));
        size_t total = 0;
        read_to_the_end(1000, &total);
        printf("%zu bytes\n", total);
    } else if (strcmp(what, "read-slowly") == 0 || strcmp(what, "trickle") == 0) {
        finish_handshake();
        char request[256];
        snprintf(request, sizeof request, "GET %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", argv[3]);
        write_request(request);
        flush_to_server(SIZE_MAX);
        trickling = what[0] == 't';
        if (!trickling) wait_for_waiting(65536, 300); /* the server has made it, and can't send any more until this reads */
        size_t total = 0;
        read_to_the_end(5000, &total);
        printf("%zu bytes\n", total);
    } else if (strcmp(what, "wait-for-goodbye") == 0) {
        finish_handshake();
        puts("connected");
        fflush(stdout);
        read_to_the_end(20000, NULL);
    } else if (strcmp(what, "ask-to-close") == 0) {
        finish_handshake();
        write_request("GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        flush_to_server(SIZE_MAX);
        size_t total = 0;
        read_to_the_end(5000, &total);
        printf("%zu bytes\n", total);
    } else if (strcmp(what, "pipeline") == 0) {
        finish_handshake();
        int count = atoi(argv[3]);
        for (int i = 0; i < count; i++) ask_for_hello(i + 1 == count ? "Connection: close\r\n" : "");
        flush_to_server(SIZE_MAX);
        printf("%d answers\n", count_answers());
    } else if (strcmp(what, "one-record") == 0) {
        finish_handshake();
        int count = atoi(argv[3]);
        char *requests = malloc((size_t)count * 64);
        requests[0] = 0;
        for (int i = 0; i < count; i++) strcat(requests, i + 1 == count ? "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" : "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n");
        write_request(requests);
        flush_to_server(SIZE_MAX);
        printf("%d answers\n", count_answers());
        free(requests);
    } else {
        return 1;
    }
    close(fd);
    return 0;
}
