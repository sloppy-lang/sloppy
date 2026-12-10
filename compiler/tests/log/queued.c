#include "queued.h"

#include <stdio.h>

/* This thread's times from the kernel's scheduler, in milliseconds, or 0 where they aren't known: its time on a CPU, or its time ready to run and waiting for
 * one. As in tests/fetch/names.c: what a loaded machine adds to a time is the second, and not anything the program did. Waiting on a pipe is in neither. */
static int64_t schedstat_ms(int which) {
    FILE *f = fopen("/proc/thread-self/schedstat", "r");
    if (!f) return 0;
    unsigned long long times[2] = {0, 0};
    const int got = fscanf(f, "%llu %llu", &times[0], &times[1]);
    fclose(f);
    return got == 2 ? (int64_t)(times[which] / 1000000) : 0;
}

int64_t queued_ms(void) { return schedstat_ms(1); }
int64_t running_ms(void) { return schedstat_ms(0); }
