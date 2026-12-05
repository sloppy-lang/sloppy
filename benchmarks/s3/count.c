/*
 * Counts a program's socket and file calls by size, and its allocations, since strace isn't on this machine: LD_PRELOAD it, and it writes a table to
 * COUNT_OUT when the program exits. Only calls through libc are seen, which is all of fetch's, and only what returned is counted, by what it returned.
 *
 *   clang -O2 -shared -fPIC count.c -ldl -o build/count.so
 *   COUNT_OUT=build/counts.txt LD_PRELOAD=build/count.so build/bench put ...
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/sendfile.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

enum { SEND, SENDMSG, WRITE, WRITEV, SENDFILE, READ, RECV, PREAD, MALLOC, REALLOC, CALLOC, KINDS };
static const char *NAMES[KINDS] = {"send", "sendmsg", "write", "writev", "sendfile", "read", "recv", "pread", "malloc", "realloc", "calloc"};
#define BUCKETS 40
static _Atomic uint64_t calls[KINDS][BUCKETS], bytes[KINDS], fails[KINDS];

static int bucket(uint64_t n) {
    int b = 0;
    while (n > 1 && b < BUCKETS - 1) n >>= 1, b++;
    return b;
}

static void note(int kind, int64_t n) {
    if (n < 0) {
        atomic_fetch_add_explicit(&fails[kind], 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&calls[kind][bucket((uint64_t)n)], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&bytes[kind], (uint64_t)n, memory_order_relaxed);
}

#define REAL(name) static __typeof__(name) *real_##name; if (!real_##name) real_##name = (__typeof__(name) *)dlsym(RTLD_NEXT, #name)

ssize_t send(int fd, const void *from, size_t len, int flags) {
    REAL(send);
    const ssize_t n = real_send(fd, from, len, flags);
    note(SEND, n);
    return n;
}

ssize_t sendmsg(int fd, const struct msghdr *m, int flags) {
    REAL(sendmsg);
    const ssize_t n = real_sendmsg(fd, m, flags);
    note(SENDMSG, n);
    return n;
}

ssize_t write(int fd, const void *from, size_t len) {
    REAL(write);
    const ssize_t n = real_write(fd, from, len);
    note(WRITE, n);
    return n;
}

ssize_t writev(int fd, const struct iovec *v, int count) {
    REAL(writev);
    const ssize_t n = real_writev(fd, v, count);
    note(WRITEV, n);
    return n;
}

ssize_t sendfile(int out, int in, off_t *at, size_t len) {
    REAL(sendfile);
    const ssize_t n = real_sendfile(out, in, at, len);
    note(SENDFILE, n);
    return n;
}

ssize_t sendfile64(int out, int in, off_t *at, size_t len) {
    REAL(sendfile64);
    const ssize_t n = real_sendfile64(out, in, at, len);
    note(SENDFILE, n);
    return n;
}

ssize_t read(int fd, void *into, size_t room) {
    REAL(read);
    const ssize_t n = real_read(fd, into, room);
    note(READ, n);
    return n;
}

ssize_t recv(int fd, void *into, size_t room, int flags) {
    REAL(recv);
    const ssize_t n = real_recv(fd, into, room, flags);
    note(RECV, n);
    return n;
}

ssize_t pread(int fd, void *into, size_t room, off_t at) {
    REAL(pread);
    const ssize_t n = real_pread(fd, into, room, at);
    note(PREAD, n);
    return n;
}

ssize_t pread64(int fd, void *into, size_t room, off_t at) {
    REAL(pread64);
    const ssize_t n = real_pread64(fd, into, room, at);
    note(PREAD, n);
    return n;
}

/* glibc's own, so these needn't find them with dlsym, which allocates. */
extern void *__libc_malloc(size_t);
extern void *__libc_realloc(void *, size_t);
extern void *__libc_calloc(size_t, size_t);

void *malloc(size_t n) {
    note(MALLOC, (int64_t)n);
    return __libc_malloc(n);
}

void *realloc(void *p, size_t n) {
    note(REALLOC, (int64_t)n);
    return __libc_realloc(p, n);
}

void *calloc(size_t count, size_t n) {
    note(CALLOC, (int64_t)(count * n));
    return __libc_calloc(count, n);
}

__attribute__((destructor)) static void finish(void) {
    const char *path = getenv("COUNT_OUT");
    FILE *f = fopen(path ? path : "counts.txt", "w");
    if (!f) return;
    fprintf(f, "call\tcalls\tbytes\tfailed (EAGAIN and the like)\tcalls by size, as [from, twice that)\n");
    for (int k = 0; k < KINDS; k++) {
        uint64_t total = 0;
        for (int b = 0; b < BUCKETS; b++) total += calls[k][b];
        if (!total && !fails[k]) continue;
        fprintf(f, "%s\t%lu\t%lu\t%lu\t", NAMES[k], (unsigned long)total, (unsigned long)bytes[k], (unsigned long)fails[k]);
        for (int b = 0; b < BUCKETS; b++) {
            if (calls[k][b]) fprintf(f, " %lu:%lu", 1ul << b, (unsigned long)calls[k][b]);
        }
        fprintf(f, "\n");
    }
    struct rusage used;
    getrusage(RUSAGE_SELF, &used);
    fprintf(f, "page faults\t%ld minor, %ld major\n", used.ru_minflt, used.ru_majflt);
    fclose(f);
}
