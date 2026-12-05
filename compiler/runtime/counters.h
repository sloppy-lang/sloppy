/*
 * What the CPU's counters saw while a test or a benchmark ran, read through Linux's perf_event_open. Only a test program built with
 * `sloppy test --counters` or `--bench` has this in it, so nothing else pays for it. See counters.c.
 */
#ifndef SLOPPY_COUNTERS_H
#define SLOPPY_COUNTERS_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

/* What counters.c needs, here because a program's own C hides what's declared after its headers, and libc's functions have to stay visible. */
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef __linux__
#include <dirent.h>
#include <linux/perf_event.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif

/* What's counted, in two groups. Each is scheduled onto the PMU as a whole, and each figure is two counts from one of them, so from one window. */
enum {
    SL_COUNT_CYCLES,
    SL_COUNT_INSTRUCTIONS,
    SL_COUNT_STALLED_FRONT,
    SL_COUNT_CACHE_REFERENCES,
    SL_COUNT_CACHE_MISSES,
    SL_COUNT_BRANCHES,
    SL_COUNT_BRANCH_MISSES,
    SL_COUNT_L1D_LOADS,
    SL_COUNT_L1D_MISSES,
    SL_COUNT_KINDS
};
enum { SL_COUNT_GROUPS = 2, SL_COUNT_PER_GROUP = 5 };

/* One group, summed over every thread it was opened on. `scaled` is each thread's count times its enabled time
 * over its running time, which is the estimate for the whole time when the kernel shared the PMU between groups. */
typedef struct SlCountGroup {
    int kinds[SL_COUNT_PER_GROUP]; /* which of the above each event is, or -1 */
    bool have[SL_COUNT_PER_GROUP]; /* opened on the first thread, so the PMU has it */
    double scaled[SL_COUNT_PER_GROUP];
    uint64_t enabled, running;
} SlCountGroup;

typedef struct SlCounters {
    SlCountGroup groups[SL_COUNT_GROUPS];
    int *leaders; /* the first descriptor of each group on each thread */
    int *fds;
    int leader_count, fd_count, fd_cap, leader_cap;
    int threads;
    const char *refused; /* why nothing could be counted, or NULL */
} SlCounters;

/* The figures a person can read, worked out from the groups. A `has_` that's false means that group never ran, or the PMU hasn't that event. */
typedef struct SlFigures {
    double total[SL_COUNT_KINDS];
    bool has[SL_COUNT_KINDS];
    double ipc;               /* instructions a cycle */
    double cache_mpki;        /* cache misses per 1000 instructions */
    double cache_miss_share;  /* of cache references, the share that missed */
    double l1d_miss_share;    /* of loads, the share that missed L1 */
    double branch_mpki;       /* mispredicted branches per 1000 instructions */
    double branch_miss_share; /* of branches, the share mispredicted */
    double front_share;       /* of cycles, the share the front end was stalled */
    bool has_ipc, has_cache, has_l1d, has_branch, has_front;
    double counted;           /* the least share of the time any group was on the PMU, from 0 to 1 */
    bool scaled;              /* some group was off the PMU part of the time, so its totals are estimates */
    bool never_ran;           /* a group was enabled for long enough and never on the PMU, as when the PMU hasn't room for it */
    int threads;
} SlFigures;

/* Opens the groups on every thread of the process, with `inherit` so threads and processes started after count too, and starts them. NULL, or why not. */
const char *sl_counters_start(SlCounters *c);
/* Stops them, reads and sums them, and closes every descriptor. */
void sl_counters_stop(SlCounters *c);
/* What a person reads, from what `sl_counters_stop` read. `per` divides the totals, as for a benchmark's runs, and changes none of the shares. */
SlFigures sl_counters_figures(const SlCounters *c, double per);
/* Why the kernel said no, as a sentence with what to do about it. `error` is perf_event_open's errno and `paranoid` /proc/sys/kernel/perf_event_paranoid,
 * or -1 if that can't be read. */
const char *sl_counters_why(int error, int paranoid);
/* The figures on one line for a person, with no line break. */
void sl_counters_say(FILE *out, const SlFigures *f);
/* The figures as `key=value` fields, each after a tab, for `--machine`. */
void sl_counters_say_machine(FILE *out, const SlFigures *f);

/* Where these write, and the test that's running. The test program sets them. */
extern FILE *sl_counters_out;
extern bool sl_counters_machine;
extern const char *sl_counters_test;

/* `sloppy test --counters`: around one test. */
void sl_counters_test_begin(void);
void sl_counters_test_end(void);
void sl_counters_test_say(void);

/* `bench` under `sloppy test --bench`: `while (sl_bench_more(b)) { run once }`, between `sl_bench_start` and `sl_bench_end`. */
typedef struct SlBench {
    uint64_t left; /* runs before the next look at the clock */
    uint64_t batch;
    uint64_t runs;
    int phase;     /* 0 not started, 1 warming up, 2 measuring, 3 done */
    int64_t began, phase_began, budget;
    double *per_run; /* nanoseconds a run, one for each batch */
    int batches, cap;
    const char *label;
    int label_length;
    SlCounters counters;
    const char *refused;
} SlBench;

SlBench *sl_bench_start(const char *label, int64_t label_length);
bool sl_bench_turn(SlBench *b);
static inline bool sl_bench_more(SlBench *b) {
    if (b->left > 0) {
        b->left--;
        return true;
    }
    return sl_bench_turn(b);
}
/* Says what it measured, unless it was cut short, and frees it. */
void sl_bench_end(SlBench *b, bool finished);
/* What a run gave, kept from being optimised away. */
#define sl_bench_keep(p) __asm__ volatile("" : : "r"(p) : "memory")

/* The middle of the batches' times and the quartiles around it, from a sorted copy. */
void sl_bench_spread(const double *per_run, int n, double *low, double *middle, double *high, double *least);

#endif
