/*
 * A resolver of the test's own, standing in for libc's, as tests/fetch/names.c does, so that a name can hang or have two addresses on purpose and nothing asks
 * a real name server. `localhost` and addresses get through. And a port where connecting never finishes, as tests/fetch/hostile.c makes one.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "lookups.h"

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **found) {
    static int (*real)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
    if (!real) real = dlsym(RTLD_NEXT, "getaddrinfo");
    if (!node || strcmp(node, "localhost") == 0 || (hints && (hints->ai_flags & AI_NUMERICHOST))) return real(node, service, hints, found);
    if (strcmp(node, "hang.invalid") == 0) {
        /* Long enough to outlast what's waiting, and short enough to be over before the test is. */
        const struct timespec wait = {2, 0};
        nanosleep(&wait, NULL);
    }
    /* Two addresses, which are both loopback, so both are wherever the port says. */
    if (strcmp(node, "twice.invalid") == 0) {
        struct addrinfo numeric = {.ai_family = AF_INET, .ai_socktype = hints ? hints->ai_socktype : 0, .ai_flags = AI_NUMERICHOST}, *second;
        int error = real("127.0.0.1", service, &numeric, found);
        if (error) return error;
        error = real("127.0.0.1", service, &numeric, &second);
        if (error) {
            freeaddrinfo(*found);
            return error;
        }
        (*found)->ai_next = second;
        return 0;
    }
    return EAI_NONAME;
}

/* Opens the FIFO in NET_CERT_FIFO to write and closes it, so whatever's waiting to read it reads its end. */
void release_cert_fifo(void) {
    const char *path = getenv("NET_CERT_FIFO");
    const int fd = path ? open(path, O_WRONLY | O_NONBLOCK) : -1;
    if (fd >= 0) close(fd);
}

int64_t blackhole_port(void) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof address;
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof address) != 0 || listen(fd, 0) != 0 || getsockname(fd, (struct sockaddr *)&address, &size) != 0) return -1;
    /* With nothing accepted, a queue this short is full after a few, and the system drops what tries to connect after them. */
    for (int i = 0; i < 8; i++) {
        const int filler = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
        (void)!connect(filler, (struct sockaddr *)&address, sizeof address);
        const struct timespec wait = {0, 5000000};
        nanosleep(&wait, NULL);
    }
    return ntohs(address.sin_port);
}
