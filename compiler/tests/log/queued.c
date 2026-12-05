#include "queued.h"

#include <stdio.h>

/* How long this thread has spent ready to run and waiting for a CPU, from the kernel's scheduler, in milliseconds, or 0 where that isn't known. As in
 * tests/fetch/names.c: what a loaded machine adds to a time is that, and not anything the program did. Waiting on a pipe isn't in it. */
int64_t queued_ms(void) {
    FILE *f = fopen("/proc/thread-self/schedstat", "r");
    if (!f) return 0;
    unsigned long long running = 0, waiting = 0;
    const int got = fscanf(f, "%llu %llu", &running, &waiting);
    fclose(f);
    return got == 2 ? (int64_t)(waiting / 1000000) : 0;
}
