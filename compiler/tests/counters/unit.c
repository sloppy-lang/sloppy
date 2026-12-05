/* runtime/counters.c on its own: its arithmetic on reads written out by hand, the words of each refusal, and then real counting, from one thread
 * and from several, which can only be checked for being sane, as counts vary. `unit` runs all of it, and `unit refused` expects the kernel to say no,
 * as it does under refuse.c's seccomp filter. */
#include "../../runtime/counters.c"

#include <math.h>
#include <pthread.h>

static int failures;

#define CHECK(what, cond)                                                                                                                            \
    do {                                                                                                                                             \
        if (cond) printf("ok      %s\n", what);                                                                                                       \
        else {                                                                                                                                       \
            printf("FAILED  %s (%s, line %d)\n", what, #cond, __LINE__);                                                                             \
            failures++;                                                                                                                              \
        }                                                                                                                                            \
    } while (0)

static bool near(double a, double b) { return fabs(a - b) <= 1e-9 * (fabs(a) + fabs(b) + 1); }

/* Groups as the first thread would leave them, with every event there. */
static void opened(SlCounters *c) {
    memset(c, 0, sizeof *c);
    for (int g = 0; g < SL_COUNT_GROUPS; g++) {
        for (int i = 0; i < SL_COUNT_PER_GROUP; i++) {
            c->groups[g].kinds[i] = GROUP_KINDS[g][i];
            c->groups[g].have[i] = GROUP_KINDS[g][i] >= 0;
        }
    }
    c->threads = 1;
}

static void arithmetic(void) {
    SlCounters c;
    opened(&c);
    /* Group 0 ran the whole time, and group 1 a quarter of it on one thread and half on another. */
    uint64_t g0[] = {5, 1000, 1000, 2000, 3000, 280, 80, 500};
    counters_add(&c.groups[0], g0, 8);
    uint64_t g1a[] = {5, 1000, 250, 750, 150, 3, 300, 30};
    uint64_t g1b[] = {5, 1000, 500, 1500, 300, 6, 600, 60};
    counters_add(&c.groups[1], g1a, 8);
    counters_add(&c.groups[1], g1b, 8);

    CHECK("a group that ran the whole time isn't scaled", near(c.groups[0].scaled[0], 2000) && near(c.groups[0].scaled[1], 3000));
    /* 750 counted in a quarter is 3000, and 1500 in a half is 3000 too. */
    CHECK("a count is scaled by enabled over running", near(c.groups[1].scaled[0], 6000));
    CHECK("and each thread by its own share", near(c.groups[1].scaled[1], 150 * 4 + 300 * 2) && near(c.groups[1].scaled[4], 30 * 4 + 60 * 2));
    CHECK("times are summed over threads", c.groups[1].enabled == 2000 && c.groups[1].running == 750);

    SlFigures f = sl_counters_figures(&c, 1);
    CHECK("instructions a cycle", f.has_ipc && near(f.ipc, 1.5));
    CHECK("cache misses per 1000 instructions", f.has_cache && near(f.cache_mpki, 1000.0 * 80 / 3000));
    CHECK("the share of references that missed", near(f.cache_miss_share, 80.0 / 280));
    CHECK("the share of loads that missed L1", f.has_l1d && near(f.l1d_miss_share, 0.1));
    CHECK("branch misses per 1000 instructions, from their group's own instructions", f.has_branch && near(f.branch_mpki, 4.0));
    CHECK("the share of branches mispredicted", near(f.branch_miss_share, 0.02));
    CHECK("front end stalls as a share of cycles", f.has_front && near(f.front_share, 0.25));
    CHECK("totals come from where each is", near(f.total[SL_COUNT_CYCLES], 2000) && near(f.total[SL_COUNT_INSTRUCTIONS], 3000) && near(f.total[SL_COUNT_L1D_LOADS], 2400) && near(f.total[SL_COUNT_BRANCH_MISSES], 24));
    CHECK("the least share of the time a group ran", near(f.counted, 0.375));
    CHECK("which means it was scaled", f.scaled && !f.never_ran);

    SlFigures per = sl_counters_figures(&c, 10);
    CHECK("per run divides totals", near(per.total[SL_COUNT_CYCLES], 200) && near(per.total[SL_COUNT_BRANCH_MISSES], 2.4));
    CHECK("and not shares", near(per.ipc, f.ipc) && near(per.cache_mpki, f.cache_mpki) && near(per.l1d_miss_share, f.l1d_miss_share));

    /* A group that never got a turn says nothing, and isn't guessed at. */
    SlCounters short_one;
    opened(&short_one);
    counters_add(&short_one.groups[0], g0, 8);
    uint64_t never[] = {5, 1000, 0, 0, 0, 0, 0, 0};
    counters_add(&short_one.groups[1], never, 8);
    f = sl_counters_figures(&short_one, 1);
    CHECK("a group that never ran has no figures", !f.has_branch && !f.has_l1d && !f.has[SL_COUNT_BRANCHES] && f.has_ipc && f.has_cache);
    CHECK("and counts as counted for none of the time", f.counted == 0 && f.scaled);
    CHECK("which in a millisecond is too short, and nothing more", !f.never_ran);
    uint64_t long_never[] = {5, 60000000, 0, 0, 0, 0, 0, 0};
    counters_add(&short_one.groups[1], long_never, 8);
    f = sl_counters_figures(&short_one, 1);
    CHECK("but for 60 ms means it never got onto the PMU", f.never_ran);

    /* What the PMU hasn't got is left out of a read, so the counts that follow keep their places. */
    SlCounters missing;
    opened(&missing);
    missing.groups[0].have[4] = false;
    missing.groups[1].have[1] = false;
    uint64_t four[] = {4, 100, 100, 50, 60, 7, 3};
    counters_add(&missing.groups[0], four, 7);
    uint64_t shifted[] = {4, 100, 100, 60, 9, 40, 4};
    counters_add(&missing.groups[1], shifted, 7);
    f = sl_counters_figures(&missing, 1);
    CHECK("an event the PMU hasn't got is left out", !f.has_front && near(f.cache_miss_share, 3.0 / 7));
    CHECK("and the counts after it keep their places", near(missing.groups[1].scaled[2], 9) && near(f.l1d_miss_share, 0.1) && near(f.branch_mpki, 150) && f.branch_miss_share == 0);

    uint64_t lying[] = {9, 100, 100, 1, 2, 3};
    SlCounters bad;
    opened(&bad);
    counters_add(&bad.groups[0], lying, 6);
    counters_add(&bad.groups[0], four, 2);
    counters_add(&bad.groups[0], g0, 7);
    CHECK("a read that's short or says too many is ignored", bad.groups[0].enabled == 0 && bad.groups[0].scaled[0] == 0);

    double times[] = {9, 1, 5, 3, 7};
    double low, middle, high, least;
    sl_bench_spread(times, 5, &low, &middle, &high, &least);
    CHECK("the middle of five", middle == 5 && low == 3 && high == 7 && least == 1);
    double even[] = {4, 1, 3, 2};
    sl_bench_spread(even, 4, &low, &middle, &high, &least);
    CHECK("the middle of four is between two, and its middle half the two around it", middle == 2.5 && least == 1 && low == 2 && high == 3);
    sl_bench_spread(times, 1, &low, &middle, &high, &least);
    CHECK("one is its own middle", middle == 9 && low == 9 && high == 9);
}

static void words(void) {
    CHECK("too paranoid says the setting and the fix", strcmp(sl_counters_why(EACCES, 4), "the kernel doesn't allow counting here: perf_event_paranoid is 4; `sudo sysctl kernel.perf_event_paranoid=2` allows it") == 0);
    CHECK("3 is too paranoid too", strstr(sl_counters_why(EPERM, 3), "perf_event_paranoid is 3;") != NULL);
    CHECK("refused at 2 is something else", strstr(sl_counters_why(EACCES, 2), "though perf_event_paranoid is 2, so something else refuses it") != NULL);
    CHECK("an unreadable setting says so", strstr(sl_counters_why(EPERM, -2), "can't be read") != NULL);
    CHECK("no PMU", strstr(sl_counters_why(ENOENT, 2), "no hardware counters") != NULL);
    CHECK("no system call", strstr(sl_counters_why(ENOSYS, 2), "no perf_event_open") != NULL);
    CHECK("no descriptors", strstr(sl_counters_why(EMFILE, 2), "file descriptors") != NULL);
}

static volatile uint64_t sink;

static void work(int rounds) {
    enum { N = 1 << 18 };
    static _Thread_local uint32_t table[N];
    uint64_t sum = 0;
    uint32_t at = 1;
    for (int r = 0; r < rounds; r++) {
        for (uint32_t i = 0; i < N; i++) {
            at = at * 1103515245u + 12345u;
            table[at & (N - 1)] += i;
            sum += table[(at >> 7) & (N - 1)];
        }
    }
    sink = sum;
}

static pthread_barrier_t ready, go, done;

static void *before(void *unused) {
    (void)unused;
    pthread_barrier_wait(&ready);
    pthread_barrier_wait(&go);
    work(8);
    pthread_barrier_wait(&done);
    return NULL;
}

static void *after(void *unused) {
    (void)unused;
    work(8);
    return NULL;
}

static bool sane(const char *what, const SlFigures *f) {
    char said[200];
    bool ok = f->has[SL_COUNT_INSTRUCTIONS] && f->total[SL_COUNT_INSTRUCTIONS] > 0 && f->has[SL_COUNT_CYCLES] && f->total[SL_COUNT_CYCLES] > 0;
    snprintf(said, sizeof said, "%s: instructions and cycles were counted", what);
    CHECK(said, ok);
    if (f->has[SL_COUNT_CACHE_MISSES] && f->has[SL_COUNT_CACHE_REFERENCES]) {
        snprintf(said, sizeof said, "%s: no more cache misses than references", what);
        CHECK(said, f->cache_miss_share <= 1.0 + 1e-9);
    }
    if (f->has_l1d) {
        snprintf(said, sizeof said, "%s: no more L1 misses than loads", what);
        CHECK(said, f->l1d_miss_share >= 0 && f->l1d_miss_share <= 1.0 + 1e-9);
    }
    if (f->has_branch) {
        snprintf(said, sizeof said, "%s: no more mispredictions than branches", what);
        CHECK(said, f->branch_miss_share >= 0 && f->branch_miss_share <= 1.0 + 1e-9);
    }
    snprintf(said, sizeof said, "%s: counted for some of the time", what);
    CHECK(said, f->counted > 0 && f->counted <= 1.0);
    printf("        ");
    sl_counters_say(stdout, f);
    printf("\n");
    return ok;
}

static int open_descriptors(void) {
    int n = 0;
    DIR *d = opendir("/proc/self/fd");
    if (!d) return -1;
    while (readdir(d)) n++;
    closedir(d);
    return n;
}

static void counting(void) {
    int fds = open_descriptors();
    SlCounters c;
    const char *why = sl_counters_start(&c);
    if (why) {
        printf("FAILED  counting from this process: %s\n", why);
        failures++;
        return;
    }
    work(8);
    sl_counters_stop(&c);
    SlFigures one = sl_counters_figures(&c, 1);
    sane("one thread", &one);
    CHECK("one thread is one", one.threads == 1);
    /* Only this program's own instructions: a system call is a few in user space, and hundreds in the kernel. */
    sl_counters_start(&c);
    for (int i = 0; i < 20000; i++) syscall(SYS_getppid);
    sl_counters_stop(&c);
    SlFigures calls = sl_counters_figures(&c, 20000);
    CHECK("the kernel's instructions aren't counted", calls.has[SL_COUNT_INSTRUCTIONS] && calls.total[SL_COUNT_INSTRUCTIONS] < 100);
    CHECK("every descriptor is closed", open_descriptors() == fds);

    /* Four threads there before counting starts, which need groups of their own, and four started during it, which `inherit` reaches. */
    pthread_t early[4], late[4];
    pthread_barrier_init(&ready, NULL, 5);
    pthread_barrier_init(&go, NULL, 5);
    pthread_barrier_init(&done, NULL, 5);
    for (int i = 0; i < 4; i++) pthread_create(&early[i], NULL, before, NULL);
    pthread_barrier_wait(&ready);
    why = sl_counters_start(&c);
    CHECK("counting with threads", why == NULL);
    if (why) return;
    pthread_barrier_wait(&go);
    for (int i = 0; i < 4; i++) pthread_create(&late[i], NULL, after, NULL);
    work(8);
    for (int i = 0; i < 4; i++) pthread_join(late[i], NULL);
    pthread_barrier_wait(&done);
    sl_counters_stop(&c);
    for (int i = 0; i < 4; i++) pthread_join(early[i], NULL);
    SlFigures nine = sl_counters_figures(&c, 1);
    sane("nine threads", &nine);
    CHECK("the threads that were there each had groups", nine.threads == 5);
    /* The same work on nine threads, so about nine times the instructions: well over five shows both kinds of thread counted. */
    CHECK("the work on every thread was counted", nine.total[SL_COUNT_INSTRUCTIONS] > 6 * one.total[SL_COUNT_INSTRUCTIONS]);
    CHECK("and not more than there was", nine.total[SL_COUNT_INSTRUCTIONS] < 12 * one.total[SL_COUNT_INSTRUCTIONS]);
    CHECK("every descriptor is closed after threads", open_descriptors() == fds);

    /* A benchmark's loop with a short budget. */
    setenv("SLOPPY_BENCH_MS", "50", 1);
    SlBench *b = sl_bench_start("loop", 4);
    while (sl_bench_more(b)) work(1);
    CHECK("a benchmark measures five batches at least", b->batches >= 5 && b->runs >= (uint64_t)b->batches);
    CHECK("and counted them", b->refused == NULL);
    SlFigures each = sl_counters_figures(&b->counters, (double)b->runs);
    CHECK("a run's instructions are about one round's", each.total[SL_COUNT_INSTRUCTIONS] > one.total[SL_COUNT_INSTRUCTIONS] / 16 && each.total[SL_COUNT_INSTRUCTIONS] < one.total[SL_COUNT_INSTRUCTIONS]);
    sl_bench_end(b, true);
    b = sl_bench_start("", 0);
    for (int i = 0; i < 3 && sl_bench_more(b); i++) work(1);
    sl_bench_end(b, false);
    CHECK("a benchmark cut short leaves nothing open", open_descriptors() == fds);
}

static void refused(void) {
    SlCounters c;
    const char *why = sl_counters_start(&c);
    CHECK("a refusal is said", why != NULL && c.refused == why);
    if (why) printf("        %s\n", why);
    CHECK("and it's the kernel's refusal, not a missing PMU", why && (strstr(why, "refused to count") || strstr(why, "allow counting")));
    sl_counters_stop(&c);
    SlFigures f = sl_counters_figures(&c, 1);
    CHECK("nothing is made up", !f.has_ipc && !f.has_cache && f.counted == 0);
    sl_counters_machine = true;
    sl_counters_test = "a\ttest";
    sl_counters_test_begin();
    sl_counters_test_end();
    sl_counters_test_say();
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "probe") == 0) {
        SlCounters c;
        const char *why = sl_counters_start(&c);
        sl_counters_stop(&c);
        puts(why ? why : "counts");
        return why ? 3 : 0;
    }
    if (argc > 1 && strcmp(argv[1], "refused") == 0) {
        refused();
    } else {
        arithmetic();
        words();
        counting();
    }
    printf("%s\n", failures ? "FAILED" : "all passed");
    return failures ? 1 : 0;
}
