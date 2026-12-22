/* A test program's `main`, for a program whose tests are a table rather than C written for each: the compiler gives `sl_test_rows`, each test's body as an
 * ordinary function, and `sl_tests_begin` and `sl_tests_end`, which do what a program's `main` does before and after its own body. What stock's generated
 * `main` chose by writing different C (`--machine`, `--repeat`, a timeout) it chooses here by the arguments it's given and what each row says. It prints
 * what that generated `main` prints, line for line: see emit_test_main in codegen.odin.
 *
 * It's compiled with the runtime's headers and snapshot.c, and needs tasks: every test program has them, as a failed `assert` or a panic then ends only
 * the test it's in. But for one that measures, for `--bench` or `--counters`, which has them only where what it measures needs them: for that the kit
 * compiles it again with SL_TESTS_ALONE, as tests-alone.o, which leaves out the fixtures and what ends a test's tasks. There a test fails only by
 * `sl_test_failed`, which an `assert` in its body sets before it returns.
 *
 * As WebAssembly, for a program the page compiled from its IR (`sloppy emit-ll --tests`), there's no other process, socket or shared memory: what runs the
 * module is the broker, as for the C the page compiles (RUN_FIXTURE_RUNTIME and TIMED_TEST_WASI in codegen.odin), and the table's words are 8 bytes, as
 * the IR writes them, where an address is 4. `--repeat`, `--machine` and coverage aren't there. */
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#ifndef __wasi__
#include <signal.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#endif
#include "sloppy.h"
#include "tasks.h"
#include "snapshot.c"

/* A function the compiler gives that returns an object, called from here: as WebAssembly from IR, it returns a word as all its functions do. */
#ifdef __wasi__
#define SL_TEST_OBJECT(f) ((void *)(uintptr_t)((uint64_t(*)(void))(f))())
#else
#define SL_TEST_OBJECT(f) ((f)())
#endif

/* One test, as the compiler lays it out: eight-byte words, in this order. */
typedef struct {
    SL_WORD_POINTER(int64_t (*run)(void), run_word); /* its body, which fails by panicking: an `assert` panics quietly, having said why */
    SL_WORD_POINTER(const char *name, name_word);
    SL_WORD_POINTER(const char *file, file_word);     /* the base name of the file it's in, for `--file` */
    SL_WORD_POINTER(const char *tags, tags_word);     /* a scenario's tags, each with a space before and after, or "" */
    SL_WORD_POINTER(const char *source, source_word); /* that file's absolute path, which its snapshots are kept beside */
    SL_WORD_POINTER(const char *path, path_word);     /* that file as a message names it, for `--machine` */
    int64_t line;
    int64_t timeout_ms;   /* 0 for none */
    SL_WORD_POINTER(const char *timeout, timeout_word); /* as it's written, for the message when it's over */
    SL_WORD_POINTER(const char *skipped, skipped_word); /* why a scenario tagged `@skip` isn't run, or NULL */
    int64_t flags;
    int64_t unused;
} SlTestRow;

/* What a row's flags say. */
enum { SL_TEST_SKIPS = 1 /* the program can skip a test, so its totals say how many it did */ };
enum { SL_TEST_FEATURE = 2 /* a scenario of a `.feature` file, which says the line it failed at */ };
enum { SL_TEST_SIM = 4 /* a `sim test`, which runs once for each seed: see sl_sim_test */ };
enum { SL_TEST_BENCHES = 8 /* it calls `bench`, which is what `sloppy test --bench` runs */ };
/* And the program's, beside SL_TEST_SKIPS. */
enum { SL_TESTS_BENCH = 2 /* the program is `sloppy test --bench`'s: it runs only the tests that benchmark, and links runtime/counters.c */ };
enum { SL_TESTS_COUNTERS = 4 /* `sloppy test --counters`'s: what the CPU's counters saw while each test ran is said after it, by runtime/counters.c */ };

/* runtime/counters.c's, which only a program that measures links. */
extern FILE *sl_counters_out __attribute__((weak));
extern bool sl_counters_machine __attribute__((weak));
extern const char *sl_counters_test __attribute__((weak));
void sl_counters_test_begin(void) __attribute__((weak));
void sl_counters_test_end(void) __attribute__((weak));
void sl_counters_test_say(void) __attribute__((weak));

extern const SlTestRow sl_test_rows[];
extern const int64_t sl_test_count;
extern const int64_t sl_test_flags; /* SL_TEST_SKIPS */
void sl_tests_begin(void);
void sl_tests_end(void);

char *sl_skip_reason; /* set by `skip`, and by a scenario tagged `@skip` */
bool sl_test_failed;  /* set by an `assert` directly in a test's `for`, which goes on to the next item: the test fails at its end; and without tasks by any in its body */

/* `skip "why"` in a test: said instead of how it went. */
void sl_test_skip(SlString *why) {
    free(sl_skip_reason);
    sl_skip_reason = strndup(why->bytes, (size_t)why->len);
}

/* The line of a scenario its test is at, set before each: see sl_step_said. */
static char *sl_step_at;
void sl_test_step(SlString *at) {
    free(sl_step_at);
    sl_step_at = strndup(at->bytes, (size_t)at->len);
}

/* A skip ends a test as a failure does, and isn't one. */
static bool sl_step_said(bool passed, bool skips) {
    if (!passed && sl_step_at && !(skips && sl_skip_reason)) fprintf(stderr, "%s\n", sl_step_at);
    free(sl_step_at);
    sl_step_at = NULL;
    return passed;
}

static bool sl_machine;
#ifdef SL_ASAN
int __lsan_do_recoverable_leak_check(void);
#endif
static int sl_repeats = 1;

/* --- --machine, as MACHINE_TESTS ------------------------------------------------------------------------------------------------------------- */

static FILE *sl_machine_out;
static FILE *sl_machine_capture;
static const char *sl_machine_name;
static struct timespec sl_machine_began;
static bool sl_machine_says_start;
static bool sl_machine_flaky;

static void sl_machine_text(const char *text, size_t length) {
    for (size_t i = 0; i < length; i++) {
        switch (text[i]) {
        case '\t': fputs("\\t", sl_machine_out); break;
        case '\n': fputs("\\n", sl_machine_out); break;
        case '\r': fputs("\\r", sl_machine_out); break;
        case '\\': fputs("\\\\", sl_machine_out); break;
        default: fputc(text[i], sl_machine_out);
        }
    }
}

static void sl_machine_end(bool passed) {
    if (!sl_machine_name) return;
    fflush(stdout);
    fflush(stderr);
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    const long long ms = (long long)(now.tv_sec - sl_machine_began.tv_sec) * 1000 + (now.tv_nsec - sl_machine_began.tv_nsec) / 1000000;
    fprintf(sl_machine_out, "test\t%s\t", !passed ? (sl_machine_flaky ? "flaky" : "fail") : sl_skip_reason ? "skip" : "pass");
    sl_machine_flaky = false;
    sl_machine_text(sl_machine_name, strlen(sl_machine_name));
    fprintf(sl_machine_out, "\t%lld\t", ms);
    if (!passed) {
        static char said[1 << 16];
        const ssize_t got = pread(fileno(sl_machine_capture), said, sizeof said, 0);
        size_t length = got > 0 ? (size_t)got : 0;
        while (length > 0 && (said[length - 1] == '\n' || said[length - 1] == ' ')) length--;
        sl_machine_text(said, length);
    } else if (sl_skip_reason) {
        sl_machine_text(sl_skip_reason, strlen(sl_skip_reason));
        free(sl_skip_reason);
        sl_skip_reason = NULL;
    }
    fputc('\n', sl_machine_out);
    fflush(sl_machine_out);
    sl_machine_name = NULL;
}

static void sl_machine_on_exit(void) { sl_machine_end(false); }

static void sl_machine_start(void) {
#ifdef __wasi__
    /* No file of its own to keep what a test prints in: `--machine` isn't taken there, so this is never called. */
    return;
#endif
    fflush(stdout);
    sl_machine_out = fdopen(dup(1), "w");
    sl_machine_capture = tmpfile();
    sl_machine_says_start = getenv("SLOPPY_TEST_STARTS") != NULL;
    if (!sl_machine_out || !sl_machine_capture) { fprintf(stderr, "sloppy test: can't keep what tests print\n"); exit(1); }
    setvbuf(stdout, NULL, _IONBF, 0);
    dup2(fileno(sl_machine_capture), 1);
    dup2(fileno(sl_machine_capture), 2);
    atexit(sl_machine_on_exit);
}

static void sl_machine_begin(const char *name, const char *file, int line) {
    fflush(stdout);
    fflush(stderr);
    if (sl_machine_says_start) {
        fputs("start\t", sl_machine_out);
        sl_machine_text(name, strlen(name));
        fputc('\t', sl_machine_out);
        sl_machine_text(file, strlen(file));
        fprintf(sl_machine_out, "\t%d\n", line);
        fflush(sl_machine_out);
    }
    if (ftruncate(fileno(sl_machine_capture), 0) != 0) {}
    lseek(fileno(sl_machine_capture), 0, SEEK_SET);
    sl_machine_name = name;
    clock_gettime(CLOCK_MONOTONIC, &sl_machine_began);
}

/* --- Skips, as SKIP_CHECK -------------------------------------------------------------------------------------------------------------------- */

static bool sl_tag_skipped(const char *why) {
    free(sl_skip_reason);
    sl_skip_reason = strdup(why);
    return true;
}

static bool sl_skip_checked(bool passed) {
    if (!sl_skip_reason) return passed;
    if (!getenv("SLOPPY_TEST_NO_SKIPS")) return true;
    fprintf(stderr, "skipped, which --no-skips makes a failure: %s\n", sl_skip_reason);
    free(sl_skip_reason);
    sl_skip_reason = NULL;
    return false;
}

/* --- Choosing, as TEST_CHOSEN ---------------------------------------------------------------------------------------------------------------- */

static bool sl_test_tagged(const char *tags, const char *name) {
    size_t length = strlen(name);
    for (const char *at = strstr(tags, name); at; at = strstr(at + 1, name)) {
        if (at > tags && at[-1] == ' ' && at[length] == ' ') return true;
    }
    return false;
}

static bool sl_test_chosen(int argc, char **argv, const char *name, const char *file, const char *tags) {
    bool files = false, in_one = false, tagged = false, has_tag = false;
    for (int i = 1; i + 1 < argc; i += 2) {
        if (strcmp(argv[i], "--only") == 0 && !strstr(name, argv[i + 1])) return false;
        if (strcmp(argv[i], "--file") == 0) {
            files = true;
            if (strcmp(argv[i + 1], file) == 0) in_one = true;
        }
        if (strcmp(argv[i], "--except-tag") == 0 && sl_test_tagged(tags, argv[i + 1])) return false;
        if (strcmp(argv[i], "--tag") == 0) {
            tagged = true;
            if (sl_test_tagged(tags, argv[i + 1])) has_tag = true;
        }
    }
    return (!files || in_one) && (!tagged || has_tag);
}

/* --- What each test entered, as TEST_COVER and SINCE_HOSTED ------------------------------------------------------------------------------------ */

/* Whether this program records what each test entered, for a watcher's choice of tests or for `--since`: each function it lowered calls
 * sl_cover_enter with its byte as it starts. See backend_lab_cover.odin. */
extern const int64_t sl_test_cover_on;
#define SL_COVER_SLOTS 65536

void sl_cover_enter(int64_t slot) {
    sl_cover[slot] = 1;
}
static char *sl_cover_leaving;
static char *sl_cover_rerun; /* the project's root, then a pattern to a line */

static bool sl_cover_matches(const char *path, const char *pattern) {
  if (!*pattern) return !*path;
  const char *pattern_end = strchr(pattern, '/');
  size_t pattern_len = pattern_end ? (size_t)(pattern_end - pattern) : strlen(pattern);
  const char *pattern_rest = pattern_end ? pattern_end + 1 : pattern + pattern_len;
  if (pattern_len == 2 && pattern[0] == '*' && pattern[1] == '*') {
    for (const char *at = path;;) {
      if (sl_cover_matches(at, pattern_rest)) return true;
      if (!*at) return false;
      const char *next = strchr(at, '/');
      at = next ? next + 1 : at + strlen(at);
    }
  }
  if (!*path) return false;
  const char *path_end = strchr(path, '/');
  size_t path_len = path_end ? (size_t)(path_end - path) : strlen(path);
  char name[256], part[256];
  if (path_len >= sizeof name || pattern_len >= sizeof part) return false;
  memcpy(name, path, path_len);
  name[path_len] = 0;
  memcpy(part, pattern, pattern_len);
  part[pattern_len] = 0;
  return fnmatch(part, name, 0) == 0 && sl_cover_matches(path_end ? path_end + 1 : path + path_len, pattern_rest);
}

static bool sl_cover_under(const char *path, const char *dir) {
  size_t n = dir ? strlen(dir) : 0;
  while (n > 1 && dir[n - 1] == '/') n--;
  return n > 0 && strncmp(path, dir, n) == 0 && (path[n] == '/' || path[n] == 0);
}

static void sl_cover_reads(const char *path, int64_t len) {
  char whole[4096];
  size_t n = 0;
  if (!path || len <= 0 || len >= 2048) goto counts;
  if (path[0] != '/') {
    if (!getcwd(whole, 2000)) goto counts;
    n = strlen(whole);
    whole[n++] = '/';
  }
  memcpy(whole + n, path, (size_t)len);
  whole[n + (size_t)len] = 0;
  /* Without its "." and "..", as it's written, which is all a pattern can be matched against. */
  {
    char *out = whole, *in = whole;
    while (*in) {
      while (*in == '/') in++;
      char *part = in;
      while (*in && *in != '/') in++;
      size_t part_len = (size_t)(in - part);
      if (part_len == 0 || (part_len == 1 && part[0] == '.')) continue;
      if (part_len == 2 && part[0] == '.' && part[1] == '.') {
        while (out > whole && *--out != '/') {}
        continue;
      }
      *out++ = '/';
      memmove(out, part, part_len);
      out += part_len;
    }
    if (out == whole) *out++ = '/';
    *out = 0;
  }
  if (sl_cover_under(whole, getenv("TMPDIR")) || sl_cover_under(whole, "/tmp") || sl_cover_under(whole, "/dev")) return;
  if (sl_cover_rerun) {
    const char *root_end = strchr(sl_cover_rerun, '\n');
    size_t root_len = root_end ? (size_t)(root_end - sl_cover_rerun) : strlen(sl_cover_rerun);
    if (root_end && strncmp(whole, sl_cover_rerun, root_len) == 0 && whole[root_len] == '/') {
      const char *inside = whole + root_len + 1;
      for (const char *pattern = root_end + 1; *pattern;) {
        const char *end = strchr(pattern, '\n');
        size_t pattern_len = end ? (size_t)(end - pattern) : strlen(pattern);
        char one[1024];
        if (pattern_len < sizeof one) {
          memcpy(one, pattern, pattern_len);
          one[pattern_len] = 0;
          if (strpbrk(one, "*?[") ? sl_cover_matches(inside, one) : sl_cover_under(inside, one)) return;
        }
        pattern += pattern_len + (end ? 1 : 0);
      }
    }
  }
counts:
  sl_cover[0] = 1;
}

static void sl_cover_start(void) {
  static unsigned char unshared[SL_COVER_SLOTS];
#ifdef __wasi__
  sl_cover = unshared; /* no child to share it with */
#else
  sl_cover = mmap(NULL, SL_COVER_SLOTS, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  if (sl_cover == MAP_FAILED) sl_cover = unshared;
#endif
  const char *rerun = getenv("SLOPPY_TEST_RERUN_ON");
  if (rerun) sl_cover_rerun = strdup(rerun);
  sl_test_reads = sl_cover_reads;
}

static void sl_cover_leave(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return;
  fseek(f, 0, SEEK_END);
  long size = ftell(f);
  rewind(f);
  char *text = size >= 0 ? malloc((size_t)size + 1) : NULL;
  if (text && fread(text, 1, (size_t)size, f) == (size_t)size) {
    text[size] = 0;
    sl_cover_leaving = text;
  }
  fclose(f);
}

static bool sl_cover_left(const char *name) {
  if (!sl_cover_leaving) return false;
  size_t n = strlen(name);
  for (const char *at = sl_cover_leaving; (at = strstr(at, name)); at++) {
    if (at > sl_cover_leaving && at[-1] == '\n' && at[n] == '\n') return true;
  }
  return false;
}

/* One line, written at once, as every copy of the program under --jobs adds its own to the same file. */
static void sl_cover_dump(const char *kind, const char *name, bool passed) {
  const char *to = getenv("SLOPPY_TEST_COVER");
  if (to && !strchr(name, '\n')) {
    size_t entered = 0;
    for (int i = 1; i < SL_COVER_SLOTS; i++) entered += sl_cover[i];
    size_t room = strlen(name) + 32 + 6 * entered, n = 0;
    char *line = malloc(room);
    if (line) {
      n = (size_t)snprintf(line, room, "%s\t%s\t", kind, passed && !sl_cover[0] ? "pass" : "run");
      for (int i = 1; i < SL_COVER_SLOTS; i++) if (sl_cover[i]) n += (size_t)snprintf(line + n, room - n, "%d ", i);
      n += (size_t)snprintf(line + n, room - n, "\t%s\n", name);
      int fd = open(to, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
      if (fd >= 0) {
        for (size_t done = 0; done < n;) {
          ssize_t wrote = write(fd, line + done, n - done);
          if (wrote <= 0) break;
          done += (size_t)wrote;
        }
        close(fd);
      }
      free(line);
    }
  }
  memset(sl_cover, 0, SL_COVER_SLOTS);
}

/* In a build for `--since` with a fixture for the whole run, each byte's function, by its name and number, and a row with no name after them;
 * and for each fixture's host, as sl_test_hosts has them, its function's name. */
typedef struct {
    int64_t slot;
    const char *name;
    unsigned long long hash;
} SlSinceName;
extern const SlSinceName sl_since_names[];
extern const char *const sl_test_host_names[];
/* Under a watcher, for each host, a number for all its function is made of, which its broker keeps the fixture by: see `fixture_hashes`. */
extern const char *const sl_test_host_hashes[];

#ifndef SL_TESTS_ALONE
static void sl_cover_hosted(const char *key, const char *host) {
  const char *to = getenv("SLOPPY_SINCE_HOSTS");
  if (!to || !sl_since_names[0].name || strchr(key, '\n') || strchr(key, '\t')) return;
  unsigned long long host_hash = 0;
  size_t room = strlen(key) + strlen(host) + 40, n = 0;
  for (size_t i = 0; sl_since_names[i].name; i++) {
    if (strcmp(sl_since_names[i].name, host) == 0) host_hash = sl_since_names[i].hash;
    if (sl_cover[sl_since_names[i].slot]) room += strlen(sl_since_names[i].name) + 18;
  }
  char *line = malloc(room);
  if (!line) return;
  n = (size_t)snprintf(line, room, "host\t%s\t%s:%llx\t", key, host, host_hash);
  for (size_t i = 0; sl_since_names[i].name; i++) {
    if (sl_cover[sl_since_names[i].slot]) n += (size_t)snprintf(line + n, room - n, "%s:%llx ", sl_since_names[i].name, sl_since_names[i].hash);
  }
  n += (size_t)snprintf(line + n, room - n, "\n");
  int fd = open(to, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
  if (fd >= 0) {
    for (size_t done = 0; done < n;) {
      ssize_t wrote = write(fd, line + done, n - done);
      if (wrote <= 0) break;
      done += (size_t)wrote;
    }
    close(fd);
  }
  free(line);
}
#endif

#ifndef SL_TESTS_ALONE
/* --- Fixtures, as FIXTURE_RUNTIME -------------------------------------------------------------------------------------------------------------- */

/* What a fixture is when it's running: a task of its own, parked at `provide` until the test that made it is over. */
typedef struct SlFixture {
    struct SlFixture *previous; /* the one that was ready before it, so they end the other way around */
    SlChan *ready, *finish;
    SlScope *scope;
    const char *name;
    void *value; /* what it provides, a Result's box, which it holds while it has it */
    SlString *panic;
    char *skip;
    bool started, said_ready, has_value;
    bool tasks_panicked; /* one of the tasks of the scope it provides from panicked, while the test had it or as that scope ended */
    bool failed; /* and so the test has, or that scope didn't end in time */
} SlFixture;

/* One fixture for a test, as the compiler lays it out, `sl_fx_N`: its body, which gives a Result's box, its name, and what it is while it runs. */
typedef struct SlFixtureRun SlFixtureRun;
typedef struct {
    SL_WORD_POINTER(void *(*setup)(void), setup_word);
    SL_WORD_POINTER(const char *name, name_word);
    SL_WORD_POINTER(SlFixtureRun *run, run_word);
} SlLabFixture;

struct SlFixtureRun {
    SlClosure task; /* first, as the task is called with it */
    SlFixture f;
    SlLabFixture *desc;
    SlTask *running; /* the task its body runs in, which is where `provide` and `skip` are said */
    SlFixtureRun *next; /* in sl_fixture_runs */
};
static SlFixtureRun *sl_fixture_runs;

/* The fixture whose body this is. */
static SlFixtureRun *sl_fixture_here(void) {
    SlTask *here = sl_current_task();
    for (SlFixtureRun *run = sl_fixture_runs; run; run = run->next) if (run->f.started && run->running == here) return run;
    return NULL;
}

static SlFixture *sl_fixtures_ready;

static void sl_fixture_drop_channel(SlObj *o) {
    char left;
    while (sl_chan_pop((SlChan *)o, &left)) {}
}

static void sl_fixture_start(SlFixture *f, const char *name, SlClosure *task) {
    f->started = true;
    f->name = name;
    f->ready = sl_chan_new(1, 1, sl_fixture_drop_channel);
    f->finish = sl_chan_new(1, 1, sl_fixture_drop_channel);
    f->scope = sl_scope_new();
    sl_scope_spawn(f->scope, task);
}

static void sl_fixture_ready(SlFixture *f, bool has_value) {
    f->said_ready = true;
    f->has_value = has_value;
    f->previous = sl_fixtures_ready;
    sl_fixtures_ready = f;
    sl_chan_close(f->ready);
}

/* Parks until the test that made it is over, and being cancelled comes out of this too. */
static void sl_fixture_provide(SlFixture *f) {
    char nothing;
    sl_fixture_ready(f, true);
    sl_chan_recv(f->finish, &nothing);
}

/* provide as the last statement of a scope: the same, but a panic among that scope's tasks doesn't end it while the test is still using what it gave. That panic
 * comes out at the scope's end, and fails the test. */
static void sl_fixture_hold(SlFixture *f) {
    char nothing;
    sl_fixture_ready(f, true);
    SlDefer held = sl_defer_begin();
    sl_chan_recv(f->finish, &nothing);
    sl_defer_end(held);
    if (sl_task_interrupted()) f->tasks_panicked = true;
}

/* Once its function has returned: whether what it returned is what it gives, because it ended without saying provide. */
static bool sl_fixture_returned(SlFixture *f) {
    if (sl_unwinding == SL_UNWIND_PANIC) {
        SlString *why = sl_take_panic();
        if (f->said_ready && f->tasks_panicked) {
            fprintf(stderr, "a task of the fixture %s panicked, so the test failed: %.*s\n", f->name, (int)why->len, why->bytes);
            f->failed = true;
            sl_release(why);
        } else if (f->said_ready) {
            fprintf(stderr, "the fixture %s panicked while ending, which doesn't change how the test went: %.*s\n", f->name, (int)why->len, why->bytes);
            sl_release(why);
        } else {
            f->panic = why;
            sl_fixture_ready(f, false);
        }
        return false;
    }
    if (sl_unwinding) {
        if (!f->said_ready) sl_fixture_ready(f, false);
        return false;
    }
    return !f->said_ready;
}

static void sl_fixture_wait(SlFixture *f) {
    char nothing;
    sl_chan_recv(f->ready, &nothing);
    if (f->panic) {
        sl_retain(f->panic);
        sl_panic_string_soft(f->name, f->panic);
    }
    if (f->skip) {
        free(sl_skip_reason);
        sl_skip_reason = strdup(f->skip);
    }
}

/* After each test, whichever way it went, the last to be ready going first, as it may be using the others. */
static bool sl_fixtures_ended(bool passed) {
    if (!sl_fixtures_ready) return passed;
    SlDefer held = sl_defer_begin();
    while (sl_fixtures_ready) {
        SlFixture *f = sl_fixtures_ready;
        sl_fixtures_ready = f->previous;
        f->scope->owner = sl_current_task();
        sl_chan_close(f->finish);
        sl_scope_end(f->scope, false);
        if (f->has_value) sl_release(f->value);
        sl_release(f->ready);
        sl_release(f->finish);
        sl_release(f->scope);
        if (f->panic) sl_release(f->panic);
        if (f->failed) passed = false;
        free(f->skip);
        *f = (SlFixture){0};
    }
    sl_defer_end(held);
    return passed;
}

#if defined(__wasm__) && defined(SL_CLOSURE_WORDS)
static uint64_t sl_lab_fixture_task(uint64_t self_word) { /* as the scheduler calls a closure there: see SL_CLOSURE_RUN */
    SlClosure *self = (SlClosure *)(uintptr_t)self_word;
#else
static SlUnit sl_lab_fixture_task(SlClosure *self) {
#endif
    SlFixtureRun *run = (SlFixtureRun *)self;
    run->running = sl_current_task();
    void *result = SL_TEST_OBJECT(run->desc->setup);
    if (sl_fixture_returned(&run->f)) {
        run->f.value = result;
        sl_fixture_ready(&run->f, true);
    } else {
        sl_release(result);
    }
    return 0;
}

/* `use(name)`: the first time in a test it starts, and each time it waits until it's ready. It gives what it provides, or what it failed with. */
void *sl_lab_fixture_use(SlLabFixture *d) {
    if (!d->run) {
        d->run = calloc(1, sizeof *d->run);
        d->run->task = (SlClosure){{{1, SL_IMMORTAL}, NULL}, (void *)sl_lab_fixture_task};
        d->run->desc = d;
        d->run->next = sl_fixture_runs;
        sl_fixture_runs = d->run;
    }
    SlFixture *f = &d->run->f;
    if (!f->started) sl_fixture_start(f, d->name, &d->run->task);
    sl_fixture_wait(f);
    if (!f->has_value) {
        /* It panicked, which sl_fixture_wait passed on, or was cancelled, which only ending the test does. */
        if (!sl_unwinding) sl_panic_soft(d->name, "this fixture ended without providing anything");
        return NULL;
    }
    sl_retain(f->value);
    return f->value;
}

/* `provide x`, with x as its Result: held until the test is over. */
int64_t sl_lab_fixture_provide(void *value) {
    SlFixtureRun *run = sl_fixture_here();
    sl_retain(value);
    run->f.value = value;
    sl_fixture_provide(&run->f);
    return 0;
}

/* `provide x` as the last of a scope: held until the test is over, and then the scope's body goes on. */
int64_t sl_lab_fixture_hold(void *value) {
    SlFixtureRun *run = sl_fixture_here();
    sl_retain(value);
    run->f.value = value;
    sl_fixture_hold(&run->f);
    return 0;
}

/* What such a fixture's function returns at its end: nothing, as the runner holds what it provided. For one for the whole run, that's its Ok(). */
void *sl_lab_fixture_held(void) {
    return NULL;
}

/* `skip "why"` in a fixture: what a test that uses it says instead of how it went. */
int64_t sl_lab_fixture_skip(SlString *why) {
    SlFixture *f = &sl_fixture_here()->f;
    free(f->skip);
    f->skip = strndup(why->bytes, (size_t)why->len);
    return 0;
}
#endif /* SL_TESTS_ALONE */

/* What `?` in a test says when it fails: nothing, once a fixture has skipped the test. */
void sl_test_error_write(SlString *text, bool newline) {
    if (sl_skip_reason) {
        sl_release(text);
        return;
    }
    sl_stderr_write(text, newline);
}

#ifndef SL_TESTS_ALONE
/* --- Fixtures for the whole run, as RUN_FIXTURE_RUNTIME ---------------------------------------------------------------------------------------- */

/* One the program can host, as the compiler lays it out in `sl_test_hosts`: its key, its function, which gives a `Result<void, Error>`'s box, and where
 * in that box the `Error` is. */
typedef struct {
    SL_WORD_POINTER(const char *key, key_word);
    SL_WORD_POINTER(void *(*host)(void), host_word);
    int64_t error_at;
} SlTestHost;
extern const SlTestHost sl_test_hosts[];
extern const int64_t sl_test_host_count;

typedef struct SlAsked { struct SlAsked *next; char *key; char *line; } SlAsked;
static SlAsked *sl_asked;
static char *sl_fixture_self;
static bool sl_host_said;
static bool sl_host_skipped;
static bool sl_host_tasks_panicked;
static bool sl_host_failed;

#ifdef __wasi__
/* Whatever runs this module is the broker: it answers sloppy.fixture, having started the host as another instance of the module, hears what a host provides
 * through sloppy.tell, and says through sloppy.over when the run has ended. */
__attribute__((import_module("sloppy"), import_name("fixture"))) int sl_js_fixture(const char *key, char *line, int room);
__attribute__((import_module("sloppy"), import_name("tell"))) void sl_js_tell(const char *text, int length);
__attribute__((import_module("sloppy"), import_name("over"))) int sl_js_over(void);

/* It writes as much of the line as there's room for, and says how long the line is. */
static char *sl_broker_answer(const char *key) {
    int room = 4096;
    char *line = malloc((size_t)room);
    int length = sl_js_fixture(key, line, room - 1);
    if (length >= room) {
        room = length + 1;
        line = realloc(line, (size_t)room);
        length = sl_js_fixture(key, line, room - 1);
    }
    line[length] = 0;
    return line;
}
#else
static void sl_write_all(int fd, const char *text, size_t length) {
    while (length > 0) {
        ssize_t wrote = write(fd, text, length);
        if (wrote < 0 && errno == EINTR) continue;
        if (wrote <= 0) return;
        text += wrote;
        length -= (size_t)wrote;
    }
}

static char *sl_broker_answer(const char *key) {
    const char *where = getenv("SLOPPY_TEST_BROKER");
    if (!where) return strdup("err\tnothing is keeping fixtures for this run, as it's only started by sloppy test\n");
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    strncpy(address.sun_path, where, sizeof address.sun_path - 1);
    if (fd < 0 || connect(fd, (struct sockaddr *)&address, sizeof address) != 0) return strdup("err\tthe fixtures for this run can't be reached\n");
    char *here = getcwd(NULL, 0);
    const char *hash = "";
    for (int64_t i = 0; i < sl_test_host_count; i++) if (strcmp(sl_test_hosts[i].key, key) == 0 && sl_test_host_hashes[i]) hash = sl_test_host_hashes[i];
    size_t size = strlen(key) + strlen(sl_fixture_self) + strlen(here) + strlen(hash) + 16;
    char *ask = malloc(size);
    sl_write_all(fd, ask, (size_t)snprintf(ask, size, "use\t%s\t%s\t%s\t%s\n", key, sl_fixture_self, here, hash));
    free(ask);
    free(here);
    size_t have = 0, room = 4096;
    char *line = malloc(room);
    for (;;) {
        if (have + 1 >= room) line = realloc(line, room *= 2);
        ssize_t got = read(fd, line + have, room - have - 1);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) break;
        have += (size_t)got;
        if (memchr(line, '\n', have)) break;
    }
    close(fd);
    line[have] = 0;
    return line;
}
#endif

/* The answer's text, undoing what the host did so that it would fit on one line. */
static SlString *sl_answer_text(const char *from) {
    size_t length = strcspn(from, "\n");
    char *text = malloc(length + 1);
    size_t out = 0;
    for (size_t i = 0; i < length; i++) {
        if (from[i] == '\\' && i + 1 < length) {
            i++;
            text[out++] = from[i] == 'n' ? '\n' : from[i] == 'r' ? '\r' : from[i] == 't' ? '\t' : from[i];
        } else {
            text[out++] = from[i];
        }
    }
    SlString *made = sl_string_copy(text, (int64_t)out);
    free(text);
    return made;
}

/* `$fixtureUse(key)`, in two: 0 with what it provided as JSON, or 1 with why not, which sl_lab_fixture_said then gives. */
static SlString *sl_fixture_answer;
int64_t sl_lab_fixture_asked(SlString *key) {
    char *name = strndup(key->bytes, (size_t)key->len);
    SlAsked *asked = sl_asked;
    while (asked && strcmp(asked->key, name) != 0) asked = asked->next;
    if (asked) {
        free(name);
    } else {
        asked = malloc(sizeof *asked);
        asked->key = name;
        asked->line = sl_broker_answer(name);
        asked->next = sl_asked;
        sl_asked = asked;
    }
    char *tab = strchr(asked->line, '\t');
    SlString *said = sl_answer_text(tab ? tab + 1 : asked->line);
    sl_fixture_answer = said;
    if (strncmp(asked->line, "ok\t", 3) == 0) return 0;
    if (strncmp(asked->line, "skip\t", 5) == 0) {
        free(sl_skip_reason);
        sl_skip_reason = strndup(said->bytes, (size_t)said->len);
    } else if (strncmp(asked->line, "panic\t", 6) == 0) {
        sl_retain(said);
        sl_panic_string_soft("a fixture for the whole run", said);
    }
    return 1;
}

SlString *sl_lab_fixture_said(void) {
    SlString *said = sl_fixture_answer;
    sl_fixture_answer = NULL;
    return said;
}

/* A word, then the text on one line. */
static void sl_host_say(const char *word, const char *text, size_t length) {
    char *line = malloc(length * 2 + 32);
    size_t out = (size_t)sprintf(line, "%s\t", word);
    for (size_t i = 0; i < length; i++) {
        char c = text[i];
        if (c == '\\' || c == '\n' || c == '\r' || c == '\t') {
            line[out++] = '\\';
            c = c == '\n' ? 'n' : c == '\r' ? 'r' : c == '\t' ? 't' : c;
        }
        line[out++] = c;
    }
    line[out++] = '\n';
#ifdef __wasi__
    sl_js_tell(line, (int)out);
#else
    sl_write_all(3, line, out);
#endif
    free(line);
    sl_host_said = true;
}

/* Until the broker closes its end, while the fixture's other tasks go on. A panic among those tasks ends it early: what it gave can't be used now, so
 * the broker hears at once, and fails the run. */
#ifdef __wasi__
/* Nothing can wait on a descriptor, so it's asked every so often. */
static void sl_host_waiting(void) {
    while (!sl_js_over() && !sl_unwinding) sl_sleep_ms(5);
}
#else
static void sl_host_waiting(void) {
    char drained[64];
    fcntl(0, F_SETFL, fcntl(0, F_GETFL) | O_NONBLOCK);
    sl_fd_register(0);
    for (;;) {
        ssize_t got = read(0, drained, sizeof drained);
        if (got == 0) break;
        if (got > 0) continue;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) break;
        if (sl_fd_wait(0, false, 0) == SL_FD_CANCELLED) break;
    }
    sl_fd_forget(0);
}
#endif

static void sl_host_wait(void) {
    sl_host_waiting();
    if (!sl_task_interrupted()) return;
    sl_host_tasks_panicked = true;
#ifndef __wasi__
    sl_host_say("failed", "", 0); /* as WebAssembly there's no watcher to tell, and the process's end says it */
#endif
}

/* The end of the `scope` a fixture provides from, as stock's C ends it with sl_scope_end_within: once the test is over, or the run for one for the whole
 * run, its tasks have `ns` to end in, and one that's late, or that panicked, fails the test, or the run. `early` is a way out other than its end. */
int64_t sl_lab_fixture_scope_end(SlScope *s, int64_t early, int64_t ns, SlString *name) {
    char fixture[256];
    snprintf(fixture, sizeof fixture, "%.*s", (int)name->len, name->bytes);
    SlFixtureRun *run = sl_fixture_here();
    switch (sl_scope_end_within(s, early != 0, ns, fixture)) {
    case SL_SCOPE_LATE:
        if (run) run->f.failed = true;
        else sl_host_failed = true;
        break;
    case SL_SCOPE_TASK_PANICKED:
        if (run) run->f.tasks_panicked = true;
        else sl_host_tasks_panicked = true;
        break;
    default: break;
    }
    return 0;
}

/* `$fixtureHostGive(json)`: what the host provides, said to the broker, and then held until the run is over. */
int64_t sl_lab_host_give(SlString *json) {
    sl_host_say("ok", json->bytes, (size_t)json->len);
    sl_host_wait();
    return 0;
}

/* `$fixtureHostSkip(why)`. */
int64_t sl_lab_host_skip(SlString *why) {
    sl_host_skipped = true;
    sl_host_say("skip", why->bytes, (size_t)why->len);
    return 0;
}

/* What the host's process does once the fixture's function has returned. What it says about a failure is only heard if it hasn't already said what it provides. */
static int sl_host_finished(SlString *error) {
    if (sl_unwinding == SL_UNWIND_PANIC) {
        SlString *why = sl_take_panic();
        if (!sl_host_said) {
            sl_host_say("panic", why->bytes, (size_t)why->len);
        } else if (sl_host_tasks_panicked) {
            fprintf(stderr, "a task of a fixture for the whole run panicked, so the run failed: %.*s\n", (int)why->len, why->bytes);
            sl_host_failed = true;
        } else {
            fprintf(stderr, "a fixture for the whole run panicked while ending: %.*s\n", (int)why->len, why->bytes);
        }
        sl_release(why);
    } else if (error && !sl_host_said && sl_skip_reason && strlen(sl_skip_reason) == (size_t)error->len && memcmp(sl_skip_reason, error->bytes, (size_t)error->len) == 0) {
        /* A whole-run fixture it used was skipped, and its try passed that on: so is this one, as one for a test would be. */
        sl_host_skipped = true;
        sl_host_say("skip", error->bytes, (size_t)error->len);
    } else if (error && !sl_host_said) {
        sl_host_say("err", error->bytes, (size_t)error->len);
    } else if (error && !sl_host_skipped) {
        fprintf(stderr, "a fixture for the whole run failed while ending: %.*s\n", (int)error->len, error->bytes);
    }
    sl_tasks_finish();
    return sl_host_failed ? 3 : 0; /* HOST_FAILED in test_broker.odin, which fails the run */
}

/* `--fixture KEY`: this process is the host of one fixture for the whole run, which the broker started. */
static int sl_test_host(const char *key) {
    for (int64_t i = 0; i < sl_test_host_count; i++) {
        if (strcmp(sl_test_hosts[i].key, key) != 0) continue;
        char *r = SL_TEST_OBJECT(sl_test_hosts[i].host);
        SlString *error = r && r[16] != 0 ? *(SlString **)(r + sl_test_hosts[i].error_at) : NULL;
        int failed = sl_host_finished(error);
        if (sl_test_cover_on) sl_cover_hosted(key, sl_test_host_names[i]);
        sl_release(r);
        sl_tests_end();
        if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
            sl_report_leaks();
            return 99;
        }
        return failed;
    }
    fprintf(stderr, "this program has no fixture %s\n", key);
    return 1;
}
#endif /* SL_TESTS_ALONE */

/* --- One run of a test ----------------------------------------------------------------------------------------------------------------------- */

static const SlTestRow *sl_test_now;

/* Its body, and then whether it panicked, which is how a test fails. */
static bool sl_test_run(void) {
    sl_test_now->run();
    bool failed = sl_test_failed;
    sl_test_failed = false;
#ifdef SL_TESTS_ALONE
    return !failed;
#else
    bool passed = sl_fixtures_ended(!failed);
    bool panicked = sl_tasks_finish();
    return passed && !panicked;
#endif
}

/* --- `sim test` ------------------------------------------------------------------------------------------------------------------------------ */

#ifdef SL_SIM
/* runtime/any.c, which the kit has as any.o, linked only into a program that calls `any`, as stock writes it into only such a program. Its
 * `sl_any_test` runs the seeds in place of `sl_sim_test`, and shrinks what a failing one made. */
bool sl_any_test(bool (*test)(void)) __attribute__((weak));
extern const char *sl_any_called_as __attribute__((weak));
extern long long sl_any_deadline_ms __attribute__((weak));

static char *sl_test_any_at;

/* What the call of `any` about to be made is bound to, or how it's written, which stock's call sets `sl_any_called_as` to, and where it is: kept
 * until the next. */
void sl_test_any_called_as(SlString *label, SlString *place) {
    static char *kept;
    if (!&sl_any_called_as) return;
    free(kept);
    kept = strndup(label->bytes, (size_t)label->len);
    sl_any_called_as = kept;
    free(sl_test_any_at);
    sl_test_any_at = strndup(place->bytes, (size_t)place->len);
}

/* Where a panic of `any`'s helpers is said: at the call of `any` that asked, as stock's helpers keep their caller's place. */
const char *sl_test_any_place(void) { return sl_test_any_at ? sl_test_any_at : sl_where; }

/* A `sim test` once for each seed, each run being the test and its cleanup, as stock's `sl_sim_test(test_N_seed)`. */
static bool sl_test_seeded(void) {
    if (!(sl_test_now->flags & SL_TEST_SIM)) return sl_test_run();
    return sl_any_test ? sl_any_test(sl_test_run) : sl_sim_test(sl_test_run);
}
#else
static bool sl_test_seeded(void) { return sl_test_run(); }
#endif

/* One whose snapshot differed where nothing looked has failed too. */
static bool sl_test_plain(void) { return sl_snapshot_checked(sl_test_seeded()); }

#ifdef __wasi__
/* WebAssembly has no fork. Whatever runs this module runs the test in another instance of it, started with `--timed` and the test's row, and gives up on
 * that instance when its time is up. It returns 0 if the test passed, 1 if it failed, and 2 if it was still running. */
__attribute__((import_module("sloppy"), import_name("timed"))) int sl_js_timed(int test, int limit_ms, char *said, int room);

static bool sl_timed_test(long long limit_ms, const char *limit) {
    char said[4096]; /* what a skip says, which has to get back from the other instance */
    said[0] = 0;
    fflush(stdout);
    fflush(stderr);
    int went = sl_js_timed((int)(sl_test_now - sl_test_rows), limit_ms > INT_MAX ? INT_MAX : (int)limit_ms, said, (int)sizeof said - 1);
    if (went == 2) fprintf(stderr, "this test took longer than its timeout of %s\n", limit);
    if (said[0]) sl_skip_reason = strdup(said);
    return went == 0;
}
#else
/* What a skip says, which has to get back from a child a test runs in: memory the parent and its children share. */
static char *sl_said_page(void) {
    static char *said;
    if (!said) said = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    return said;
}

static long long sl_timed_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long long)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static bool sl_timed_gone(pid_t child, int *status) {
    for (;;) {
        pid_t got = waitpid(child, status, WNOHANG);
        if (got == child) return true;
        if (got == 0) return false;
        if (errno != EINTR) { *status = 1; return true; }
    }
}

static void sl_timed_nap(void) {
    struct timespec pause = {0, 2000000};
    nanosleep(&pause, NULL);
}

/* A test with a timeout runs in a child process of its own: it can't be stopped partway in the same process, and the tests after it still have to run. */
static bool sl_timed_test(long long limit_ms, const char *limit) {
    char *said = sl_said_page();
    said[0] = 0;
    fflush(stdout);
    fflush(stderr);
    pid_t child = fork();
    if (child < 0) { fprintf(stderr, "sloppy test: can't start this test: %s\n", strerror(errno)); return false; }
    if (child == 0) {
#ifndef SL_TESTS_ALONE
        sl_tasks_after_fork();
#endif
        if (sl_machine) sl_machine_name = NULL;
#ifdef SL_SIM
        /* So shrinking stops in time to say what it found. */
        if (&sl_any_deadline_ms) sl_any_deadline_ms = sl_timed_now() + limit_ms;
#endif
        bool passed = sl_test_plain();
        if (sl_skip_reason) strncpy(said, sl_skip_reason, 4095);
        fflush(stdout);
        fflush(stderr);
        _exit(passed ? 0 : 1);
    }
    long long began = sl_timed_now();
    int status = 0;
    while (!sl_timed_gone(child, &status)) {
        if (sl_timed_now() - began >= limit_ms) {
            fprintf(stderr, "this test took longer than its timeout of %s\n", limit);
            kill(child, SIGTERM);
            for (int i = 0; i < 1000 && !sl_timed_gone(child, &status); i++) {
                if (i == 999) kill(child, SIGKILL);
                sl_timed_nap();
            }
            while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
            return false;
        }
        sl_timed_nap();
    }
    if (said[0]) sl_skip_reason = strdup(said);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}
#endif

static bool sl_test_skips;

static bool sl_test_once(void) {
    bool passed = sl_test_now->timeout_ms > 0 ? sl_timed_test(sl_test_now->timeout_ms, sl_test_now->timeout) : sl_test_plain();
    if (sl_test_now->flags & SL_TEST_FEATURE) passed = sl_step_said(passed, sl_test_skips);
    return passed;
}

/* --- --repeat, as emit_repeat_runtime -------------------------------------------------------------------------------------------------------- */

static int sl_repeat_ran, sl_repeat_failures;

#ifdef __wasi__
/* No child to run each in: `--repeat` isn't taken there, so this is never called. */
static bool sl_repeated(void) { return sl_test_once(); }
#else
static void sl_repeat_copy(FILE *from, int to) {
    char block[8192];
    off_t at = 0;
    for (;;) {
        ssize_t got = pread(fileno(from), block, sizeof block, at);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return;
        at += got;
        for (ssize_t done = 0; done < got;) {
            ssize_t wrote = write(to, block + done, (size_t)(got - done));
            if (wrote < 0 && errno == EINTR) continue;
            if (wrote <= 0) return;
            done += wrote;
        }
    }
}

static bool sl_repeated(void) {
    char *said = sl_said_page();
    said[0] = 0;
    FILE *shown[2] = {NULL, NULL};
    sl_repeat_ran = sl_repeat_failures = 0;
    for (int run = 0; run < sl_repeats && !said[0]; run++, sl_repeat_ran++) {
        FILE *out[2] = {tmpfile(), tmpfile()};
        if (!out[0] || !out[1]) {
            fprintf(stderr, "sloppy test: can't keep what this test prints: %s\n", strerror(errno));
            return false;
        }
        fflush(stdout);
        fflush(stderr);
        pid_t child = fork();
        if (child < 0) {
            fprintf(stderr, "sloppy test: can't start this test: %s\n", strerror(errno));
            return false;
        }
        if (child == 0) {
            dup2(fileno(out[0]), 1);
            dup2(fileno(out[1]), 2);
#ifndef SL_TESTS_ALONE
            sl_tasks_after_fork();
#endif
            if (sl_machine) sl_machine_name = NULL;
            bool passed = sl_test_once();
            if (sl_skip_reason) strncpy(said, sl_skip_reason, 4095);
            sl_tests_end();
            if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
                sl_report_leaks();
                passed = false;
            }
#ifdef SL_ASAN
            /* What LeakSanitizer finds in this run, as it would at the end of a whole one: _exit skips its own check. */
            if (__lsan_do_recoverable_leak_check()) passed = false;
#endif
            fflush(stdout);
            fflush(stderr);
            _exit(passed ? 0 : 1);
        }
        int status = 0;
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
        bool passed = WIFEXITED(status) && WEXITSTATUS(status) == 0;
        if (WIFSIGNALED(status)) {
            lseek(fileno(out[1]), 0, SEEK_END);
            dprintf(fileno(out[1]), "this run was ended by signal %d: %s\n", WTERMSIG(status), strsignal(WTERMSIG(status)));
        }
        if (!passed) sl_repeat_failures++;
        if (run == 0 || (!passed && sl_repeat_failures == 1)) {
            if (shown[0]) fclose(shown[0]), fclose(shown[1]);
            shown[0] = out[0], shown[1] = out[1];
        } else {
            fclose(out[0]), fclose(out[1]);
        }
    }
    if (said[0] && sl_repeat_failures == 0) sl_skip_reason = strdup(said);
    if (sl_machine && sl_repeat_failures > 0) dprintf(2, "failed %d of %d runs\n", sl_repeat_failures, sl_repeat_ran);
    fflush(stdout);
    fflush(stderr);
    sl_repeat_copy(shown[0], 1);
    sl_repeat_copy(shown[1], 2);
    fclose(shown[0]), fclose(shown[1]);
    return sl_repeat_failures == 0;
}
#endif

static bool sl_repeat_flaky(bool passed) { return !passed && sl_repeat_failures > 0 && sl_repeat_failures < sl_repeat_ran; }

static void sl_repeat_said(const char *name, bool passed, int *failed, int *flaky) {
    if (passed) {
        printf("ok      %s (%d runs)\n", name, sl_repeat_ran);
    } else if (sl_repeat_flaky(passed)) {
        printf("FLAKY   %s (%d of %d runs failed)\n", name, sl_repeat_failures, sl_repeat_ran);
        (*flaky)++;
    } else {
        if (sl_repeat_failures > 0) printf("FAILED  %s (%d of %d runs failed)\n", name, sl_repeat_failures, sl_repeat_ran);
        else printf("FAILED  %s\n", name);
        (*failed)++;
    }
}

/* --- main ------------------------------------------------------------------------------------------------------------------------------------ */

int main(int argc, char **argv) {
    const bool cover = sl_test_cover_on != 0;
    if (cover) sl_cover_start();
    sl_tests_begin();
#ifndef SL_TESTS_ALONE
    if (sl_test_host_count > 0) {
#ifndef __wasi__
        sl_fixture_self = realpath(argv[0], NULL);
#endif
        if (argc == 3 && strcmp(argv[1], "--fixture") == 0) return sl_test_host(argv[2]);
    }
#endif
#ifdef __wasi__
    /* The other instance, for one test with a timeout: its exit says how the test went, and nothing in it is counted here. */
    if (argc == 3 && strcmp(argv[1], "--timed") == 0) {
        int64_t t = strtoll(argv[2], NULL, 10);
        if (t < 0 || t >= sl_test_count) return 1;
        sl_test_now = &sl_test_rows[t];
        sl_test_source = sl_test_now->source;
        bool passed = sl_test_plain();
        if (sl_skip_reason) sl_js_tell(sl_skip_reason, (int)strlen(sl_skip_reason));
        fflush(stdout);
        fflush(stderr);
        return passed ? 0 : 1;
    }
#endif
    const bool skips = (sl_test_flags & SL_TEST_SKIPS) != 0;
    const bool bench = (sl_test_flags & SL_TESTS_BENCH) != 0 && &sl_counters_test != NULL;
    const bool counting = !bench && (sl_test_flags & SL_TESTS_COUNTERS) != 0 && sl_counters_test_begin != NULL;
    int failed = 0, ran = 0, chosen = 0, shard = 0, shards = 1, skipped = 0, flaky = 0;
    for (int i = 1; i + 1 < argc; i += 2) {
        if (strcmp(argv[i], "--shard") == 0 && (sscanf(argv[i + 1], "%d/%d", &shard, &shards) != 2 || shards < 1 || shard < 0)) shard = 0, shards = 1;
#ifndef __wasi__
        if (strcmp(argv[i], "--repeat") == 0 && atoi(argv[i + 1]) > 0) sl_repeats = atoi(argv[i + 1]);
#endif
    }
#ifndef __wasi__
    for (int i = 1; i < argc; i++) if (strcmp(argv[i], "--machine") == 0) sl_machine = true;
#endif
    sl_test_skips = skips || sl_machine;
    const bool repeating = sl_repeats > 1;
    if (sl_machine) sl_machine_start();
    if (sl_machine && (bench || counting)) {
        sl_counters_out = sl_machine_out;
        sl_counters_machine = true;
    }
    /* What ran before the first test is what every test starts from. */
    if (cover) {
        for (int i = 1; i + 1 < argc; i += 2) if (strcmp(argv[i], "--leave") == 0) sl_cover_leave(argv[i + 1]);
        sl_cover_dump("start", "", true);
    }
    for (int64_t t = 0; t < sl_test_count; t++) {
        const SlTestRow *row = &sl_test_rows[t];
        /* `--bench` runs only what measures something. */
        if (bench && !(row->flags & SL_TEST_BENCHES)) continue;
        if (!(sl_test_chosen(argc, argv, row->name, row->file, row->tags) && !(cover && sl_cover_left(row->name)) && chosen++ % shards == shard)) continue;
        ran++;
        if (bench || counting) sl_counters_test = row->name;
        int failed_before = failed, skipped_before = skipped;
        sl_test_source = row->source;
        sl_test_now = row;
        if (repeating) sl_repeat_ran = sl_repeat_failures = 0;
        if (sl_machine) sl_machine_begin(row->name, row->path, (int)row->line);
        bool passed;
        /* Counted from just before the test to just after, so what's said about it doesn't count. */
        if (counting) sl_counters_test_begin();
        if (row->skipped) passed = sl_tag_skipped(row->skipped);
        else passed = repeating ? sl_repeated() : sl_test_once();
        if (skips || sl_machine) passed = sl_skip_checked(passed);
        if (counting) sl_counters_test_end();
        if (sl_machine) {
            if (passed && sl_skip_reason) skipped++;
            if (repeating) {
                bool was_flaky = sl_repeat_flaky(passed);
                sl_machine_flaky = was_flaky;
                sl_machine_end(passed);
                if (was_flaky) flaky++;
                else if (!passed) failed++;
            } else {
                sl_machine_end(passed);
                if (!passed) failed++;
            }
        } else if (repeating) {
            if (passed && sl_skip_reason) {
                printf("SKIP    %s: %s\n", row->name, sl_skip_reason);
                free(sl_skip_reason);
                sl_skip_reason = NULL;
                skipped++;
            } else {
                sl_repeat_said(row->name, passed, &failed, &flaky);
            }
            fflush(stdout);
        } else {
            if (passed) {
                if (sl_skip_reason) {
                    printf("SKIP    %s: %s\n", row->name, sl_skip_reason);
                    free(sl_skip_reason);
                    sl_skip_reason = NULL;
                    skipped++;
                } else {
                    printf("ok      %s\n", row->name);
                }
            } else {
                printf("FAILED  %s\n", row->name);
                failed++;
            }
            fflush(stdout);
        }
        if (counting) sl_counters_test_say();
        if (cover) sl_cover_dump("test", row->name, failed == failed_before && skipped == skipped_before);
        sl_clock_release();
#ifndef SL_TESTS_ALONE
        sl_program_stop_release();
#endif
    }
    if (!skips) skipped = 0;
    if (sl_machine && repeating) {
        fprintf(sl_machine_out, "summary\t%d\t%d\t1\t0\t%d\n", ran - failed - flaky - skipped, failed, flaky);
        fflush(sl_machine_out);
    } else if (sl_machine) {
        fprintf(sl_machine_out, "summary\t%d\t%d\t1\t0\n", ran - failed - skipped, failed);
        fflush(sl_machine_out);
    } else if (repeating) {
        printf("%d passed, %d failed, %d flaky\n", ran - failed - flaky - skipped, failed, flaky);
        fflush(stdout);
    } else {
        printf("%d passed, %d failed\n", ran - failed - skipped, failed);
        fflush(stdout);
    }
    sl_tests_end();
    if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
        sl_report_leaks();
        return 99;
    }
    return repeating ? (failed || flaky ? 1 : 0) : (failed ? 1 : 0);
}
