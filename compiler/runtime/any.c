/* `any<T>()` in a `sim test`, which only a test program that calls it has: codegen.odin writes this into it, so no other program pays for it.
 *
 * Every value `any` makes is built from a list of choices, each a number below a bound, where 0 is always the simplest: an empty list, a `None`, the first
 * variant, a 0. A run of a seed draws them from a generator seeded with it, and keeps them. When that run fails, shrinking runs the test again on shorter and
 * smaller lists of choices, as Hypothesis does, and keeps each one that still fails. A value is always made again by the same code from its choices, so a
 * rule a type has, or a type's own `any`, holds for a shrunk value as it did for the first. Past the end of a list that's being tried, every choice is 0.
 * Each list that's tried runs in a process of its own, forked from this one, which sends back how it went and what it drew. So one that crashes,
 * deadlocks or never ends takes only that process, and this one, which said the seed before it started, says what it found in the time it has. */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

/* A run that draws more than this gets 0 for the rest, which ends every list and picks the variant nearest a leaf, so a value always ends. */
#define SL_ANY_MOST_DRAWS 200000
/* What a run that crashed, deadlocked or never ended had drawn, as far as this, so another list of choices that would do the same isn't tried. */
#define SL_ANY_LIVE 4096
#define SL_ANY_MOST_WRONG 256
/* Shrinking gives up after this many runs, or this many seconds, whichever comes first, and says so. */
#define SL_ANY_MOST_RUNS 1000
#define SL_ANY_MOST_SECONDS 30

static struct {
    uint64_t *drawn; /* what this run drew, in order */
    size_t count, cap;
    const uint64_t *given; /* what it takes its choices from instead, while shrinking; NULL to draw */
    size_t given_count;
    uint64_t state; /* SplitMix64's, from the seed but apart from the order of tasks, which the seed also picks */
    int64_t size;
    bool on;
    bool gave_up; /* a rule couldn't be kept, which isn't the test failing, so nothing's shrunk */
    FILE *tell; /* where each value is said as it's made, on the run that's reported */
    uint64_t *live; /* in a run that's tried apart, memory its parent sees: how many it's drawn, then the first SL_ANY_LIVE of them, as they're drawn */
} sl_any;

const char *sl_any_called_as;

static uint64_t sl_any_next(void) {
    uint64_t z = (sl_any.state += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

/* A choice from 0 to `bound - 1`, with `bound` read as unsigned and 0 meaning all 64 bits. */
static int64_t sl_any_choose(int64_t bound, bool forced, uint64_t value) {
    const uint64_t n = (uint64_t)bound;
    uint64_t choice = 0;
    if (!sl_any.on || sl_any.count >= SL_ANY_MOST_DRAWS) return 0;
    if (sl_any.given) {
        if (sl_any.count < sl_any.given_count) choice = sl_any.given[sl_any.count];
    } else {
        choice = forced ? value : sl_any_next();
        if (n != 0) choice %= n;
    }
    if (n != 0 && choice >= n) choice %= n;
    if (sl_any.count == sl_any.cap) {
        sl_any.cap = sl_any.cap ? sl_any.cap * 2 : 256;
        sl_any.drawn = realloc(sl_any.drawn, sl_any.cap * sizeof *sl_any.drawn);
        if (!sl_any.drawn) abort();
    }
    sl_any.drawn[sl_any.count++] = choice;
    if (sl_any.live && sl_any.count <= SL_ANY_LIVE) {
        sl_any.live[sl_any.count] = choice;
        sl_any.live[0] = sl_any.count;
    }
    return (int64_t)choice;
}

int64_t sl_any_draw(int64_t bound) { return sl_any_choose(bound, false, 0); }

/* A choice that's `value` when it's drawn fresh, as the distance to an end is, so it's kept as a number that shrinks like any other. */
int64_t sl_any_draw_as(int64_t bound, int64_t value) { return sl_any_choose(bound, true, (uint64_t)value); }

int64_t sl_any_size(void) { return sl_any.size; }

/* Why `any` can't make a value here, or "" in a seeded run, on the test's own thread: anywhere else nothing picks the values. */
SlString *sl_any_refused(void) {
    const char *why = "";
    if (!sl_any.on) why = "`any` only makes values in a `sim test`, whose seed picks them: make the test that called it a `sim test`";
    else if (sl_sim_run() == 0) why = "`any` only makes values on the test's own thread, where its seed picks them, and not in work sent to another core: make the value first, and send it";
    return sl_string_copy(why, (int64_t)strlen(why));
}

/* What the value being made is bound to, given once: a value made inside it, by a type's own `any`, isn't said on its own. */
SlString *sl_any_label(void) {
    const char *label = sl_any_called_as;
    sl_any_called_as = NULL;
    return label ? sl_string_copy(label, (int64_t)strlen(label)) : sl_string_copy("", 0);
}

bool sl_any_telling(void) { return sl_any.tell != NULL; }

void sl_any_gave_up(void) { sl_any.gave_up = true; }

void sl_any_tell(const SlString *label, const SlString *text) {
    if (!sl_any.tell) return;
    fprintf(sl_any.tell, "  %.*s = %.*s\n", (int)label->len, label->bytes, (int)text->len, text->bytes);
    fflush(sl_any.tell);
}

/* Early seeds make small values, and later ones larger, so the first failure found tends to be small. */
static int64_t sl_any_size_of(uint64_t seed) { return seed < 100 ? (int64_t)seed : 100; }

/* Where the choices of the run about to start come from: the seed, or `given`, while shrinking. */
static void sl_any_start(uint64_t seed, const uint64_t *given, size_t given_count) {
    sl_any.count = 0;
    sl_any.given = given;
    sl_any.given_count = given_count;
    sl_any.state = seed ^ 0x5be7a1d3c0ffee00u;
    sl_any.size = sl_any_size_of(seed);
    sl_any_called_as = NULL;
    sl_any.gave_up = false;
    sl_any.on = true;
}

/* Whether `a` is simpler than `b`: shorter, or as long and smaller at the first place they differ. */
static bool sl_any_simpler(const uint64_t *a, size_t an, const uint64_t *b, size_t bn) {
    if (an != bn) return an < bn;
    for (size_t i = 0; i < an; i++) if (a[i] != b[i]) return a[i] < b[i];
    return false;
}

static long long sl_any_now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long long)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* When a test with a timeout has to be over, on the clock above, or 0: set in the process its timeout runs it in, and only in a program with `any`. */
long long sl_any_deadline_ms;

/* What a run that's tried in a process of its own sends back: how it went, where it failed, and the choices it drew. */
typedef struct {
    bool passed, gave_up;
    uint64_t count;
    char failed_at[512];
} SlAnyTried;

typedef struct {
    bool (*test)(void);
    uint64_t seed;
    uint64_t *best; /* the simplest list of choices found that still fails */
    size_t count;
    int runs, steps;
    long long ends, each; /* when shrinking has to stop, and how long one run that's tried gets */
    bool out_of_time;
    int said; /* what a run that's tried writes to stderr, to tell where it failed */
    char failed_at[512]; /* where the first run failed, as `orders.slop:12: assertion failed` */
    uint64_t *drawn; /* what the last run that's tried drew */
    size_t drawn_count;
    uint64_t *live; /* what a run that's tried draws as it draws it, in memory it shares with this process */
    uint64_t *wrong[SL_ANY_MOST_WRONG]; /* what each run that crashed, deadlocked or never ended drew, its count first */
    int wrongs;
} SlShrink;

/* Where a failure is said, from what a run wrote to stderr: the first line of the form `PATH:LINE: WHAT`, as `orders.slop:12: assertion failed`, a panic's
 * `<prelude>:40: panic` or a `try`'s `orders.slop:9: test failed with an error`, up to that, so the same check failing on other values is the same place.
 * The end of what it wrote is read, as a run can say a lot before it fails. */
static void sl_any_failed_at(int said, char *into, size_t room) {
    static char text[1 << 18];
    into[0] = 0;
    const off_t size = lseek(said, 0, SEEK_END);
    const off_t from = size > (off_t)sizeof text - 1 ? size - (off_t)sizeof text + 1 : 0;
    const ssize_t got = pread(said, text, sizeof text - 1, from);
    if (got <= 0) return;
    text[got] = 0;
    for (char *line = text; *line;) {
        char *end = strchr(line, '\n');
        if (end) *end = 0;
        /* A place has no space in it, and is followed by `: `, a line number before that. */
        char *at = strstr(line, ": ");
        if (at && at > line && memchr(line, ' ', (size_t)(at - line)) == NULL) {
            char *digits = at;
            while (digits > line && digits[-1] >= '0' && digits[-1] <= '9') digits--;
            if (digits < at && digits > line && digits[-1] == ':') {
                char *what = at + 2, *what_end = strstr(what, ": ");
                const size_t length = what_end ? (size_t)(what_end - line) : strlen(line);
                if (what[0] && what[0] != ' ') {
                    snprintf(into, room, "%.*s", (int)length, line);
                    return;
                }
            }
        }
        if (!end) break;
        line = end + 1;
    }
}

static bool sl_any_write_all(int fd, const void *from, size_t length) {
    const char *at = from;
    while (length > 0) {
        const ssize_t went = write(fd, at, length);
        if (went < 0 && errno == EINTR) continue;
        if (went <= 0) return false;
        at += went;
        length -= (size_t)went;
    }
    return true;
}

/* Reads `length` bytes from `fd` by `ends`, or says it couldn't. */
static bool sl_any_read_all(int fd, void *into, size_t length, long long ends) {
    char *at = into;
    while (length > 0) {
        const long long left = ends - sl_any_now_ms();
        if (left <= 0) return false;
        struct pollfd ready = {.fd = fd, .events = POLLIN};
        const int seen = poll(&ready, 1, left > 1000 ? 1000 : (int)left);
        if (seen < 0 && errno == EINTR) continue;
        if (seen <= 0) continue;
        const ssize_t got = read(fd, at, length);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return false;
        at += got;
        length -= (size_t)got;
    }
    return true;
}

static bool (*sl_any_child_test)(void);
static bool sl_any_child_passed;
static bool sl_any_child_run(void) {
    sl_any_child_passed = sl_any_child_test();
    return true;
}

/* How a run that's tried is seen: not at all, with its stderr kept to read where it failed; as it is, saying what it makes; or only what it makes, for one
 * whose failure has been seen already. */
typedef enum { SL_ANY_TRIED, SL_ANY_SHOWN, SL_ANY_VALUES } SlAnySeen;

/* Runs the test on `given` in a process of its own, so a run that crashes, deadlocks or never ends takes only that process with it. 1 if it failed, 0 if
 * it passed, and -1 if it ended any other way or ran out of time, which isn't the same failure. */
static int sl_any_apart(SlShrink *s, const uint64_t *given, size_t count, SlAnySeen seen, SlAnyTried *tried) {
    const bool telling = seen != SL_ANY_TRIED;
    if (!telling && (ftruncate(s->said, 0) != 0 || lseek(s->said, 0, SEEK_SET) != 0)) return -1;
    int pipe_ends[2];
    if (pipe(pipe_ends) != 0) return -1;
    fflush(stdout);
    fflush(stderr);
    if (s->live) s->live[0] = UINT64_MAX; /* until the run starts, so one that never did isn't taken for one that went wrong at once */
    const pid_t child = fork();
    if (child < 0) {
        close(pipe_ends[0]);
        close(pipe_ends[1]);
        return -1;
    }
    if (child == 0) {
        close(pipe_ends[0]);
        sl_tasks_after_fork();
        if (telling) sl_any.tell = fdopen(dup(2), "w");
        if (seen != SL_ANY_SHOWN) {
            const int nothing = open("/dev/null", O_WRONLY);
            if (nothing >= 0) dup2(nothing, 1);
            dup2(telling ? nothing : s->said, 2);
        }
        /* Only this thread is here, so the seed can go where `sl_sim_test` reads it. */
        char seed[32];
        snprintf(seed, sizeof seed, "%llu", (unsigned long long)s->seed);
        setenv("SLOPPY_SIM_SEED", seed, 1);
        sl_any_start(s->seed, given, count);
        if (s->live) s->live[0] = 0;
        sl_any.live = s->live;
        sl_any_child_test = s->test;
        sl_any_child_passed = false;
        sl_sim_test(sl_any_child_run);
        sl_any.on = false;
        fflush(stdout);
        fflush(stderr);
        if (sl_any.tell) fflush(sl_any.tell);
        SlAnyTried sent = {.passed = sl_any_child_passed, .gave_up = sl_any.gave_up, .count = sl_any.count};
        if (!telling) sl_any_failed_at(s->said, sent.failed_at, sizeof sent.failed_at);
        const bool ok = sl_any_write_all(pipe_ends[1], &sent, sizeof sent) && sl_any_write_all(pipe_ends[1], sl_any.drawn, sl_any.count * sizeof *sl_any.drawn);
        _exit(ok ? 0 : 1);
    }
    close(pipe_ends[1]);
    const long long ends = sl_any_now_ms() + s->each < s->ends ? sl_any_now_ms() + s->each : s->ends;
    int went = -1;
    if (sl_any_read_all(pipe_ends[0], tried, sizeof *tried, ends) && tried->count <= SL_ANY_MOST_DRAWS) {
        if (s->drawn_count < tried->count + 1) {
            s->drawn = realloc(s->drawn, (tried->count + 1) * sizeof *s->drawn);
            if (!s->drawn) abort();
        }
        if (sl_any_read_all(pipe_ends[0], s->drawn, tried->count * sizeof *s->drawn, ends)) {
            s->drawn_count = tried->count;
            went = tried->passed ? 0 : 1;
        }
    }
    close(pipe_ends[0]);
    int status = 0;
    if (went < 0) kill(child, SIGKILL);
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    if (went >= 0 && !(WIFEXITED(status) && WEXITSTATUS(status) == 0)) went = -1;
    return went;
}

static bool sl_shrink_spent(SlShrink *s) {
    if (s->runs >= SL_ANY_MOST_RUNS) return true;
    if (sl_any_now_ms() + s->each > s->ends) s->out_of_time = true;
    return s->out_of_time;
}

/* Whether `candidate` starts as one that went wrong did, as far as that one drew, where every choice past its end is 0. Then it's that run again. */
static bool sl_shrink_went_wrong(const SlShrink *s, const uint64_t *candidate, size_t count) {
    for (int w = 0; w < s->wrongs; w++) {
        const uint64_t *drew = s->wrong[w] + 1;
        const size_t length = (size_t)s->wrong[w][0];
        bool same = true;
        for (size_t i = 0; same && i < length; i++) same = (i < count ? candidate[i] : 0) == drew[i];
        if (same) return true;
    }
    return false;
}

/* Runs the test on `candidate`, and keeps what it drew as the best if it still fails, in the same place, and is simpler. */
static bool sl_shrink_try(SlShrink *s, const uint64_t *candidate, size_t count) {
    if (sl_shrink_spent(s) || !sl_any_simpler(candidate, count, s->best, s->count) || sl_shrink_went_wrong(s, candidate, count)) return false;
    s->runs++;
    SlAnyTried tried;
    const int went = sl_any_apart(s, candidate, count, SL_ANY_TRIED, &tried);
    /* One that crashed, deadlocked or never ended isn't the same failure, and nor is another that would draw what it drew, so that's kept. */
    if (went < 0 && s->live && s->live[0] < SL_ANY_LIVE && s->wrongs < SL_ANY_MOST_WRONG) {
        const size_t length = (size_t)s->live[0] + 1;
        uint64_t *kept = malloc(length * sizeof *kept);
        if (kept) {
            memcpy(kept, s->live, length * sizeof *kept);
            s->wrong[s->wrongs++] = kept;
        }
    }
    if (went != 1 || tried.gave_up || strcmp(tried.failed_at, s->failed_at) != 0) return false;
    /* What it drew can be shorter than what it was given, when a list ended sooner; that's the one to keep. */
    if (!sl_any_simpler(s->drawn, s->drawn_count, s->best, s->count)) return false;
    memcpy(s->best, s->drawn, s->drawn_count * sizeof *s->best);
    s->count = s->drawn_count;
    s->steps++;
    return true;
}

static void sl_shrink(SlShrink *s) {
    uint64_t *candidate = malloc((s->count + 1) * sizeof *candidate);
    if (!candidate) abort();
    for (bool better = true; better && !sl_shrink_spent(s);) {
        better = false;
        /* Leave out a run of choices, as one item of a list, from the end back, longer runs first. An item of a list of `u8`s is three: whether
         * the list goes on, and the number's two. */
        for (size_t k = 8; k >= 1; k--) {
            for (size_t i = s->count >= k ? s->count - k + 1 : 0; i-- > 0 && !sl_shrink_spent(s);) {
                if (i + k > s->count) continue;
                memcpy(candidate, s->best, i * sizeof *candidate);
                memcpy(candidate + i, s->best + i + k, (s->count - i - k) * sizeof *candidate);
                better |= sl_shrink_try(s, candidate, s->count - k);
            }
        }
        /* Make a run of them 0, the simplest, which can end a list where it is. */
        for (size_t k = 8; k >= 1; k /= 2) {
            for (size_t i = 0; i + k <= s->count && !sl_shrink_spent(s); i++) {
                bool zero = true;
                for (size_t j = i; j < i + k; j++) zero = zero && s->best[j] == 0;
                if (zero) continue;
                memcpy(candidate, s->best, s->count * sizeof *candidate);
                memset(candidate + i, 0, k * sizeof *candidate);
                better |= sl_shrink_try(s, candidate, s->count);
            }
        }
        /* Lower each one as far as it'll go, halving the distance each time. */
        for (size_t i = 0; i < s->count && !sl_shrink_spent(s); i++) {
            uint64_t low = 0, high = s->best[i];
            while (low + 1 < high && i < s->count && !sl_shrink_spent(s)) {
                const uint64_t middle = low + (high - low) / 2;
                memcpy(candidate, s->best, s->count * sizeof *candidate);
                candidate[i] = middle;
                if (sl_shrink_try(s, candidate, s->count)) {
                    better = true;
                    high = i < s->count ? s->best[i] : 0;
                } else {
                    low = middle;
                }
            }
        }
    }
    free(candidate);
}

/* When shrinking has to stop: after 30 seconds, and before the test's own timeout, and the whole run's, which `sloppy test` says in SLOPPY_TEST_DEADLINE
 * as milliseconds since 1970. Each leaves room for the run that's reported. */
static long long sl_any_shrink_ends(long long now, long long each) {
    long long ends = now + SL_ANY_MOST_SECONDS * 1000LL;
    if (sl_any_deadline_ms > 0 && sl_any_deadline_ms - each - 200 < ends) ends = sl_any_deadline_ms - each - 200;
    const char *whole = getenv("SLOPPY_TEST_DEADLINE");
    if (whole) {
        struct timespec wall;
        clock_gettime(CLOCK_REALTIME, &wall);
        const long long left = strtoll(whole, NULL, 10) - ((long long)wall.tv_sec * 1000 + wall.tv_nsec / 1000000);
        if (now + left - each - 1000 < ends) ends = now + left - each - 1000;
    }
    return ends;
}

/* Shrinks the failing run of `seed`, and runs the smallest again where it can be seen, saying what it made. The seed has been said already, so whatever
 * happens here, it's known. */
static void sl_any_shrink(bool (*test)(void), uint64_t seed, long long took) {
    SlShrink s = {.test = test, .seed = seed, .count = sl_any.count, .said = -1};
    s.best = malloc((s.count + 1) * sizeof *s.best);
    if (!s.best) abort();
    memcpy(s.best, sl_any.drawn, s.count * sizeof *s.best);
    const size_t at_first = s.count;
    /* One run gets twenty times what the first took, and at least two seconds, so one that never ends is given up on, and one that's only slowed by a
     * busy machine isn't taken for it. */
    s.each = took * 20 > 2000 ? took * 20 : 2000;
    s.live = mmap(NULL, (SL_ANY_LIVE + 1) * sizeof *s.live, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (s.live == MAP_FAILED) s.live = NULL;
    const long long now = sl_any_now_ms();
    s.ends = sl_any_shrink_ends(now, s.each);
    FILE *said = tmpfile();
    if (!said || s.ends - now < 2 * s.each) {
        fprintf(stderr, "there isn't time left, within the test's timeout or the whole run's, to shrink what it made\n");
    } else {
        s.said = fileno(said);
        /* Once more where nobody sees it, to learn where it failed, which it does again on the same choices. */
        SlAnyTried first;
        const int again = sl_any_apart(&s, s.best, s.count, SL_ANY_TRIED, &first);
        snprintf(s.failed_at, sizeof s.failed_at, "%s", first.failed_at);
        if (again != 1) {
            fprintf(stderr, "the same choices didn't fail the same way when run again, so the test depends on more than its seed, and nothing was shrunk\n");
        } else if (!s.failed_at[0]) {
            fprintf(stderr, "it didn't fail at an `assert`, a panic or a `try` that says where, so there's no place to keep it failing at, and nothing was shrunk; what it made:\n");
        } else {
            sl_shrink(&s);
            if (s.steps > 0) {
                if (s.out_of_time) fprintf(stderr, "shrunk in %d step%s, from %zu choices to %zu, in %d run%s before its time ran out, so another run may stop elsewhere; the smallest that still fails:\n", s.steps, s.steps == 1 ? "" : "s", at_first, s.count, s.runs, s.runs == 1 ? "" : "s");
                else fprintf(stderr, "shrunk in %d step%s, from %zu choices to %zu, in %d run%s of at most %d in %d seconds; the smallest that still fails:\n", s.steps, s.steps == 1 ? "" : "s", at_first, s.count, s.runs, s.runs == 1 ? "" : "s", SL_ANY_MOST_RUNS, SL_ANY_MOST_SECONDS);
            } else {
                fprintf(stderr, "nothing smaller fails in the same place, of %d run%s tried; what it made:\n", s.runs, s.runs == 1 ? "" : "s");
            }
        }
        fflush(stderr);
        /* Again, as the one that's kept, saying each value as it's made. If it's the first run's, what it says has been seen, so only the values are. */
        if (again == 1) {
            SlAnyTried shown;
            s.ends = sl_any_now_ms() + s.each;
            sl_any_apart(&s, s.best, s.count, s.steps > 0 ? SL_ANY_SHOWN : SL_ANY_VALUES, &shown);
        }
    }
    if (said) fclose(said);
    free(s.drawn);
    for (int w = 0; w < s.wrongs; w++) free(s.wrong[w]);
    if (s.live) munmap(s.live, (SL_ANY_LIVE + 1) * sizeof *s.live);
    free(s.best);
    fflush(stderr);
}

/* What `sl_sim_test` runs for each seed in a program that calls `any`: the test, on choices the seed draws. When it fails, the seed is said and what it
 * made is shrunk before `sl_sim_test` says the seed again, as it does for any `sim test`. */
static bool (*sl_any_seeded_test)(void);
static uint64_t sl_any_next_seed;
static bool sl_any_seeded(void) {
    const uint64_t seed = sl_any_next_seed++;
    const long long began = sl_any_now_ms();
    sl_any_start(seed, NULL, 0);
    const bool passed = sl_any_seeded_test();
    sl_any.on = false;
    if (passed) return true;
    fflush(stdout);
    fflush(stderr);
    /* A rule `any` couldn't keep isn't the test failing, so there's nothing to shrink. */
    if (sl_any.gave_up || sl_any.count == 0) return false;
    fprintf(stderr, "a simulated test failed with seed %llu, and what it made is being shrunk\n", (unsigned long long)seed);
    fflush(stderr);
    sl_any_shrink(sl_any_seeded_test, seed, sl_any_now_ms() - began);
    return false;
}

/* `sl_sim_test`, for a program that calls `any`: each seed once, and a failure's choices shrunk, then that run again, with what it made said. */
bool sl_any_test(bool (*test)(void)) {
    const char *only = getenv("SLOPPY_SIM_SEED");
    sl_any_next_seed = only ? strtoull(only, NULL, 10) : 1;
    sl_any_seeded_test = test;
    return sl_sim_test(sl_any_seeded);
}
