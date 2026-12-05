#include <arpa/inet.h>
#include <fcntl.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include "stress.h"

void stress_die_after(int64_t seconds) { alarm((unsigned)seconds); }
void stress_make_fifo(const char *path) {
    unlink(path);
    if (mkfifo(path, 0600) != 0) abort();
}
void stress_remove(const char *path) { unlink(path); }
void stress_set_env(const char *name, const char *value) { setenv(name, value, 1); }
static int64_t length_calls;
int64_t stress_length(const char *text) {
    length_calls++;
    return (int64_t)strlen(text);
}
int64_t stress_length_calls(void) { return length_calls; }

extern int64_t sl_timers_pending(void) __attribute__((weak));
int64_t stress_timers_pending(void) { return sl_timers_pending ? sl_timers_pending() : -1; }

void stress_ask_then_stop(int64_t port) {
    pid_t parent = getpid();
    if (fork() != 0) return;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    char reply[33] = {0};
    if (connect(fd, (struct sockaddr *)&address, sizeof address) == 0) (void)!read(fd, reply, sizeof reply - 1);
    (void)!write(1, reply, strlen(reply));
    (void)!write(1, "\n", 1);
    kill(parent, SIGTERM);
    _exit(0);
}

void stress_limit_address_space(int64_t megabytes) {
#ifdef __GLIBC__
    /* A malloc that fails has glibc try again in an arena of its own, which reserves 64 MB of address space for good if there's room for it then. Whether there
     * is depends on what else was mapped at that moment, so in 2 of about 130 runs on a loaded machine, half of 128 MB went to it and 31 connections got a stack
     * instead of about 90. One arena makes that the same every time. */
    mallopt(M_ARENA_MAX, 1);
#endif
    struct rlimit limit = {.rlim_cur = (rlim_t)megabytes * 1048576, .rlim_max = RLIM_INFINITY};
    if (setrlimit(RLIMIT_AS, &limit) != 0) abort();
}

static int saved_stderr = -1, reader = -1;

void stress_stderr_to_pipe(void) {
    int ends[2];
    if (pipe(ends) != 0) abort();
    fflush(stderr);
    saved_stderr = dup(2);
    dup2(ends[1], 2);
    close(ends[1]);
    reader = ends[0];
}

void stress_stderr_to_full_pipe(void) {
    stress_stderr_to_pipe();
    int flags = fcntl(2, F_GETFL);
    fcntl(2, F_SETFL, flags | O_NONBLOCK);
    char junk[4096] = {0};
    while (write(2, junk, sizeof junk) > 0) {}
    while (write(2, junk, 1) > 0) {}
    fcntl(2, F_SETFL, flags);
}

int64_t stress_stderr_lines(void) {
    fcntl(reader, F_SETFL, fcntl(reader, F_GETFL) | O_NONBLOCK);
    int64_t lines = 0;
    char chunk[4096];
    ssize_t n;
    while ((n = read(reader, chunk, sizeof chunk)) > 0) {
        for (ssize_t i = 0; i < n; i++) lines += chunk[i] == '\n';
    }
    return lines;
}

void stress_restore_stderr(void) {
    dup2(saved_stderr, 2);
    close(saved_stderr);
    close(reader);
}
