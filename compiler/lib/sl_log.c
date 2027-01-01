/*
 * The part of `import std/log` that can't be Sloppy: writing that never holds up the program.
 *
 * Each sink has a ring with one producer at a time and one consumer, a thread of its own that does the blocking. The producer is the program's thread, or, with
 * tasks on other cores, whichever holds `log_lock`. The ring takes no lock, which also makes it safe to wait for from a signal handler: whatever the handler interrupted can't be holding anything the
 * writer needs. Each sink has its own so that a stuck disk doesn't hold up stdout. A full ring loses lines, and says so, rather than making anyone wait.
 *
 * Stdout goes straight out when nothing's waiting and writing can't block, which keeps it in order with `print` and means a simple program never starts a thread.
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#ifdef __linux__
#include <sys/syscall.h>
#include <sys/uio.h>
#endif
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <sys/select.h>
#endif

#include "sl_log.h"

#define RING_BYTES ((uint64_t)1024 * 1024)
#define MAX_WRITERS 32
/* How long a writer gathers lines after being woken, so that many lines cost one write and one wake. SLOPPY_LOG_HOLD_MS changes it; tests use that to keep a line buffered. */
#define HOLD_MS 5
/* A stuck sink can hold up the end of the program by this much, and no more. */
#define LAST_WAIT_MS 2000

enum { LEVEL_TRACE, LEVEL_DEBUG, LEVEL_INFO, LEVEL_WARN, LEVEL_ERROR, LEVEL_OFF };
enum { ROTATE_NEVER, ROTATE_DAILY, ROTATE_SIZE };

typedef struct Writer {
    char *ring;
    _Atomic uint64_t head, tail; /* only ever go up; the place in the ring is the remainder */
    _Atomic uint64_t wanted; /* someone's waiting for head to get this far */
    _Atomic uint64_t dropped;
    _Atomic bool asleep;
    int wake[2];
    bool started;
    char *scratch;
    uint64_t last_said;
    bool failing;
    /* What it writes to. A NULL path is stdout. */
    char *path;
    int fd;
    int rotate;
    int64_t size;
    int64_t keep;
} Writer;

static Writer standard_out = {.fd = STDOUT_FILENO};
static Writer *writers[MAX_WRITERS] = {&standard_out};
static int writer_count = 1;
static int hold_ms = HOLD_MS;

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}

static void say(const char *format, const char *what, const char *why) {
    char text[1024];
    int n = snprintf(text, sizeof text, format, what, why);
    if (n >= (int)sizeof text) n = (int)sizeof text - 1;
    if (n > 0) (void)!write(STDERR_FILENO, text, (size_t)n);
}

static const char *writer_name(const Writer *w) { return w->path ? w->path : "stdout"; }

/* Which levels are on. */

typedef struct Rule {
    char *name;
    size_t length;
    int level;
} Rule;

static Rule *rules;
static int rule_count;
static bool has_root_rule;
static int root_rule;
static int unruled = LEVEL_INFO;
/* The lowest level anything could produce, so nearly every call that's off stops at one comparison. Until the rules are read, every call has to go and look. */
static _Atomic int lowest = -1;
static bool rules_read;

static int level_named(const char *text, size_t length) {
    static const char *const NAMES[] = {"trace", "debug", "info", "warn", "error", "off"};
    for (int level = 0; level <= LEVEL_OFF; level++) {
        if (strlen(NAMES[level]) == length && strncasecmp(text, NAMES[level], length) == 0) return level;
    }
    return -1;
}

static void add_rule(const char *name, size_t length, int level) {
    if (length == 0) {
        has_root_rule = true;
        root_rule = level;
        return;
    }
    for (int i = 0; i < rule_count; i++) {
        if (rules[i].length == length && memcmp(rules[i].name, name, length) == 0) {
            rules[i].level = level;
            return;
        }
    }
    Rule *more = realloc(rules, (size_t)(rule_count + 1) * sizeof(Rule));
    char *copy = malloc(length);
    if (!more || !copy) abort();
    memcpy(copy, name, length);
    rules = more;
    rules[rule_count++] = (Rule){copy, length, level};
}

static void trim(const char **from, const char **to) {
    while (*from < *to && ((*from)[0] == ' ' || (*from)[0] == '\t')) (*from)++;
    while (*to > *from && ((*to)[-1] == ' ' || (*to)[-1] == '\t')) (*to)--;
}

/* `info,orders=debug,orders.billing=trace`. What can't be read is reported and left out, because a typo in a setting mustn't take a program down. */
static void read_rules(const char *text, size_t length, const char *from_where) {
    const char *end = text + length;
    while (text < end) {
        const char *comma = memchr(text, ',', (size_t)(end - text));
        const char *stop = comma ? comma : end;
        const char *equals = memchr(text, '=', (size_t)(stop - text));
        const char *name = text, *name_end = equals ? equals : text;
        const char *value = equals ? equals + 1 : text, *value_end = stop;
        trim(&name, &name_end);
        trim(&value, &value_end);
        if (value < value_end || equals) {
            int level = level_named(value, (size_t)(value_end - value));
            if (level >= 0) {
                add_rule(name, (size_t)(name_end - name), level);
            } else {
                char entry[256];
                snprintf(entry, sizeof entry, "%.*s", (int)(stop - text), text);
                say("log: can't read `%s` in %s, so it's left out. A rule is `name=level` or just `level`, and the levels are trace, debug, info, warn, error and off.\n", entry, from_where);
            }
        }
        text = comma ? comma + 1 : end;
    }
}

static void settle_rules(void) {
    int low = has_root_rule ? root_rule : unruled;
    for (int i = 0; i < rule_count; i++) {
        if (rules[i].level < low) low = rules[i].level;
    }
    lowest = low;
}

/* With tasks on other cores any of them can reach this, so it's under one lock, which a program on one thread never takes. Log lines aren't frequent enough for
 * that to matter, and a level that's off is answered from `lowest` without it. */
static pthread_mutex_t log_lock = PTHREAD_MUTEX_INITIALIZER;

static bool log_lock_take(void) {
    const bool many = sl_threads_many();
    if (many) pthread_mutex_lock(&log_lock);
    return many;
}

static void log_lock_give(bool taken) {
    if (taken) pthread_mutex_unlock(&log_lock);
}

static void reset_rules(const char *text, size_t length) {
    for (int i = 0; i < rule_count; i++) free(rules[i].name);
    free(rules);
    rules = NULL;
    rule_count = 0;
    has_root_rule = false;
    if (text) read_rules(text, length, "the levels given to `log.setup`");
    /* What's set from outside the program wins, as with any logger worth having. */
    const char *from_outside = getenv("SLOPPY_LOG");
    if (from_outside) read_rules(from_outside, strlen(from_outside), "SLOPPY_LOG");
    rules_read = true;
    settle_rules();
}

/* The longest rule that's this logger or one above it: `orders` covers `orders.billing`, and not `ordersoon`. */
static bool nearest_rule(const SlString *logger, int *level) {
    size_t best = 0;
    bool found = false;
    for (int i = 0; i < rule_count; i++) {
        const Rule *r = &rules[i];
        if (r->length < best || r->length > (size_t)logger->len) continue;
        if (r->length < (size_t)logger->len && logger->bytes[r->length] != '.') continue;
        if (memcmp(logger->bytes, r->name, r->length) != 0) continue;
        best = r->length;
        *level = r->level;
        found = true;
    }
    if (!found && has_root_rule) {
        *level = root_rule;
        found = true;
    }
    return found;
}

static bool enabled_slowly(const SlString *logger, int64_t level) {
    if (!rules_read) reset_rules(NULL, 0);
    if (level < lowest) return false;
    int threshold = unruled;
    (void)nearest_rule(logger, &threshold);
    return level >= threshold;
}

bool sl_log_enabled(const SlString *logger, int64_t level) {
    if (level < atomic_load_explicit(&lowest, memory_order_relaxed)) return false;
    const bool locked = log_lock_take();
    const bool enabled = enabled_slowly(logger, level);
    log_lock_give(locked);
    return enabled;
}

int64_t sl_log_rule(const SlString *logger) {
    int threshold = LEVEL_INFO;
    const bool locked = log_lock_take();
    if (!rules_read) reset_rules(NULL, 0);
    (void)nearest_rule(logger, &threshold);
    log_lock_give(locked);
    return threshold;
}

void sl_log_rules(const SlString *text) {
    const bool locked = log_lock_take();
    reset_rules(text->bytes, (size_t)text->len);
    log_lock_give(locked);
}

void sl_log_unruled(int64_t level) {
    const bool locked = log_lock_take();
    unruled = (int)level;
    if (!rules_read) reset_rules(NULL, 0);
    settle_rules();
    log_lock_give(locked);
}

/* What `setup` made. Another core can use it only if all of it can go there, which a sink holding something mutable can't. If it can't, what's logged there goes to the console. */

static SlObj *held_config;
static SlClosure *held_flush;
static bool config_crosses;

static void config_share(void) {
    const bool locked = log_lock_take();
    bool (*const share)(SlObj *) = __atomic_load_n(&sl_share_quietly, __ATOMIC_RELAXED);
    if (held_config && !config_crosses && share) config_crosses = share(held_config);
    log_lock_give(locked);
}

bool sl_log_other_core(void) { return sl_worker_thread; }

/* A wrong setting from outside is reported once, however many lines are logged with nothing set up. */
bool sl_log_first_complaint(void) {
    static _Atomic bool said;
    return !atomic_exchange(&said, true);
}

void *sl_log_config(void) {
    const bool locked = log_lock_take();
    void *config = NULL;
    if (held_config && (!sl_worker_thread || config_crosses)) {
        sl_retain(held_config);
        config = held_config;
    }
    log_lock_give(locked);
    return config;
}

static void hear_about_the_end(void);

void sl_log_install(void *config, void *flush) {
    const bool locked = log_lock_take();
    if (config) hear_about_the_end();
    SlObj *old_config = held_config;
    SlClosure *old_flush = held_flush;
    held_config = config;
    held_flush = flush;
    config_crosses = false;
    __atomic_store_n(&sl_before_crossing, config_share, __ATOMIC_RELAXED);
    log_lock_give(locked);
    config_share();
    sl_release(old_flush);
    sl_release(old_config);
}

/* Time. */

int64_t sl_log_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

SlString *sl_log_stamp(int64_t nanos, bool utc) {
    time_t seconds = (time_t)(nanos / 1000000000);
    struct tm tm;
    sl_zone_lock(); /* both of these go through libc's zone, which `time` asks it to look at again */
    if (utc) {
        gmtime_r(&seconds, &tm);
    } else {
        localtime_r(&seconds, &tm);
    }
    sl_zone_unlock();
    char text[64];
    int n = snprintf(text, sizeof text, "%04d-%02d-%02d%c%02d:%02d:%02d.%03d%s", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, utc ? 'T' : ' ', tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(nanos % 1000000000 / 1000000), utc ? "Z" : "");
    return sl_string_copy(text, n);
}

/* Files, which only the writer's own thread touches once they're set up. */

static bool open_file(Writer *w) {
    if (w->fd >= 0) close(w->fd);
    w->fd = open(w->path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    return w->fd >= 0;
}

static void failed(Writer *w, const char *doing) {
    if (w->failing) return;
    w->failing = true;
    char what[PATH_MAX + 64];
    snprintf(what, sizeof what, "%s %s", doing, writer_name(w));
    say("log: can't %s: %s. What's logged there is lost until that changes, and nothing else is affected.\n", what, strerror(errno));
}

static long day_of(time_t at) {
    struct tm tm;
    sl_zone_lock();
    localtime_r(&at, &tm);
    sl_zone_unlock();
    return (long)(tm.tm_year + 1900) * 1000 + tm.tm_yday;
}

static bool rotation_due(const Writer *w, const struct stat *file, int64_t coming) {
    if (file->st_size == 0) return false;
    if (w->rotate == ROTATE_SIZE) return file->st_size + coming > w->size;
    if (w->rotate == ROTATE_DAILY) return day_of(file->st_mtime) != day_of(time(NULL));
    return false;
}

static void numbered(char *out, size_t size, const char *path, int64_t number) { snprintf(out, size, "%s.%lld", path, (long long)number); }

/* From the oldest down, so a crash partway leaves a gap in the numbers and nothing lost but the one that was going anyway. */
static void shift_old_files(const Writer *w) {
    char from[PATH_MAX + 32], to[PATH_MAX + 32];
    if (w->keep <= 0) {
        unlink(w->path);
        return;
    }
    numbered(to, sizeof to, w->path, w->keep);
    unlink(to);
    for (int64_t i = w->keep - 1; i >= 1; i--) {
        numbered(from, sizeof from, w->path, i);
        numbered(to, sizeof to, w->path, i + 1);
        (void)rename(from, to);
    }
    numbered(to, sizeof to, w->path, 1);
    (void)rename(w->path, to);
}

/* Several processes can share a file, as `http.workers` do, so whoever finds it's due locks the directory and checks again, since another process might just have done it.
 * A process still holding the old file writes to it until it next looks: its lines are whole, and in the file that's now `.1`, so nothing's lost. */
static void rotate_if_due(Writer *w, int64_t coming) {
    if (w->fd < 0 && !open_file(w)) return;
    struct stat ours, there;
    if (fstat(w->fd, &ours) != 0 || !S_ISREG(ours.st_mode)) return;
    if (stat(w->path, &there) != 0 || there.st_ino != ours.st_ino || there.st_dev != ours.st_dev) {
        (void)open_file(w);
        return;
    }
    if (!rotation_due(w, &ours, coming)) return;

    char directory[PATH_MAX + 1];
    const char *slash = strrchr(w->path, '/');
    if (slash) {
        snprintf(directory, sizeof directory, "%.*s", (int)(slash - w->path + (slash == w->path ? 1 : 0)), w->path);
    } else {
        strcpy(directory, ".");
    }
    int lock = open(directory, O_RDONLY | O_CLOEXEC);
    if (lock >= 0) {
        while (flock(lock, LOCK_EX) != 0 && errno == EINTR) {
        }
    }
    if (stat(w->path, &there) == 0 && there.st_ino == ours.st_ino && there.st_dev == ours.st_dev && fstat(w->fd, &ours) == 0 && rotation_due(w, &ours, coming)) shift_old_files(w);
    (void)open_file(w);
    if (lock >= 0) close(lock); /* which releases the lock */
}

/* Writes a batch of whole lines at once, so they don't mix with another process's. */
static void write_out(Writer *w, const char *bytes, int64_t length) {
    if (w->path) {
        rotate_if_due(w, length);
        if (w->fd < 0) {
            failed(w, "open");
            return;
        }
    }
    int64_t done = 0;
    while (done < length) {
        ssize_t n = write(w->fd, bytes + done, (size_t)(length - done));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno == EAGAIN) {
            struct pollfd p = {.fd = w->fd, .events = POLLOUT};
            (void)poll(&p, 1, 1000);
            continue;
        }
        if (n <= 0) {
            failed(w, "write to");
            return;
        }
        done += n;
    }
    w->failing = false;
}

static void say_what_was_dropped(Writer *w, bool however_soon) {
    if (atomic_load(&w->dropped) == 0) return;
    uint64_t now = now_ms();
    if (!however_soon && now - w->last_said < 1000) return;
    w->last_said = now;
    char what[64];
    snprintf(what, sizeof what, "%llu", (unsigned long long)atomic_exchange(&w->dropped, 0));
    say("log: lost %s lines, because %s isn't keeping up.\n", what, writer_name(w));
}

/* The writer's own thread. */

static void take_wakes(Writer *w) {
    char bytes[64];
    while (read(w->wake[0], bytes, sizeof bytes) == sizeof bytes) {
    }
}

/* Lets more lines arrive, unless someone's waiting for what's there. */
static void gather(Writer *w, struct pollfd *p, uint64_t head) {
    if (hold_ms > 0 && atomic_load(&w->wanted) <= head) (void)poll(p, 1, hold_ms);
    take_wakes(w);
}

static void *writer_thread(void *arg) {
    Writer *w = arg;
    struct pollfd p = {.fd = w->wake[0], .events = POLLIN};
    gather(w, &p, 0); /* it starts because there's a line */
    for (;;) {
        uint64_t head = atomic_load(&w->head), tail = atomic_load(&w->tail);
        if (head == tail) {
            say_what_was_dropped(w, false);
            atomic_store(&w->asleep, true);
            if (atomic_load(&w->tail) == head) (void)poll(&p, 1, -1);
            atomic_store(&w->asleep, false);
            take_wakes(w);
            gather(w, &p, head);
            continue;
        }
        /* Out of the ring, so that a batch is in one piece even where the ring wraps. A line never crosses into the next batch, since the ring holds whole ones. */
        uint64_t length = tail - head, at = head % RING_BYTES, first = RING_BYTES - at;
        if (first > length) first = length;
        memcpy(w->scratch, w->ring + at, first);
        memcpy(w->scratch + first, w->ring, length - first);
        write_out(w, w->scratch, (int64_t)length);
        atomic_store(&w->head, tail);
        say_what_was_dropped(w, false);
    }
    return NULL;
}

/* The end of the program, however it comes. */

static void write_everything_out(int wait_ms);

static void on_signal(int sig) {
    const int saved = errno;
    write_everything_out(LAST_WAIT_MS);
    struct sigaction ordinary = {.sa_handler = SIG_DFL};
    sigemptyset(&ordinary.sa_mask);
    sigaction(sig, &ordinary, NULL);
    errno = saved;
    raise(sig); /* it's blocked until this handler returns, and then it's what ends the program, as it would have */
}

/* Only once there's a thread is there anything to lose, and only what nobody else has spoken for. Anything that takes these signals later is welcome to them: see rt/tasks/stop_signals.odin. */
static void watch_for_signals(void) {
    static bool done;
    if (done) return;
    done = true;
    sl_flushing_signal_handler = on_signal;
    struct sigaction action = {.sa_handler = on_signal}, current;
    sigemptyset(&action.sa_mask);
    for (int sig = SIGINT, i = 0; i < 2; i++, sig = SIGTERM) {
        if (sl_signal_passer && sl_signal_passer(sig, on_signal, false)) continue; /* `import std/term` has the terminal, and it's passed on from there */
        if (sigaction(sig, NULL, &current) == 0 && current.sa_handler == SIG_DFL) sigaction(sig, &action, NULL);
    }
}

static bool start_writer(Writer *w) {
    if (pipe(w->wake) != 0) return false;
    for (int i = 0; i < 2; i++) {
        fcntl(w->wake[i], F_SETFD, FD_CLOEXEC);
        fcntl(w->wake[i], F_SETFL, O_NONBLOCK);
    }
    if (!w->scratch) w->scratch = malloc(RING_BYTES);
    if (!w->scratch) return false;
    /* Signals belong to the thread running the program, and a write to a closed pipe should come back as an error here. */
    sigset_t all, previous;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &previous);
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attributes, 128 * 1024);
    pthread_t thread;
    const int problem = pthread_create(&thread, &attributes, writer_thread, w);
    pthread_attr_destroy(&attributes);
    pthread_sigmask(SIG_SETMASK, &previous, NULL);
    if (problem != 0) {
        close(w->wake[0]);
        close(w->wake[1]);
        errno = problem;
        return false;
    }
    w->started = true;
    watch_for_signals();
    return true;
}

static void wake_writer(Writer *w) {
    const char one = 1;
    (void)!write(w->wake[1], &one, 1);
}

/* Into the ring, or lost and counted. It never waits. A line that can't fit whole isn't cut into a partial one. */
static void put(Writer *w, const SlString *line) {
    hear_about_the_end();
    if (!w->ring) {
        w->ring = malloc(RING_BYTES);
        if (!w->ring) {
            atomic_fetch_add(&w->dropped, 1);
            return;
        }
    }
    if (!w->started && !start_writer(w)) {
        failed(w, "start a thread for");
        atomic_fetch_add(&w->dropped, 1);
        return;
    }
    const uint64_t tail = atomic_load(&w->tail), head = atomic_load(&w->head), length = (uint64_t)line->len;
    if (length > RING_BYTES - (tail - head)) {
        atomic_fetch_add(&w->dropped, 1);
        return;
    }
    const uint64_t at = tail % RING_BYTES;
    uint64_t first = RING_BYTES - at;
    if (first > length) first = length;
    memcpy(w->ring + at, line->bytes, first);
    memcpy(w->ring, line->bytes + first, length - first);
    atomic_store(&w->tail, tail + length);
    if (atomic_load(&w->asleep)) wake_writer(w);
}

/* Waits for a writer to get through what's there now. Safe in a signal handler: it's a clock, a nap and a write. */
static bool wait_for_writer(Writer *w, uint64_t deadline) {
    const uint64_t tail = atomic_load(&w->tail);
    if (!w->started || atomic_load(&w->head) >= tail) return true;
    atomic_store(&w->wanted, tail);
    wake_writer(w);
    while (atomic_load(&w->head) < tail) {
        if (now_ms() >= deadline) return false;
        const struct timespec nap = {0, 100000};
        nanosleep(&nap, NULL);
    }
    return true;
}

static void write_everything_out(int wait_ms) {
    const uint64_t deadline = now_ms() + (uint64_t)wait_ms;
    for (int i = 0; i < writer_count; i++) (void)wait_for_writer(writers[i], deadline);
}

/* The new process has no threads, and starts its own if it needs them. What was buffered is the old process's to write, so it isn't written twice. */
static void after_fork(void) {
    for (int i = 0; i < writer_count; i++) {
        Writer *w = writers[i];
        if (w->started) {
            close(w->wake[0]);
            close(w->wake[1]);
        }
        w->started = false;
        atomic_store(&w->asleep, false);
        atomic_store(&w->head, atomic_load(&w->tail));
    }
}

static bool ended;

static void the_end(void) {
    if (ended) return;
    ended = true;
    /* What a program's own sinks have buffered is theirs to write. They're Sloppy, so not from a signal handler, and not from another core if they can't go there. */
    if (held_flush && (!sl_worker_thread || config_crosses)) ((SlUnit(*)(SlClosure *))held_flush->fn)(held_flush);
    const uint64_t deadline = now_ms() + LAST_WAIT_MS;
    for (int i = 0; i < writer_count; i++) {
        Writer *w = writers[i];
        if (!wait_for_writer(w, deadline)) {
            char what[64];
            snprintf(what, sizeof what, "%llu", (unsigned long long)(atomic_load(&w->tail) - atomic_load(&w->head)));
            say("log: gave up on the last %s bytes, because %s wouldn't take them.\n", what, writer_name(w));
        }
        say_what_was_dropped(w, true);
    }
}

static void release_what_is_held(void) {
    the_end();
    sl_log_install(NULL, NULL);
}

static void (*quick_exit_before)(void);

static void the_quick_end(void) {
    the_end();
    if (quick_exit_before) quick_exit_before();
}

/* Called, with the lock, by whatever first leaves the end something to do: a line for a writer, or what `setup` made, whose own sinks may hold some. */
static void hear_about_the_end(void) {
    static bool heard;
    if (heard) return;
    heard = true;
    sl_at_end(release_what_is_held);
    atexit(the_end);
    /* In one step, as `import std/term` can put its own there on another thread. */
    quick_exit_before = __atomic_exchange_n(&sl_before_quick_exit, the_quick_end, __ATOMIC_ACQ_REL);
    pthread_atfork(NULL, NULL, after_fork);
    const char *hold = getenv("SLOPPY_LOG_HOLD_MS");
    if (hold) hold_ms = atoi(hold);
}

/* Stdout. */

bool sl_log_colors(void) { return sl_colors_for(STDOUT_FILENO); }

static bool can_write(int fd) {
#ifdef __APPLE__
    /* As in rt/tasks/schedule.odin: poll on macOS isn't reliable about terminals. */
    fd_set writable;
    FD_ZERO(&writable);
    FD_SET(fd, &writable);
    struct timeval now = {0, 0};
    return select(fd + 1, NULL, &writable, NULL, &now) == 1;
#endif
    struct pollfd p = {.fd = fd, .events = POLLOUT};
    return poll(&p, 1, 0) == 1 && p.revents == POLLOUT;
}

static bool stdout_is_a_file(void) {
    static int answer = -1;
    if (answer < 0) {
        struct stat s;
        answer = fstat(STDOUT_FILENO, &s) == 0 && S_ISREG(s.st_mode);
    }
    return answer == 1;
}

#ifdef __linux__
/* A write that fails where it would have waited, which says in one system call what asking first and then writing says in two. A pipe takes it and a terminal
   doesn't, and what doesn't is asked first from then on. 1 if it's written, 0 if it would have waited, -1 if this can't be asked that way or it failed. */
static int write_unless_waiting(const SlString *line) {
    static atomic_bool unsupported;
    if (atomic_load_explicit(&unsupported, memory_order_relaxed)) return -1;
    struct iovec piece = {.iov_base = (void *)line->bytes, .iov_len = (size_t)line->len};
    for (;;) {
        /* By number, as not every libc has a name for it: the position is -1 in both halves, for wherever the descriptor is, and 8 is RWF_NOWAIT. */
        const ssize_t n = syscall(SYS_pwritev2, STDOUT_FILENO, &piece, 1, -1L, -1L, 8);
        if (n == (ssize_t)line->len) return 1;
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno == EAGAIN) return 0;
        /* Part of a line can't happen on a pipe, which takes up to PIPE_BUF whole, so whatever this is isn't one. */
        if (n < 0) atomic_store(&unsupported, true);
        return n < 0 ? -1 : 2 + (int)n;
    }
}
#endif

static void stdout_line(const SlString *line) {
    Writer *w = &standard_out;
    /* A pipe or terminal that says it can be written to takes up to PIPE_BUF without blocking, and a file might not be quick about it at all. */
    if (line->len > PIPE_BUF || stdout_is_a_file() || atomic_load(&w->tail) != atomic_load(&w->head)) {
        fflush(stdout);
        put(w, line);
        return;
    }
    fflush(stdout); /* what was printed before this stays before it */
    int64_t done = 0;
#ifdef __linux__
    const int wrote = write_unless_waiting(line);
    if (wrote == 1) {
        w->failing = false;
        return;
    }
    if (wrote == 0) {
        put(w, line);
        return;
    }
    if (wrote >= 2) done = wrote - 2; /* the rest of it follows, as it would have */
#endif
    if (done == 0 && !can_write(STDOUT_FILENO)) {
        put(w, line);
        return;
    }
    while (done < line->len) {
        ssize_t n = write(STDOUT_FILENO, line->bytes + done, (size_t)(line->len - done));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            failed(w, "write to");
            return;
        }
        done += n;
    }
    w->failing = false;
}

void sl_log_stdout(const SlString *line) {
    const bool locked = log_lock_take();
    stdout_line(line);
    log_lock_give(locked);
}

void sl_log_stdout_flush(void) { fflush(stdout); }

/* At the end, `the_end` is about to wait for all of them once, so a sink told to flush then doesn't wait at all, adding nothing to that. */
bool sl_log_ending(void) { return ended; }

static int64_t file_open(const SlString *path, int64_t rotate, int64_t size, int64_t keep);

int64_t sl_log_file(const SlString *path, int64_t rotate, int64_t size, int64_t keep) {
    const bool locked = log_lock_take();
    const int64_t file = file_open(path, rotate, size, keep);
    log_lock_give(locked);
    return file;
}

static int64_t file_open(const SlString *path, int64_t rotate, int64_t size, int64_t keep) {
    for (int i = 1; i < writer_count; i++) {
        Writer *w = writers[i];
        if (strlen(w->path) == (size_t)path->len && memcmp(w->path, path->bytes, (size_t)path->len) == 0) {
            w->rotate = (int)rotate;
            w->size = size;
            w->keep = keep;
            return i;
        }
    }
    Writer *w = calloc(1, sizeof *w);
    if (!w || writer_count == MAX_WRITERS || sl_has_nul(path)) {
        free(w);
        say("log: can't write to `%s`: %s, so nothing will go there.\n", sl_has_nul(path) ? "a path with a NUL in it" : path->bytes, "there are too many files, or the path can't be one");
        return -1;
    }
    w->path = malloc((size_t)path->len + 1);
    if (!w->path) abort();
    memcpy(w->path, path->bytes, (size_t)path->len);
    w->path[path->len] = 0;
    w->fd = -1;
    w->rotate = (int)rotate;
    w->size = size;
    w->keep = keep;
    writers[writer_count] = w;
    return writer_count++;
}

void sl_log_file_write(int64_t file, const SlString *line) {
    if (file <= 0) return;
    const bool locked = log_lock_take();
    put(writers[file], line);
    log_lock_give(locked);
}

/* Waits up to 2 s for what's been given to a writer (0 is stdout's) to be written. It can wait as long as whatever it writes to takes, so it's `blocking`. */
void sl_log_wait(int64_t file) {
    if (file >= 0 && file < writer_count && !ended) (void)wait_for_writer(writers[file], now_ms() + LAST_WAIT_MS);
}
