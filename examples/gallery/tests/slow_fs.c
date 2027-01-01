/* A slow disk for tasks.slop's --slow-listing, through LD_PRELOAD and without FUSE. Under $SLOW_FS_DIR, opening a directory and looking at anything each take
 * $SLOW_FS_MS, as on a network mount. The caller waits, so the test can tell whether that was the frame's thread. What's slow to look at isn't in the kernel's
 * memory either. */
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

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

/* Before going to its pool, the runtime asks the kernel for a name that's already in memory, with openat2 (437) and no function of C's that this could stand in
 * for. So the kernel is told to answer each of those as it does for a name it would have to wait for. */
__attribute__((constructor)) static void nothing_in_memory(void) {
    struct sock_filter rules[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 437, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EAGAIN),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog filter = {.len = sizeof rules / sizeof *rules, .filter = rules};
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &filter) == 0) return;
    perror("slow_fs: can't have names not in memory");
    _exit(1);
}
