/* A bus that isn't one, for what a real bus would never send: junk_bus SOCKET FILE...
 *
 * It listens on SOCKET, takes one connection, says yes to SASL EXTERNAL, and then for each FILE reads one whole message from the client and answers with the
 * file's bytes, whatever they are. After the last it reads until the client hangs up. A test writes the files, so it decides what comes back to each call. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int client;

static void must(int ok, const char *what) {
    if (!ok) {
        perror(what);
        exit(1);
    }
}

static void read_exactly(char *into, size_t count) {
    while (count > 0) {
        const ssize_t got = read(client, into, count);
        must(got > 0, "read");
        into += got;
        count -= (size_t)got;
    }
}

static void write_all(const char *from, size_t count) {
    while (count > 0) {
        const ssize_t wrote = write(client, from, count);
        if (wrote <= 0) return; /* the client hung up, which some tests mean it to */
        from += wrote;
        count -= (size_t)wrote;
    }
}

static uint32_t le32(const unsigned char *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

/* One message from the client, which is always little-endian. */
static void read_message(void) {
    unsigned char head[16];
    read_exactly((char *)head, sizeof head);
    const uint32_t body = le32(head + 4), fields = le32(head + 12);
    size_t rest = (fields + 7) / 8 * 8 + body;
    char skip[4096];
    while (rest > 0) {
        const size_t some = rest < sizeof skip ? rest : sizeof skip;
        read_exactly(skip, some);
        rest -= some;
    }
}

/* SASL a byte at a time, so that nothing of the first message is read with it. */
static void authenticate(void) {
    char line[512];
    size_t at = 0;
    char c;
    read_exactly(&c, 1); /* the NUL a client starts with */
    for (;;) {
        read_exactly(&c, 1);
        if (c != '\n') {
            if (at < sizeof line - 1) line[at++] = c;
            continue;
        }
        line[at] = 0;
        at = 0;
        if (strncmp(line, "AUTH EXTERNAL", 13) == 0) write_all("DATA\r\n", 6);
        else if (strncmp(line, "DATA", 4) == 0) write_all("OK 0123456789abcdef0123456789abcdef\r\n", 37);
        else if (strncmp(line, "BEGIN", 5) == 0) return;
        else write_all("ERROR\r\n", 7);
    }
}

int main(int argc, char **argv) {
    must(argc >= 2, "usage: junk_bus SOCKET FILE...");
    alarm(30);
    const int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    must(listener >= 0, "socket");
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    must(strlen(argv[1]) < sizeof a.sun_path, "the socket's path is too long");
    strcpy(a.sun_path, argv[1]);
    unlink(argv[1]);
    must(bind(listener, (struct sockaddr *)&a, sizeof a) == 0, "bind");
    must(listen(listener, 1) == 0, "listen");
    printf("listening\n");
    fflush(stdout);
    client = accept(listener, NULL, NULL);
    must(client >= 0, "accept");
    authenticate();
    for (int i = 2; i < argc; i++) {
        read_message();
        FILE *f = fopen(argv[i], "rb");
        must(f != NULL, argv[i]);
        char buffer[65536];
        size_t got;
        while ((got = fread(buffer, 1, sizeof buffer, f)) > 0) write_all(buffer, got);
        fclose(f);
    }
    char drain[4096];
    while (read(client, drain, sizeof drain) > 0) {}
    unlink(argv[1]);
    return 0;
}
