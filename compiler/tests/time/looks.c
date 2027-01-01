// The program's own `readlink`, which its libraries then call in place of libc's: it does what that does, and counts how often /etc/localtime is asked for.
#include "looks.h"
#include <fcntl.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

static int64_t looks;
int64_t localtime_looks(void) { return looks; }

ssize_t readlink(const char *restrict path, char *restrict into, size_t size) {
    if (strcmp(path, "/etc/localtime") == 0) looks++;
    return syscall(SYS_readlinkat, AT_FDCWD, path, into, size);
}
