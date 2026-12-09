/* What a program's database engines share, since it can have both: the process-wide pools, and what a pool or stream asks of a
   connection of either engine. It comes after the engines' own headers. A program with one engine calls that engine's functions
   directly; one with both asks the connection, whose first field says which engine it's for. */
#ifndef SLOPPY_DB_H
#define SLOPPY_DB_H
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* What a pool or stream calls on a connection: the engine's own function. In a program with both engines, the connection says which. */
#if defined(SLOPPY_PG_H) && defined(SLOPPY_SQLITE_H)
#define SL_DB_CALL(db, name, ...) (*(const int *)(db) == 'p' ? sl_pg_##name(__VA_ARGS__) : sl_sqlite_##name(__VA_ARGS__))
#elif defined(SLOPPY_PG_H)
#define SL_DB_CALL(db, name, ...) sl_pg_##name(__VA_ARGS__)
#else
#define SL_DB_CALL(db, name, ...) sl_sqlite_##name(__VA_ARGS__)
#endif

static void sl_db_close(void *db) { SL_DB_CALL(db, close, db); }
static bool sl_db_healthy(void *db) { return SL_DB_CALL(db, healthy, db); }
static bool sl_db_ping(void *db) { return SL_DB_CALL(db, ping, db); }
static bool sl_db_check(void *db, int64_t ms) { return SL_DB_CALL(db, check, db, ms); }
static void sl_db_abandon(void *db) { SL_DB_CALL(db, abandon, db); }
static bool sl_db_in_transaction(void *db) { return SL_DB_CALL(db, in_transaction, db); }
static void sl_db_rollback(void *db, bool nested) { SL_DB_CALL(db, rollback, db, nested); }
static void sl_db_finish(void *db) { SL_DB_CALL(db, finish, db); }
static int64_t sl_db_stream_next(void *db, int64_t stream) { return SL_DB_CALL(db, stream_next, db, stream); }
static const char *sl_db_stream_value(void *db, int64_t row, int64_t column) { return SL_DB_CALL(db, stream_value, db, row, column); }
static void sl_db_stream_close(void *db, int64_t stream) { SL_DB_CALL(db, stream_close, db, stream); }
static SlDbReader *sl_db_stream_reader(void *db, int64_t stream) { return SL_DB_CALL(db, stream_reader, db, stream); }
/* A `DbStream`'s last release, which ends its stream if the connection still has it, without waiting. */
static void sl_db_stream_drop(SlDbReader *reader) {
    if (reader->db) SL_DB_CALL(reader->db, stream_drop, reader->db, reader->stream);
    free(reader);
}
static const char *sl_db_error_state(void *db) { return SL_DB_CALL(db, error_state, db); }
static const char *sl_db_error_message(void *db) { return SL_DB_CALL(db, error_message, db); }

/* For a pool. */
static int64_t sl_db_clock_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}
#define SL_ONE_FOR_ALL __attribute__((weak))
/* Which process this is, which a pool asks on every use to notice a fork. glibc no longer remembers it, so asking was a system call each time: it's kept here,
 * and a fork's child forgets it. */
SL_ONE_FOR_ALL _Atomic int64_t sl_db_pid_kept;
static void sl_db_pid_forked(void) { atomic_store(&sl_db_pid_kept, 0); }
static int64_t sl_db_pid(void) {
    int64_t pid = atomic_load_explicit(&sl_db_pid_kept, memory_order_relaxed);
    if (pid != 0) return pid;
    pid = (int64_t)getpid();
#ifdef __wasi__
    /* Nothing forks there, and its libc has no `pthread_atfork`. */
    (void)sl_db_pid_forked;
    atomic_store(&sl_db_pid_kept, pid);
#else
    if (atomic_exchange(&sl_db_pid_kept, pid) == 0) pthread_atfork(NULL, NULL, sl_db_pid_forked);
#endif
    return pid;
}
/* What each thread holds of each pool, indexed by the pool's number. A pool can move to another core but a connection can't, since it waits
 * on the reactor of the thread that opened it, so each thread has its own idle list and keeper for a pool. What's kept here belongs to this
 * thread alone, and is held until its keeper says it's finished.
 *
 * One of each per program, not per file that includes this: a program's C is split into files, and a pool kept by code in one file must be
 * the one code in another finds and releases, with a number no other pool has. So they're weak, which the linker merges into one; `static`
 * would give each file its own. */
SL_ONE_FOR_ALL _Atomic int64_t sl_db_next_pool = 1;
SL_ONE_FOR_ALL _Thread_local SlObj **sl_db_here;
SL_ONE_FOR_ALL _Thread_local int64_t sl_db_here_count;

static int64_t sl_db_pool_id(void) { return atomic_fetch_add(&sl_db_next_pool, 1); }

/* This thread as a number, if it's one of the workers that work on another core runs on, or 0 for any other, such as the first: a pool's keeper for a worker
 * goes on that worker. It's the name tasks.c gives a thread. */
void *sl_fd_thread(void);
int64_t sl_usable_cpus(void);
static int64_t sl_db_thread(void) { return sl_worker_thread ? (int64_t)(intptr_t)sl_fd_thread() : 0; }

/* What this thread has of pool `id`, or NULL if it hasn't any yet. */
static void *sl_db_pool_here(int64_t id) {
    if (id >= sl_db_here_count || !sl_db_here[id]) return NULL;
    sl_retain(sl_db_here[id]);
    return sl_db_here[id];
}

static void sl_db_pool_forget(int64_t id) {
    if (id >= sl_db_here_count) return;
    SlObj *held = sl_db_here[id];
    sl_db_here[id] = NULL;
    sl_release(held);
}

/* Takes `state`. */
static void sl_db_pool_keep(int64_t id, void *state) {
    if (id >= sl_db_here_count) {
        sl_db_here = realloc(sl_db_here, (size_t)(id + 16) * sizeof *sl_db_here);
        if (!sl_db_here) abort();
        memset(sl_db_here + sl_db_here_count, 0, (size_t)(id + 16 - sl_db_here_count) * sizeof *sl_db_here);
        sl_db_here_count = id + 16;
    }
    sl_release(sl_db_here[id]);
    sl_db_here[id] = state;
}

static bool sl_db_is_int(const char *text) {
    char *end;
    strtoll(text, &end, 10);
    return *text != 0 && *end == 0;
}
static int64_t sl_db_to_int(const char *text) { return strtoll(text, NULL, 10); }
static bool sl_db_is_float(const char *text) {
    char *end;
    strtod(text, &end);
    return *text != 0 && *end == 0;
}
static double sl_db_to_float(const char *text) { return strtod(text, NULL); }

#endif
