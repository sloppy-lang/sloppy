/* The C half of `import std/system`. */
#include "sl_system.h"

#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifndef __wasi__
#include <pwd.h>
#endif

int64_t sl_system_cpus(void) { return sl_cpus(); }

int64_t sl_system_os(void) {
#if defined(__APPLE__)
    return 1;
#elif defined(__wasi__)
    return 2;
#else
    return 0;
#endif
}

int64_t sl_system_arch(void) {
#if defined(__aarch64__)
    return 1;
#elif defined(__wasm32__)
    return 2;
#else
    return 0;
#endif
}

static SlString *taken(char *text) {
    if (!text) return NULL;
    SlString *out = sl_string_copy_valid(text, (int64_t)strlen(text));
    free(text);
    return out;
}

SlString *sl_system_hostname(void) {
    char name[256] = {0};
    if (gethostname(name, sizeof name - 1) != 0) name[0] = 0;
    return sl_string_copy_valid(name, (int64_t)strlen(name));
}

SlString *sl_system_cwd(void) { return taken(getcwd(NULL, 0)); }

SlString *sl_system_home(void) {
#ifdef __wasi__
    return NULL;
#else
    long size = sysconf(_SC_GETPW_R_SIZE_MAX);
    if (size < 1024) size = 16384;
    char *buffer = malloc((size_t)size);
    if (!buffer) abort();
    struct passwd entry, *found = NULL;
    char *home = NULL;
    if (getpwuid_r(getuid(), &entry, buffer, (size_t)size, &found) == 0 && found && found->pw_dir && found->pw_dir[0]) home = strdup(found->pw_dir);
    free(buffer);
    return taken(home);
#endif
}
