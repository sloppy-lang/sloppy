/*
 * Looking up a name and connecting to it, for `fetch` and `net`. Each includes this, as they include websocket.h and sl_sha1.h, so neither links the other.
 *
 * A name is looked up on the blocking pool through `sl_blocking_until`, so the lookup is under the caller's deadline and a task that's cancelled can walk away
 * from it: getaddrinfo can take many seconds and can't be interrupted. The time that's left is then shared out among the name's addresses, so one that nothing
 * answers on can't use up the time of one that would.
 */
#ifndef SL_DIAL_H
#define SL_DIAL_H

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "tasks.h"

/* A lookup, which is the job's until `sl_blocking_until` says it's the caller's again. */
typedef struct SlDialLookup {
    char *host; /* NULL for any address, as a listener can have */
    char port[8];
    struct addrinfo hints, *found;
    int error;
} SlDialLookup;

static void sl_dial_lookup_run(void *arg) {
    SlDialLookup *l = arg;
    l->error = getaddrinfo(l->host, l->port, &l->hints, &l->found);
}

static void sl_dial_lookup_drop(void *arg) {
    SlDialLookup *l = arg;
    if (!l->error && l->found) freeaddrinfo(l->found);
    free(l->host);
    free(l);
}

/* Where `host` is, for sockets of `type`, looked up on the pool, which the caller frees with freeaddrinfo. NULL if it can't be had: `*waited` is SL_FD_TIMEOUT
 * or SL_FD_CANCELLED for a lookup that was walked away from, and otherwise `*error` is getaddrinfo's, or 0 if there were no descriptors or memory to look it
 * up with. An address needs no looking up, which each caller sees to first. */
static struct addrinfo *sl_dial_lookup(const char *host, int port, int type, bool passive, uint64_t deadline, SlFdWait *waited, int *error) {
    *waited = SL_FD_READY;
    *error = 0;
    SlDialLookup *l = calloc(1, sizeof *l);
    char *copy = l && host ? strdup(host) : NULL;
    if (!l || (host && !copy)) {
        free(l);
        return NULL;
    }
    l->host = copy;
    snprintf(l->port, sizeof l->port, "%d", port);
    l->hints = (struct addrinfo){.ai_socktype = type, .ai_flags = passive ? AI_PASSIVE : 0};
    bool failed;
    *waited = sl_blocking_until(sl_dial_lookup_run, sl_dial_lookup_drop, l, deadline, &failed);
    if (failed) {
        sl_dial_lookup_drop(l);
        return NULL;
    }
    if (*waited != SL_FD_READY) return NULL; /* and `l` is the job's */
    *error = l->error;
    struct addrinfo *found = l->error ? NULL : l->found;
    free(l->host);
    free(l);
    return found;
}

/* One address. Its socket, which doesn't block, or -1 with `*error` saying why, and with nothing there if it's being cancelled. */
static int sl_dial_one(const struct sockaddr *address, socklen_t size, uint64_t give_up, int *error) {
    *error = 0;
    const int fd = sl_io_socket(address->sa_family, SOCK_STREAM);
    if (fd < 0) {
        *error = errno;
        return -1;
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    int on = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    if (sl_io_connect(fd, address, size) == 0) {
        sl_fd_register(fd);
        return fd;
    }
    if (errno != EINPROGRESS) {
        *error = errno;
        sl_io_close(fd);
        return -1;
    }
    /* Only now: a socket with nothing on it yet looks hung up. */
    sl_fd_register(fd);
    int failed = 0;
    const SlFdWait waited = sl_fd_wait_connect(fd, give_up, &failed);
    if (waited == SL_FD_READY && failed == 0) return fd;
    *error = waited == SL_FD_TIMEOUT ? ETIMEDOUT : failed;
    sl_fd_forget(fd);
    sl_io_close(fd);
    return -1;
}

/* A socket connected to the first of `addresses` that answers by `deadline`, or 0 for no limit. -1 if none did, with `*error` saying why the last one that
 * said anything didn't, and nothing there if it's being cancelled. */
static int sl_dial(const struct addrinfo *addresses, uint64_t deadline, int *error) {
    int remaining = 0;
    for (const struct addrinfo *a = addresses; a; a = a->ai_next) remaining++;
    int fd = -1;
    *error = 0;
    for (const struct addrinfo *a = addresses; a && fd < 0; a = a->ai_next, remaining--) {
        /* Each gets its share of the time left. */
        uint64_t give_up = 0;
        if (deadline) {
            const uint64_t now = sl_now_ns();
            give_up = now >= deadline ? now : now + (deadline - now) / (uint64_t)remaining;
        }
        int why = 0;
        fd = sl_dial_one(a->ai_addr, a->ai_addrlen, give_up, &why);
        if (fd < 0 && sl_unwinding) break;
        if (fd < 0 && why) *error = why;
    }
    return fd;
}

#endif
