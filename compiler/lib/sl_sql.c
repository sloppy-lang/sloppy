/* What a program's database engines share, since it can have both: the process-wide pools, and what a pool or a stream asks of a connection of either one. */
#include "sl_sql.h"
#include "sl_pg.h"
#include "sl_sqlite.h"
#include "sloppy.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* What a pool or a stream calls on a connection is the engine's own function, and the connection's first field says which engine that is. A program links the
   file of each engine it uses. The functions of one that it doesn't are NULL here, and no connection asks for them. */
#pragma weak sl_pg_close
#pragma weak sl_pg_healthy
#pragma weak sl_pg_ping
#pragma weak sl_pg_check
#pragma weak sl_pg_abandon
#pragma weak sl_pg_in_transaction
#pragma weak sl_pg_rollback
#pragma weak sl_pg_finish
#pragma weak sl_pg_stream_next
#pragma weak sl_pg_stream_value
#pragma weak sl_pg_stream_close
#pragma weak sl_pg_stream_reader
#pragma weak sl_pg_stream_drop
#pragma weak sl_pg_error_state
#pragma weak sl_pg_error_message
#pragma weak sl_sqlite_close
#pragma weak sl_sqlite_healthy
#pragma weak sl_sqlite_ping
#pragma weak sl_sqlite_check
#pragma weak sl_sqlite_abandon
#pragma weak sl_sqlite_in_transaction
#pragma weak sl_sqlite_rollback
#pragma weak sl_sqlite_finish
#pragma weak sl_sqlite_stream_next
#pragma weak sl_sqlite_stream_value
#pragma weak sl_sqlite_stream_close
#pragma weak sl_sqlite_stream_reader
#pragma weak sl_sqlite_stream_drop
#pragma weak sl_sqlite_error_state
#pragma weak sl_sqlite_error_message
#define SL_DB_CALL(db, name, ...) (*(const int *)(db) == 'p' ? sl_pg_##name(__VA_ARGS__) : sl_sqlite_##name(__VA_ARGS__))

void sl_db_close(void *db) { SL_DB_CALL(db, close, db); }
bool sl_db_healthy(void *db) { return SL_DB_CALL(db, healthy, db); }
bool sl_db_ping(void *db) { return SL_DB_CALL(db, ping, db); }
bool sl_db_check(void *db, int64_t ms) { return SL_DB_CALL(db, check, db, ms); }
void sl_db_abandon(void *db) { SL_DB_CALL(db, abandon, db); }
bool sl_db_in_transaction(void *db) { return SL_DB_CALL(db, in_transaction, db); }
void sl_db_rollback(void *db, bool nested) { SL_DB_CALL(db, rollback, db, nested); }
void sl_db_finish(void *db) { SL_DB_CALL(db, finish, db); }
int64_t sl_db_stream_next(void *db, int64_t stream) { return SL_DB_CALL(db, stream_next, db, stream); }
const char *sl_db_stream_value(void *db, int64_t row, int64_t column) { return SL_DB_CALL(db, stream_value, db, row, column); }
void sl_db_stream_close(void *db, int64_t stream) { SL_DB_CALL(db, stream_close, db, stream); }
SlDbReader *sl_db_stream_reader(void *db, int64_t stream) { return SL_DB_CALL(db, stream_reader, db, stream); }
/* A `DbStream`'s last release, which ends its stream if the connection still has it, without waiting. */
void sl_db_stream_drop(SlDbReader *reader) {
    if (reader->db) SL_DB_CALL(reader->db, stream_drop, reader->db, reader->stream);
    free(reader);
}
const char *sl_db_error_state(void *db) { return SL_DB_CALL(db, error_state, db); }
const char *sl_db_error_message(void *db) { return SL_DB_CALL(db, error_message, db); }

/* For a pool. */
int64_t sl_db_clock_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* Which process this is, which a pool asks on every use to notice a fork. glibc no longer remembers it, so asking would be a system call each time: it's kept
   here, and a fork's child forgets it. */
static _Atomic int64_t sl_db_pid_kept;
static void sl_db_pid_forked(void) { atomic_store(&sl_db_pid_kept, 0); }
int64_t sl_db_pid(void) {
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

/* What each thread holds of each pool, indexed by the pool's number. A pool can move to another core but a connection can't, since it waits on the reactor of the
   thread that opened it, so each thread has its own idle list and keeper for a pool. What's kept here belongs to this thread alone, and is held until its keeper
   says it's finished. */
static _Atomic int64_t sl_db_next_pool = 1;
static _Thread_local SlObj **sl_db_here;
static _Thread_local int64_t sl_db_here_count;

int64_t sl_db_pool_id(void) { return atomic_fetch_add(&sl_db_next_pool, 1); }

/* What this thread has of pool `id`, or NULL if it hasn't any yet. */
void *sl_db_pool_here(int64_t id) {
    if (id >= sl_db_here_count || !sl_db_here[id]) return NULL;
    sl_retain(sl_db_here[id]);
    return sl_db_here[id];
}

void sl_db_pool_forget(int64_t id) {
    if (id >= sl_db_here_count) return;
    SlObj *held = sl_db_here[id];
    sl_db_here[id] = NULL;
    sl_release(held);
}

/* Takes `state`. */
void sl_db_pool_keep(int64_t id, void *state) {
    if (id >= sl_db_here_count) {
        sl_db_here = realloc(sl_db_here, (size_t)(id + 16) * sizeof *sl_db_here);
        if (!sl_db_here) abort();
        memset(sl_db_here + sl_db_here_count, 0, (size_t)(id + 16 - sl_db_here_count) * sizeof *sl_db_here);
        sl_db_here_count = id + 16;
    }
    sl_release(sl_db_here[id]);
    sl_db_here[id] = state;
}

bool sl_db_is_int(const char *text) {
    char *end;
    strtoll(text, &end, 10);
    return *text != 0 && *end == 0;
}
int64_t sl_db_to_int(const char *text) { return strtoll(text, NULL, 10); }
bool sl_db_is_float(const char *text) {
    char *end;
    strtod(text, &end);
    return *text != 0 && *end == 0;
}
double sl_db_to_float(const char *text) { return strtod(text, NULL); }

int64_t sl_db_cpus(void) { return sl_cpus(); }
