/*
 * A resolver of the test's own, standing in for libc's, so that looking up a name can hang or fail on purpose and nothing asks a real name server. Only `localhost` gets through.
 * And how long the thread has waited for a CPU, for what other tasks have to wait for.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <netdb.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

#include "names.h"

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **found) {
    static int (*real)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
    if (!real) real = dlsym(RTLD_NEXT, "getaddrinfo");
    if (strcmp(node, "hang.invalid") == 0) {
        /* Long enough to outlast what's waiting, and short enough to be over before the test is. */
        const struct timespec wait = {1, 0};
        nanosleep(&wait, NULL);
    }
    if (strcmp(node, "localhost") == 0) return real(node, service, hints, found);
    return EAI_NONAME;
}

/* How long this thread has spent ready to run and waiting for a CPU, from the kernel's scheduler, in milliseconds, or 0 where that isn't known. What a loaded
 * machine adds to a wait is that, and not anything a task here did. */
int64_t queued_ms(void) {
    FILE *f = fopen("/proc/thread-self/schedstat", "r");
    if (!f) return 0;
    unsigned long long running = 0, waiting = 0;
    const int got = fscanf(f, "%llu %llu", &running, &waiting);
    fclose(f);
    return got == 2 ? (int64_t)(waiting / 1000000) : 0;
}
