/*
 * Put in front of a program with LD_PRELOAD, it counts the program's sendfile calls and the bytes they sent, and writes both to $SENDFILE_COUNTS after each call as
 * `calls bytes served asked`, so a test can tell sendfile was used where it should be, and not where it shouldn't. `served` and `asked` are how many times the
 * kernel was asked to put its `tls` layer on a socket this program accepted, and on one it connected, which is the first step in its taking a TLS connection's
 * keys. Two more settings make the kernel's answers harder:
 * SENDFILE_MOST=n sends at most n bytes a call, as a full socket would, and SENDFILE_FAIL=EINVAL fails every call as a file system without it does.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/sendfile.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

static atomic_long calls, sent, served, asked;
static atomic_bool connected[65536]; /* each descriptor this program connected, as opposed to accepted, while it's that */

static void note(void) {
    const char *path = getenv("SENDFILE_COUNTS");
    if (!path) return;
    char line[128];
    /* Padded, so each write covers the last whatever the numbers come to. */
    const int n = snprintf(line, sizeof line, "%20ld %20ld %20ld %20ld\n", atomic_load(&calls), atomic_load(&sent), atomic_load(&served), atomic_load(&asked));
    const int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (pwrite(fd, line, (size_t)n, 0) != n) {}
    close(fd);
}

static ssize_t counted(const char *name, int out, int in, off_t *at, size_t count) {
    static ssize_t (*next)(int, int, off_t *, size_t);
    if (!next) next = (ssize_t (*)(int, int, off_t *, size_t))dlsym(RTLD_NEXT, name);
    atomic_fetch_add(&calls, 1);
    const char *fail = getenv("SENDFILE_FAIL");
    if (fail && strcmp(fail, "EINVAL") == 0) {
        note();
        errno = EINVAL;
        return -1;
    }
    const char *most = getenv("SENDFILE_MOST");
    if (most && (size_t)atol(most) > 0 && count > (size_t)atol(most)) count = (size_t)atol(most);
    const ssize_t n = next(out, in, at, count);
    const int saved = errno;
    if (n > 0) atomic_fetch_add(&sent, n);
    note();
    errno = saved;
    return n;
}

ssize_t sendfile(int out, int in, off_t *at, size_t count) { return counted("sendfile", out, in, at, count); }
ssize_t sendfile64(int out, int in, off_t *at, size_t count) { return counted("sendfile64", out, in, at, count); }

#define TCP_LAYER 31 /* TCP_ULP, which not every libc's headers have */
int setsockopt(int fd, int level, int name, const void *value, socklen_t len) {
    static int (*next)(int, int, int, const void *, socklen_t);
    if (!next) next = (int (*)(int, int, int, const void *, socklen_t))dlsym(RTLD_NEXT, "setsockopt");
    if (level == IPPROTO_TCP && name == TCP_LAYER && len >= 3 && memcmp(value, "tls", 3) == 0) {
        atomic_fetch_add(fd >= 0 && fd < 65536 && atomic_load(&connected[fd]) ? &asked : &served, 1);
        note();
    }
    return next(fd, level, name, value, len);
}

/*
 * Kernels and sandboxes that lack what `.static` would rather use, so its other way to a file is checked to answer the same:
 * SENDFILE_OPENAT2=cached_einval refuses openat2's RESOLVE_CACHED as Linux before 5.12 does, SENDFILE_OPENAT2=enosys refuses openat2 as Linux before 5.6 does,
 * and SENDFILE_NO_PROC=1 says /proc/self/fd isn't there, as without /proc mounted.
 */
long syscall(long number, ...) {
    static long (*next)(long, ...);
    if (!next) next = (long (*)(long, ...))dlsym(RTLD_NEXT, "syscall");
    va_list ap;
    va_start(ap, number);
    long a[6];
    for (int i = 0; i < 6; i++) a[i] = va_arg(ap, long);
    va_end(ap);
    const char *openat2 = getenv("SENDFILE_OPENAT2");
    if (number == SYS_openat2 && openat2) {
        const uint64_t *how = (const uint64_t *)a[2];
        if (strcmp(openat2, "enosys") == 0 || (strcmp(openat2, "cached_einval") == 0 && (how[2] & 0x20))) {
            errno = openat2[0] == 'e' ? ENOSYS : EINVAL;
            return -1;
        }
    }
    return next(number, a[0], a[1], a[2], a[3], a[4], a[5]);
}

static bool no_proc(const char *path) { return getenv("SENDFILE_NO_PROC") && strncmp(path, "/proc/self/fd/", 14) == 0; }

int open(const char *path, int flags, ...) {
    static int (*next)(const char *, int, ...);
    if (!next) next = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open");
    va_list ap;
    va_start(ap, flags);
    const int mode = va_arg(ap, int);
    va_end(ap);
    if (no_proc(path)) {
        errno = ENOENT;
        return -1;
    }
    /* SENDFILE_TLS_STAT=FILE stands in for the kernel's tls_stat, so a kernel that can or can't take new keys can be played without its module. */
    const char *stat = getenv("SENDFILE_TLS_STAT");
    if (stat && strcmp(path, "/proc/net/tls_stat") == 0) path = stat;
    return next(path, flags, mode);
}
/* SENDFILE_CLIENT_RCVBUF=n gives each socket this program connects a receive buffer of n bytes. A server can only see a client take something when its TCP
 * window opens, which Linux holds back until half the receive buffer is free, so this is what lets a test's slow reader be seen reading. */
int connect(int fd, const struct sockaddr *to, socklen_t len) {
    static int (*next)(int, const struct sockaddr *, socklen_t);
    if (!next) next = (int (*)(int, const struct sockaddr *, socklen_t))dlsym(RTLD_NEXT, "connect");
    const char *room = getenv("SENDFILE_CLIENT_RCVBUF");
    if (room && to->sa_family == AF_INET) {
        const int n = atoi(room);
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &n, sizeof n);
    }
    if (fd >= 0 && fd < 65536) atomic_store(&connected[fd], true);
    return next(fd, to, len);
}

/* An accepted socket can have the number of one that was connected and has since closed. */
static int accepted(int fd) {
    if (fd >= 0 && fd < 65536) atomic_store(&connected[fd], false);
    return fd;
}

int accept(int fd, struct sockaddr *from, socklen_t *len) {
    static int (*next)(int, struct sockaddr *, socklen_t *);
    if (!next) next = (int (*)(int, struct sockaddr *, socklen_t *))dlsym(RTLD_NEXT, "accept");
    return accepted(next(fd, from, len));
}

int accept4(int fd, struct sockaddr *from, socklen_t *len, int flags) {
    static int (*next)(int, struct sockaddr *, socklen_t *, int);
    if (!next) next = (int (*)(int, struct sockaddr *, socklen_t *, int))dlsym(RTLD_NEXT, "accept4");
    return accepted(next(fd, from, len, flags));
}

/* SENDFILE_NO_OUTQ=1 says a socket's queue can't be read, as where the system has no TIOCOUTQ, so only what's accepted shows progress. */
#ifdef __GLIBC__
typedef unsigned long Request; /* glibc's ioctl takes an unsigned long, and musl's an int */
#else
typedef int Request;
#endif
int ioctl(int fd, Request request, ...) {
    static int (*next)(int, Request, ...);
    if (!next) next = (int (*)(int, Request, ...))dlsym(RTLD_NEXT, "ioctl");
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    if (request == TIOCOUTQ && getenv("SENDFILE_NO_OUTQ")) {
        errno = ENOTTY;
        return -1;
    }
    return next(fd, request, arg);
}

int open64(const char *path, int flags, ...) {
    va_list ap;
    va_start(ap, flags);
    const int mode = va_arg(ap, int);
    va_end(ap);
    return open(path, flags, mode);
}
