/*
 * The CPU's counters for a test or a benchmark, from Linux's perf_event_open, with no `perf` installed.
 *
 * There are more events than the PMU has counters (a Zen 4 core has six, and the NMI watchdog takes one), so they're opened as two groups of five,
 * each of which the kernel puts on the PMU whole or not at all. It takes turns between them, every millisecond or so, and says for how long each was
 * enabled and how long it was really counting. A total is then its count times enabled over running, which is an estimate, and is said to be one.
 * Each figure is two counts from one group, so of the same window, which taking turns can't skew: both have instructions, and the first has cycles
 * and the cache, the second branches and L1. Two groups get half the time each, where four of three got a quarter, which a short test or a child
 * process that lives a few milliseconds can need.
 *
 * Each group is opened on every thread the process has when counting starts, with `inherit`, so the threads and processes those start later count
 * too: a worker the scheduler starts during a test, and the child a test with a timeout runs in. A thread that's there already, such as a worker
 * from an earlier test, can only be counted by a group of its own, since `inherit` only reaches what's started after. The groups are summed at the end.
 *
 * Only user space is counted, which is what perf_event_paranoid 2, the kernel's default, allows a process to count of itself without privileges.
 */
#include "counters.h"

FILE *sl_counters_out;
bool sl_counters_machine;
const char *sl_counters_test;

static FILE *counters_out(void) { return sl_counters_out ? sl_counters_out : stdout; }

/* One thread's read of a group, as PERF_FORMAT_GROUP with both times lays it out: how many events, the time enabled, the time running, and a count
 * for each, in the order they were opened. `words` is how many it read. */
static void counters_add(SlCountGroup *group, const uint64_t *got, size_t words) {
    if (words < 3) return;
    uint64_t events = got[0], enabled = got[1], running = got[2];
    if (events > SL_COUNT_PER_GROUP || words < 3 + events) return;
    group->enabled += enabled;
    group->running += running;
    uint64_t at = 0;
    for (int k = 0; k < SL_COUNT_PER_GROUP && at < events; k++) {
        if (!group->have[k]) continue;
        uint64_t value = got[3 + at++];
        if (running > 0) group->scaled[k] += (double)value * ((double)enabled / (double)running);
    }
}

const char *sl_counters_why(int error, int paranoid) {
    static char said[400];
    switch (error) {
    case EACCES:
    case EPERM:
        if (paranoid >= 3)
            snprintf(said, sizeof said, "the kernel doesn't allow counting here: perf_event_paranoid is %d; `sudo sysctl kernel.perf_event_paranoid=2` allows it", paranoid);
        else if (paranoid >= -1)
            snprintf(said, sizeof said, "the kernel refused to count, though perf_event_paranoid is %d, so something else refuses it, such as a container's seccomp profile (Docker's default does) or a security module", paranoid);
        else
            snprintf(said, sizeof said, "the kernel refused to count, and /proc/sys/kernel/perf_event_paranoid can't be read to say why");
        break;
    case ENOENT:
    case ENODEV:
    case EOPNOTSUPP:
        snprintf(said, sizeof said, "this machine shows the kernel no hardware counters, as in a virtual machine without a virtual PMU");
        break;
    case ENOSYS:
        snprintf(said, sizeof said, "this kernel has no perf_event_open");
        break;
    case EMFILE:
    case ENFILE:
        snprintf(said, sizeof said, "there are no file descriptors left to count with");
        break;
    default:
        snprintf(said, sizeof said, "perf_event_open failed: %s", strerror(error));
    }
    return said;
}

#ifdef __linux__

#define HW_CACHE(cache, op, result) ((uint64_t)(cache) | ((uint64_t)(op) << 8) | ((uint64_t)(result) << 16))

typedef struct Event {
    uint32_t type;
    uint64_t config;
} Event;

static Event event_of(int kind) {
    switch (kind) {
    case SL_COUNT_CYCLES: return (Event){PERF_TYPE_HARDWARE, PERF_COUNT_HW_CPU_CYCLES};
    case SL_COUNT_INSTRUCTIONS: return (Event){PERF_TYPE_HARDWARE, PERF_COUNT_HW_INSTRUCTIONS};
    case SL_COUNT_STALLED_FRONT: return (Event){PERF_TYPE_HARDWARE, PERF_COUNT_HW_STALLED_CYCLES_FRONTEND};
    case SL_COUNT_CACHE_REFERENCES: return (Event){PERF_TYPE_HARDWARE, PERF_COUNT_HW_CACHE_REFERENCES};
    case SL_COUNT_CACHE_MISSES: return (Event){PERF_TYPE_HARDWARE, PERF_COUNT_HW_CACHE_MISSES};
    case SL_COUNT_BRANCHES: return (Event){PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_INSTRUCTIONS};
    case SL_COUNT_BRANCH_MISSES: return (Event){PERF_TYPE_HARDWARE, PERF_COUNT_HW_BRANCH_MISSES};
    case SL_COUNT_L1D_LOADS: return (Event){PERF_TYPE_HW_CACHE, HW_CACHE(PERF_COUNT_HW_CACHE_L1D, PERF_COUNT_HW_CACHE_OP_READ, PERF_COUNT_HW_CACHE_RESULT_ACCESS)};
    default: return (Event){PERF_TYPE_HW_CACHE, HW_CACHE(PERF_COUNT_HW_CACHE_L1D, PERF_COUNT_HW_CACHE_OP_READ, PERF_COUNT_HW_CACHE_RESULT_MISS)};
    }
}

static const int GROUP_KINDS[SL_COUNT_GROUPS][SL_COUNT_PER_GROUP] = {
    {SL_COUNT_CYCLES, SL_COUNT_INSTRUCTIONS, SL_COUNT_CACHE_REFERENCES, SL_COUNT_CACHE_MISSES, SL_COUNT_STALLED_FRONT},
    {SL_COUNT_INSTRUCTIONS, SL_COUNT_BRANCHES, SL_COUNT_BRANCH_MISSES, SL_COUNT_L1D_LOADS, SL_COUNT_L1D_MISSES},
};

static int open_event(int kind, pid_t tid, int leader) {
    Event e = event_of(kind);
    struct perf_event_attr attr;
    memset(&attr, 0, sizeof attr);
    attr.size = sizeof attr;
    attr.type = e.type;
    attr.config = e.config;
    attr.disabled = leader < 0;
    attr.inherit = 1;
    attr.exclude_kernel = 1;
    attr.exclude_hv = 1;
    attr.read_format = PERF_FORMAT_GROUP | PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING;
    return (int)syscall(SYS_perf_event_open, &attr, tid, -1, leader, PERF_FLAG_FD_CLOEXEC);
}

static int read_paranoid(void) {
    FILE *f = fopen("/proc/sys/kernel/perf_event_paranoid", "r");
    if (!f) return -2;
    int value = -2;
    if (fscanf(f, "%d", &value) != 1) value = -2;
    fclose(f);
    return value;
}

static bool keep_fd(SlCounters *c, int fd) {
    if (c->fd_count == c->fd_cap) {
        int cap = c->fd_cap ? c->fd_cap * 2 : 32;
        int *more = realloc(c->fds, (size_t)cap * sizeof *more);
        if (!more) return false;
        c->fds = more;
        c->fd_cap = cap;
    }
    c->fds[c->fd_count++] = fd;
    return true;
}

static bool keep_leader(SlCounters *c, int fd) {
    if (c->leader_count == c->leader_cap) {
        int cap = c->leader_cap ? c->leader_cap * 2 : 16;
        int *more = realloc(c->leaders, (size_t)cap * sizeof *more);
        if (!more) return false;
        c->leaders = more;
        c->leader_cap = cap;
    }
    c->leaders[c->leader_count++] = fd;
    return true;
}

static void close_all(SlCounters *c) {
    for (int i = 0; i < c->fd_count; i++) close(c->fds[i]);
    free(c->fds);
    free(c->leaders);
    c->fds = c->leaders = NULL;
    c->fd_count = c->fd_cap = c->leader_count = c->leader_cap = 0;
}

/* The first thread decides which events there are: what the PMU hasn't got is left out of every group. Returns errno for a refusal, or 0. */
static int open_first(SlCounters *c, pid_t tid) {
    for (int g = 0; g < SL_COUNT_GROUPS; g++) {
        SlCountGroup *group = &c->groups[g];
        int leader = -1;
        for (int i = 0; i < SL_COUNT_PER_GROUP; i++) {
            group->kinds[i] = GROUP_KINDS[g][i];
            if (group->kinds[i] < 0) continue;
            int fd = open_event(group->kinds[i], tid, leader);
            if (fd < 0) {
                int error = errno;
                /* Cycles is the first thing asked for, so its answer is the kernel's answer about counting at all. */
                if (g == 0 && i == 0) return error;
                if (error == EACCES || error == EPERM || error == EMFILE || error == ENFILE) return error;
                continue;
            }
            group->have[i] = true;
            if (leader < 0) {
                leader = fd;
                if (!keep_leader(c, fd)) return ENOMEM;
            }
            if (!keep_fd(c, fd)) {
                close(fd);
                return ENOMEM;
            }
        }
        if (leader < 0 && !keep_leader(c, -1)) return ENOMEM;
    }
    return 0;
}

/* Another thread, with the same events in the same order, so its reads line up. One that's gone by now, or can't be counted, is left out whole. */
static void open_another(SlCounters *c, pid_t tid) {
    int at = c->fd_count, leaders_at = c->leader_count;
    for (int g = 0; g < SL_COUNT_GROUPS; g++) {
        SlCountGroup *group = &c->groups[g];
        int leader = -1;
        for (int i = 0; i < SL_COUNT_PER_GROUP; i++) {
            if (!group->have[i]) continue;
            int fd = open_event(group->kinds[i], tid, leader);
            if (fd < 0) goto undo;
            if (leader < 0) {
                leader = fd;
                if (!keep_leader(c, fd)) {
                    close(fd);
                    goto undo;
                }
            }
            if (!keep_fd(c, fd)) {
                close(fd);
                goto undo;
            }
        }
        if (leader < 0 && !keep_leader(c, -1)) goto undo;
    }
    c->threads++;
    return;
undo:
    for (int i = at; i < c->fd_count; i++) close(c->fds[i]);
    c->fd_count = at;
    c->leader_count = leaders_at;
}

const char *sl_counters_start(SlCounters *c) {
    memset(c, 0, sizeof *c);
    pid_t self = (pid_t)syscall(SYS_gettid);
    int error = open_first(c, self);
    if (error) {
        close_all(c);
        c->refused = sl_counters_why(error, read_paranoid());
        return c->refused;
    }
    c->threads = 1;
    DIR *tasks = opendir("/proc/self/task");
    if (tasks) {
        struct dirent *entry;
        while ((entry = readdir(tasks))) {
            pid_t tid = (pid_t)atoi(entry->d_name);
            if (tid > 0 && tid != self) open_another(c, tid);
        }
        closedir(tasks);
    }
    for (int i = 0; i < c->leader_count; i++) {
        if (c->leaders[i] < 0) continue;
        ioctl(c->leaders[i], PERF_EVENT_IOC_RESET, PERF_IOC_FLAG_GROUP);
        ioctl(c->leaders[i], PERF_EVENT_IOC_ENABLE, PERF_IOC_FLAG_GROUP);
    }
    return NULL;
}

void sl_counters_stop(SlCounters *c) {
    if (c->refused) return;
    for (int i = 0; i < c->leader_count; i++) {
        if (c->leaders[i] >= 0) ioctl(c->leaders[i], PERF_EVENT_IOC_DISABLE, PERF_IOC_FLAG_GROUP);
    }
    for (int i = 0; i < c->leader_count; i++) {
        if (c->leaders[i] < 0) continue;
        uint64_t got[3 + SL_COUNT_PER_GROUP];
        ssize_t n = read(c->leaders[i], got, sizeof got);
        if (n > 0) counters_add(&c->groups[i % SL_COUNT_GROUPS], got, (size_t)n / sizeof(uint64_t));
    }
    close_all(c);
}

#else

const char *sl_counters_start(SlCounters *c) {
    memset(c, 0, sizeof *c);
    c->refused = "counting needs Linux's perf_event_open, and this isn't Linux";
    return c->refused;
}

void sl_counters_stop(SlCounters *c) { (void)c; }

#endif

/* Where an event's count is read from: the group that has it, and its place there, or false. */
static bool find_kind(const SlCounters *c, int kind, int prefer, const SlCountGroup **group, int *at) {
    for (int pass = 0; pass < 2; pass++) {
        for (int g = 0; g < SL_COUNT_GROUPS; g++) {
            if (pass == 0 && g != prefer) continue;
            for (int i = 0; i < SL_COUNT_PER_GROUP; i++) {
                if (c->groups[g].kinds[i] == kind && c->groups[g].have[i] && c->groups[g].running > 0) {
                    *group = &c->groups[g];
                    *at = i;
                    return true;
                }
            }
        }
    }
    return false;
}

/* `top` over `bottom`, both from one group, if that group counted both. */
static bool share_of(const SlCounters *c, int g, int top, int bottom, double *out) {
    const SlCountGroup *group = &c->groups[g];
    if (group->running == 0) return false;
    int t = -1, b = -1;
    for (int i = 0; i < SL_COUNT_PER_GROUP; i++) {
        if (!group->have[i]) continue;
        if (group->kinds[i] == top) t = i;
        if (group->kinds[i] == bottom) b = i;
    }
    if (t < 0 || b < 0 || group->scaled[b] <= 0) return false;
    *out = group->scaled[t] / group->scaled[b];
    return true;
}

SlFigures sl_counters_figures(const SlCounters *c, double per) {
    SlFigures f;
    memset(&f, 0, sizeof f);
    f.threads = c->threads;
    if (per <= 0) per = 1;
    static const int HOME[SL_COUNT_KINDS] = {0, 0, 0, 0, 0, 1, 1, 1, 1};
    for (int kind = 0; kind < SL_COUNT_KINDS; kind++) {
        const SlCountGroup *group;
        int at;
        if (find_kind(c, kind, HOME[kind], &group, &at)) {
            f.has[kind] = true;
            f.total[kind] = group->scaled[at] / per;
        }
    }
    f.has_ipc = share_of(c, 0, SL_COUNT_INSTRUCTIONS, SL_COUNT_CYCLES, &f.ipc);
    f.has_front = share_of(c, 0, SL_COUNT_STALLED_FRONT, SL_COUNT_CYCLES, &f.front_share);
    if ((f.has_cache = share_of(c, 0, SL_COUNT_CACHE_MISSES, SL_COUNT_INSTRUCTIONS, &f.cache_mpki))) {
        f.cache_mpki *= 1000;
        if (!share_of(c, 0, SL_COUNT_CACHE_MISSES, SL_COUNT_CACHE_REFERENCES, &f.cache_miss_share)) f.cache_miss_share = 0;
    }
    if ((f.has_branch = share_of(c, 1, SL_COUNT_BRANCH_MISSES, SL_COUNT_INSTRUCTIONS, &f.branch_mpki))) {
        f.branch_mpki *= 1000;
        if (!share_of(c, 1, SL_COUNT_BRANCH_MISSES, SL_COUNT_BRANCHES, &f.branch_miss_share)) f.branch_miss_share = 0;
    }
    f.has_l1d = share_of(c, 1, SL_COUNT_L1D_MISSES, SL_COUNT_L1D_LOADS, &f.l1d_miss_share);
    f.counted = 1;
    bool any = false;
    for (int g = 0; g < SL_COUNT_GROUPS; g++) {
        const SlCountGroup *group = &c->groups[g];
        bool opened = false;
        for (int i = 0; i < SL_COUNT_PER_GROUP; i++) opened = opened || group->have[i];
        if (!opened || group->enabled == 0) continue;
        any = true;
        double share = (double)group->running / (double)group->enabled;
        if (share < f.counted) f.counted = share;
        if (group->running < group->enabled) f.scaled = true;
        /* Fifty milliseconds is fifty turns. */
        if (group->running == 0 && group->enabled >= 50000000) f.never_ran = true;
    }
    if (!any) f.counted = 0;
    return f;
}

/* A count as a person reads it: 950, 48.1 K, 48.1 M, 2.31 G. */
static void say_count(FILE *out, double n) {
    if (n < 1000) fprintf(out, "%.0f", n);
    else if (n < 1e6) fprintf(out, "%.1f K", n / 1e3);
    else if (n < 1e9) fprintf(out, "%.1f M", n / 1e6);
    else fprintf(out, "%.2f G", n / 1e9);
}

/* Two or three figures that mean something: 1.84, 21.3, 0.021. */
static void say_figure(FILE *out, double n) {
    if (n >= 100) fprintf(out, "%.0f", n);
    else if (n >= 10) fprintf(out, "%.1f", n);
    else if (n >= 0.1 || n == 0) fprintf(out, "%.2f", n);
    else fprintf(out, "%.3f", n);
}

static void say_percent(FILE *out, double share) {
    double p = share * 100;
    if (p >= 10 || p == 0) fprintf(out, "%.0f%%", p);
    else if (p >= 1) fprintf(out, "%.1f%%", p);
    else fprintf(out, "%.2f%%", p);
}

void sl_counters_say(FILE *out, const SlFigures *f) {
    const char *gap = "";
    if (f->has_ipc) {
        say_figure(out, f->ipc);
        fputs(" instructions a cycle", out);
        gap = ", ";
    }
    if (f->has_cache) {
        fputs(gap, out);
        say_figure(out, f->cache_mpki);
        fputs(" cache misses per 1000 instructions", out);
        gap = ", ";
    }
    if (f->has_l1d) {
        fputs(gap, out);
        say_percent(out, f->l1d_miss_share);
        fputs(" of loads missed L1", out);
        gap = ", ";
    }
    if (f->has_branch) {
        fputs(gap, out);
        say_figure(out, f->branch_mpki);
        fputs(" branch misses per 1000 instructions", out);
        gap = ", ";
    }
    if (f->has_front) {
        fputs(gap, out);
        fputs("front end stalled ", out);
        say_percent(out, f->front_share);
        fputs(" of cycles", out);
        gap = ", ";
    }
    if (f->has[SL_COUNT_INSTRUCTIONS]) {
        fputs(gap, out);
        say_count(out, f->total[SL_COUNT_INSTRUCTIONS]);
        fputs(" instructions", out);
        gap = ", ";
    }
    if (f->never_ran) {
        fputs(*gap ? "; " : "", out);
        fputs("a group of counters never got onto the PMU, as when it hasn't that many free: the NMI watchdog holds one, and `sudo sysctl kernel.nmi_watchdog=0` frees it", out);
    } else if (!f->has_ipc || !f->has_cache || !f->has_l1d || !f->has_branch) {
        fputs(*gap ? "; " : "", out);
        fputs("too short for every group of counters to get a turn", out);
    } else if (f->scaled) {
        fputs(" (each group counted ", out);
        say_percent(out, f->counted);
        fputs(" of the time, and scaled)", out);
    }
}

void sl_counters_say_machine(FILE *out, const SlFigures *f) {
    static const char *const NAMES[SL_COUNT_KINDS] = {"cycles", "instructions", "stalled_front", "cache_references", "cache_misses", "branches", "branch_misses", "l1d_loads", "l1d_load_misses"};
    for (int kind = 0; kind < SL_COUNT_KINDS; kind++) {
        if (f->has[kind]) fprintf(out, "\t%s=%.1f", NAMES[kind], f->total[kind]);
    }
    if (f->has_ipc) fprintf(out, "\tipc=%.4f", f->ipc);
    if (f->has_cache) fprintf(out, "\tcache_mpki=%.4f\tcache_miss_share=%.4f", f->cache_mpki, f->cache_miss_share);
    if (f->has_l1d) fprintf(out, "\tl1d_miss_share=%.4f", f->l1d_miss_share);
    if (f->has_branch) fprintf(out, "\tbranch_mpki=%.4f\tbranch_miss_share=%.4f", f->branch_mpki, f->branch_miss_share);
    if (f->has_front) fprintf(out, "\tfront_stall_share=%.4f", f->front_share);
    fprintf(out, "\tcounted=%.4f\tscaled=%d\tthreads=%d", f->counted, f->scaled ? 1 : 0, f->threads);
    if (f->never_ran) fputs("\tnever_ran=1", out);
}

/* As `--machine` writes text: a tab, a line break, a carriage return and a backslash each as two characters. */
static void say_text(FILE *out, const char *text, size_t length) {
    for (size_t i = 0; i < length; i++) {
        switch (text[i]) {
        case '\t': fputs("\\t", out); break;
        case '\n': fputs("\\n", out); break;
        case '\r': fputs("\\r", out); break;
        case '\\': fputs("\\\\", out); break;
        default: fputc(text[i], out);
        }
    }
}

static SlCounters test_counters;
static bool test_counting;
static bool refusal_said;

void sl_counters_test_begin(void) {
    test_counting = sl_counters_start(&test_counters) == NULL;
}

void sl_counters_test_end(void) {
    if (test_counting) sl_counters_stop(&test_counters);
}

void sl_counters_test_say(void) {
    FILE *out = counters_out();
    const char *name = sl_counters_test ? sl_counters_test : "";
    if (sl_counters_machine) {
        fputs("counters\t", out);
        say_text(out, name, strlen(name));
        if (test_counters.refused) {
            fputs("\trefused=", out);
            say_text(out, test_counters.refused, strlen(test_counters.refused));
        } else {
            SlFigures f = sl_counters_figures(&test_counters, 1);
            sl_counters_say_machine(out, &f);
        }
        fputc('\n', out);
    } else if (test_counters.refused) {
        if (!refusal_said) fprintf(out, "        not counted: %s\n", test_counters.refused);
        refusal_said = true;
    } else {
        SlFigures f = sl_counters_figures(&test_counters, 1);
        fputs("        ", out);
        sl_counters_say(out, &f);
        fputc('\n', out);
    }
    fflush(out);
}

static int64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

SlBench *sl_bench_start(const char *label, int64_t label_length) {
    SlBench *b = calloc(1, sizeof *b);
    if (!b) {
        fputs("sloppy test: no memory to time a benchmark\n", stderr);
        exit(1);
    }
    b->label = label;
    b->label_length = (int)label_length;
    b->budget = 1000000000;
    const char *ms = getenv("SLOPPY_BENCH_MS");
    if (ms && atoll(ms) > 0) b->budget = atoll(ms) * 1000000;
    return b;
}

/* At the end of each batch: the clock is read only here, so what it costs is spread over a batch's runs. Warming up doubles the batch until a fifth
 * of the time's gone, and the last of those says how many runs make a fiftieth of the time, which is each batch of the measuring after it. */
bool sl_bench_turn(SlBench *b) {
    int64_t now = now_ns();
    switch (b->phase) {
    case 0:
        b->phase = 1;
        b->phase_began = b->began = now;
        b->batch = 1;
        b->left = 0;
        return true;
    case 1: {
        int64_t took = now - b->began;
        if (now - b->phase_began < b->budget / 5) {
            b->batch *= 2;
            b->left = b->batch - 1;
            b->began = now;
            return true;
        }
        double each = (double)took / (double)b->batch;
        double runs = each > 0 ? (double)(b->budget / 50) / each : 1e9;
        b->batch = runs < 1 ? 1 : runs > 1e9 ? 1000000000 : (uint64_t)runs;
        b->phase = 2;
        b->refused = sl_counters_start(&b->counters);
        b->phase_began = b->began = now_ns();
        b->left = b->batch - 1;
        return true;
    }
    case 2: {
        if (b->batches == b->cap) {
            int cap = b->cap ? b->cap * 2 : 64;
            double *more = realloc(b->per_run, (size_t)cap * sizeof *more);
            if (!more) {
                fputs("sloppy test: no memory to time a benchmark\n", stderr);
                exit(1);
            }
            b->per_run = more;
            b->cap = cap;
        }
        b->per_run[b->batches++] = (double)(now - b->began) / (double)b->batch;
        b->runs += b->batch;
        if (now - b->phase_began >= b->budget && b->batches >= 5) {
            if (!b->refused) sl_counters_stop(&b->counters);
            b->phase = 3;
            return false;
        }
        b->began = now;
        b->left = b->batch - 1;
        return true;
    }
    }
    return false;
}

static int by_value(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

void sl_bench_spread(const double *per_run, int n, double *low, double *middle, double *high, double *least) {
    *low = *middle = *high = *least = 0;
    if (n <= 0) return;
    double *sorted = malloc((size_t)n * sizeof *sorted);
    if (!sorted) return;
    memcpy(sorted, per_run, (size_t)n * sizeof *sorted);
    qsort(sorted, (size_t)n, sizeof *sorted, by_value);
    *least = sorted[0];
    *low = sorted[(n + 1) / 4]; /* the nearest of each quarter, by rank */
    *middle = n % 2 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
    *high = sorted[(3 * n - 1) / 4];
    free(sorted);
}

/* A time as a person reads it, to three figures: 12.3 ns, 456 µs, 1.92 ms, 1.23 s. */
static void say_time(FILE *out, double ns) {
    const char *unit = "ns";
    if (ns >= 1e9) ns /= 1e9, unit = "s";
    else if (ns >= 1e6) ns /= 1e6, unit = "ms";
    else if (ns >= 1e3) ns /= 1e3, unit = "µs";
    fprintf(out, ns >= 100 ? "%.0f %s" : ns >= 10 ? "%.1f %s" : "%.2f %s", ns, unit);
}

void sl_bench_end(SlBench *b, bool finished) {
    if (finished && b->phase == 3) {
        FILE *out = counters_out();
        const char *name = sl_counters_test ? sl_counters_test : "";
        double low, middle, high, least;
        sl_bench_spread(b->per_run, b->batches, &low, &middle, &high, &least);
        if (sl_counters_machine) {
            fputs("bench\t", out);
            say_text(out, name, strlen(name));
            fputc('\t', out);
            say_text(out, b->label, (size_t)b->label_length);
            fprintf(out, "\truns=%llu\tbatches=%d\tns=%.1f\tlow_ns=%.1f\thigh_ns=%.1f\tleast_ns=%.1f", (unsigned long long)b->runs, b->batches, middle, low, high, least);
            if (b->refused) {
                fputs("\trefused=", out);
                say_text(out, b->refused, strlen(b->refused));
            } else {
                SlFigures f = sl_counters_figures(&b->counters, (double)b->runs);
                sl_counters_say_machine(out, &f);
            }
            fputc('\n', out);
        } else {
            fprintf(out, "bench   %s", name);
            if (b->label_length > 0) fprintf(out, ": %.*s", b->label_length, b->label);
            fputs(": ", out);
            say_time(out, middle);
            fputs(" a run, the middle half ", out);
            say_time(out, low);
            fputs(" to ", out);
            say_time(out, high);
            fprintf(out, ", %llu runs\n", (unsigned long long)b->runs);
            if (b->refused) {
                if (!refusal_said) fprintf(out, "        not counted: %s\n", b->refused);
                refusal_said = true;
            } else {
                SlFigures f = sl_counters_figures(&b->counters, (double)b->runs);
                fputs("        a run: ", out);
                sl_counters_say(out, &f);
                fputc('\n', out);
            }
        }
        fflush(out);
    } else if (b->phase == 2 && !b->refused) {
        sl_counters_stop(&b->counters);
    }
    free(b->per_run);
    free(b);
}
