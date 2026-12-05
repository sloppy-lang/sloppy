/*
 * A TLS server that does what `openssl s_server` won't, for tests/net/tls.slop. It listens on a port of the system's choosing, says `port N`, and takes one
 * connection after another. What it does with each is the mode it was started in:
 *
 *   after   Reads until the client says goodbye, then goes on writing, as TLS 1.3 lets it: a line, a change of keys that asks the client for the same, and two more
 *           lines, with a pause for the client's answer to arrive if it sends one. Then its own goodbye.
 *   stall   Reads nothing for a second and a half, so that a large write to it runs out of time part-way. Then reads everything, and says how many bytes of each
 *           of `a` and `b` came, and how many of anything else, once the client has said goodbye or gone.
 *   late    Reads nothing for 0.3 seconds, so that a large write to it fills the socket, then reads to the end and says how many bytes came and whether the client
 *           said goodbye.
 *   cutkeys Reads nothing, so that a large write to it runs out of time part-way. After a second and a half it writes a line, a change of keys that asks the
 *           client for the same, and two more lines, then its goodbye.
 *
 *   tls_peer MODE CERT KEY
 */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/ssl.h>

static void say(SSL *ssl, const char *text) { SSL_write(ssl, text, (int)strlen(text)); }

static void after(SSL *ssl) {
    char buffer[4096];
    while (SSL_read(ssl, buffer, sizeof buffer) > 0) {}
    if (!(SSL_get_shutdown(ssl) & SSL_RECEIVED_SHUTDOWN)) return; /* it went without saying so, and there's nobody to write to */
    say(ssl, "after your goodbye\n");
    SSL_key_update(ssl, SSL_KEY_UPDATE_REQUESTED);
    say(ssl, "with new keys\n");
    usleep(200000);
    say(ssl, "and again\n");
    SSL_shutdown(ssl);
}

static void stall(SSL *ssl) {
    usleep(1500000);
    long a = 0, b = 0, other = 0;
    char buffer[65536];
    int got;
    while ((got = SSL_read(ssl, buffer, sizeof buffer)) > 0) {
        for (int i = 0; i < got; i++) {
            if (buffer[i] == 'a') {
                a++;
            } else if (buffer[i] == 'b') {
                b++;
            } else {
                other++;
            }
        }
    }
    char said[128];
    snprintf(said, sizeof said, "a %ld b %ld other %ld\n", a, b, other);
    fputs(said, stdout); /* for the script too, as a client that was cut off may not be there to hear it */
    fflush(stdout);
    say(ssl, said);
    SSL_shutdown(ssl);
}

static void late(SSL *ssl) {
    usleep(300000);
    long bytes = 0;
    char buffer[65536];
    int got;
    while ((got = SSL_read(ssl, buffer, sizeof buffer)) > 0) bytes += got;
    char said[300];
    if (SSL_get_shutdown(ssl) & SSL_RECEIVED_SHUTDOWN) {
        snprintf(said, sizeof said, "%ld bytes and a goodbye\n", bytes);
    } else {
        const char *reason = ERR_reason_error_string(ERR_peek_last_error());
        snprintf(said, sizeof said, "%ld bytes and no goodbye: %s\n", bytes, reason ? reason : "the connection ended");
    }
    ERR_clear_error();
    fputs(said, stdout); /* for the script too, as a client that only writes doesn't hear it */
    fflush(stdout);
    say(ssl, said);
    SSL_shutdown(ssl);
}

static void cutkeys(SSL *ssl) {
    usleep(1500000);
    say(ssl, "keys next\n");
    SSL_key_update(ssl, SSL_KEY_UPDATE_REQUESTED);
    say(ssl, "with new keys\n");
    usleep(200000);
    say(ssl, "and again\n");
    SSL_shutdown(ssl);
    char buffer[65536];
    while (recv(SSL_get_fd(ssl), buffer, sizeof buffer, 0) > 0) {} /* what the client sent, unread, so closing doesn't reset the connection under what it has to read */
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    signal(SIGPIPE, SIG_IGN);
    SSL_CTX *context = SSL_CTX_new(TLS_server_method());
    if (!context || SSL_CTX_use_certificate_file(context, argv[2], SSL_FILETYPE_PEM) != 1 || SSL_CTX_use_PrivateKey_file(context, argv[3], SSL_FILETYPE_PEM) != 1) return 1;
    SSL_CTX_set_min_proto_version(context, TLS1_3_VERSION);
    const int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof at;
    if (listener < 0 || bind(listener, (struct sockaddr *)&at, sizeof at) != 0 || listen(listener, 8) != 0 || getsockname(listener, (struct sockaddr *)&at, &size) != 0) return 1;
    printf("port %d\n", ntohs(at.sin_port));
    fflush(stdout);
    for (;;) {
        const int fd = accept(listener, NULL, NULL);
        if (fd < 0) return 1;
        SSL *ssl = SSL_new(context);
        SSL_set_fd(ssl, fd);
        if (SSL_accept(ssl) == 1) {
            if (strcmp(argv[1], "after") == 0) {
                after(ssl);
            } else if (strcmp(argv[1], "late") == 0) {
                late(ssl);
            } else if (strcmp(argv[1], "cutkeys") == 0) {
                cutkeys(ssl);
            } else {
                stall(ssl);
            }
        }
        SSL_free(ssl);
        close(fd);
    }
}
