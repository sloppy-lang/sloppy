/* A slow disk for tasks.slop's --slow-listing, through LD_PRELOAD and without FUSE. Under $SLOW_FS_DIR, opening a directory and looking at anything each take
 * $SLOW_FS_MS, as on a network mount. The caller waits, so the test can tell whether that was the frame's thread. What's slow to look at isn't in the kernel's
 * memory, so asking for a name from memory only, as the runtime does before going to its pool, gets the kernel's answer: not without waiting. */
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

static bool under(const char *path) {
    const char *dir = getenv("SLOW_FS_DIR");
    return dir && path && strncmp(path, dir, strlen(dir)) == 0;
}

static void slow(const char *path) {
    const char *ms = getenv("SLOW_FS_MS");
    if (!ms || !under(path)) return;
    const long wait = atol(ms);
    struct timespec t = {wait / 1000, wait % 1000 * 1000000};
    nanosleep(&t, NULL);
}

DIR *opendir(const char *path) {
    DIR *(*real)(const char *) = (DIR * (*)(const char *)) dlsym(RTLD_NEXT, "opendir");
    slow(path);
    return real(path);
}

int stat(const char *path, struct stat *info) {
    int (*real)(const char *, struct stat *) = (int (*)(const char *, struct stat *))dlsym(RTLD_NEXT, "stat");
    slow(path);
    return real(path, info);
}

/* 437 is openat2, which the runtime uses only to ask for a name already in memory. */
long syscall(long number, ...) {
    long (*real)(long, ...) = (long (*)(long, ...))dlsym(RTLD_NEXT, "syscall");
    va_list given;
    va_start(given, number);
    long a[6];
    for (int i = 0; i < 6; i++) a[i] = va_arg(given, long);
    va_end(given);
    if (number == 437 && under((const char *)a[1])) {
        errno = EAGAIN;
        return -1;
    }
    return real(number, a[0], a[1], a[2], a[3], a[4], a[5]);
}
