/* How long the calling thread has spent ready to run and waiting for a CPU, from the kernel's scheduler, in milliseconds, or 0 where that isn't known. As in
 * tests/log/queued.c: what a loaded machine adds to a time is that, and not anything the program did. Waiting on a pipe or a timer isn't in it. */
#ifndef QUEUED_H
#define QUEUED_H
#include <stdint.h>
#include <stdio.h>

static int64_t schedstat_ms(int which) {
    FILE *f = fopen("/proc/thread-self/schedstat", "r");
    if (!f) return 0;
    unsigned long long times[2] = {0, 0};
    const int got = fscanf(f, "%llu %llu", &times[0], &times[1]);
    fclose(f);
    return got == 2 ? (int64_t)(times[which] / 1000000) : 0;
}

static int64_t queued_ms(void) { return schedstat_ms(1); }

/* How long the calling thread has run on a CPU, in milliseconds, or 0 where that isn't known: for work that's all on this thread, what it cost, which a
 * loaded machine doesn't change much. */
static int64_t running_ms(void) { return schedstat_ms(0); }
#endif
