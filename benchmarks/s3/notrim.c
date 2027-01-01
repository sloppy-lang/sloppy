/*
 * For measuring only: a malloc_trim that does nothing, LD_PRELOADed in front of glibc's. The runtime trims whenever it's idle after 4 MiB has been freed
 * (`sl_idle` in compiler/rt/core/memory.odin), which for a client waiting on its socket is every 8 MiB body, so each body's pages are given back and faulted in again.
 *
 *   clang -O2 -shared -fPIC notrim.c -o build/notrim.so
 */
#include <stddef.h>

int malloc_trim(size_t pad) {
    (void)pad;
    return 0;
}
