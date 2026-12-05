/*
 * What entering and leaving the kernel costs on this machine: by itself, with a socket looked up and nothing to read, and for an epoll_wait that finds nothing.
 * It's the most a batched submission could save for each system call it replaces, before what the batching costs itself.
 *
 *   clang -O2 sysc.c -o sysc && taskset -c 16 ./sysc
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

int main(void) {
    const int n = 5000000;
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, pair) != 0) return 1;
    int ep = epoll_create1(0);
    struct epoll_event ev = {.events = EPOLLIN | EPOLLET, .data.fd = pair[0]};
    epoll_ctl(ep, EPOLL_CTL_ADD, pair[0], &ev);
    char b[64];
    for (int round = 0; round < 3; round++) {
        uint64_t a = now();
        for (int i = 0; i < n; i++) syscall(SYS_getppid);
        uint64_t c = now();
        for (int i = 0; i < n; i++) (void)!read(pair[0], b, sizeof b);
        uint64_t d = now();
        for (int i = 0; i < n; i++) epoll_wait(ep, &ev, 1, 0);
        uint64_t e = now();
        printf("getppid %.1f ns\tread with nothing there %.1f ns\tepoll_wait with nothing ready %.1f ns\n", (double)(c - a) / n, (double)(d - c) / n, (double)(e - d) / n);
    }
    return 0;
}
