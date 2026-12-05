/* What a collector looks like from a connection that's been kept for a while and has gone by the time it's used: it reads a second request on a connection, and closes it without answering. */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int read_request(int fd) {
    static char buffer[1 << 20];
    size_t have = 0;
    for (;;) {
        const ssize_t got = read(fd, buffer + have, sizeof buffer - have - 1);
        if (got <= 0) return 0;
        have += (size_t)got;
        buffer[have] = 0;
        const char *end = strstr(buffer, "\r\n\r\n");
        if (!end) continue;
        const char *length = strcasestr(buffer, "content-length:");
        const size_t body = length ? (size_t)atol(length + 15) : 0;
        if (have >= (size_t)(end - buffer) + 4 + body) return 1;
    }
}

int main(void) {
    const int server = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (bind(server, (struct sockaddr *)&address, sizeof address) != 0 || listen(server, 16) != 0) return 1;
    socklen_t size = sizeof address;
    getsockname(server, (struct sockaddr *)&address, &size);
    printf("port %d\n", ntohs(address.sin_port));
    fflush(stdout);
    for (;;) {
        const int fd = accept(server, NULL, NULL);
        if (fd < 0) return 1;
        if (read_request(fd)) {
            static const char ANSWER[] = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}";
            if (write(fd, ANSWER, sizeof ANSWER - 1) < 0) return 1;
            puts("answered");
            fflush(stdout);
            if (read_request(fd)) {
                puts("closed on it");
                fflush(stdout);
            }
        }
        close(fd);
    }
}
