/* SQLite for generated code. Only programs that use it include it, and it has the same functions as sloppy_pg.h.

   Each query in a program has a number, and is prepared the first time a connection runs it. SQLite has no types of
   its own to send, so a parameter's text is bound as the type the compiler worked out, and results are read into the
   same text forms PostgreSQL gives. Bad text in a column of a table that isn't STRICT is a decode error, later.

   Why it's all in a header: the kit compiles it once for each set of `#define`s a program can ask for
   (`prepare_sqlite` in kit/prepare.py). There are three of those. `SLOPPY_USES_TASKS` is for a program
   with tasks, and decides how a statement waits. `SL_SQLITE_DECIMAL` is where the schema has a decimal column. `SLOPPY_USES_NOTIFY` is in a program that
   imports `notify`, and nothing else has what's at the end of this file. Every function is `static`, so what a program never reaches drops out of it. `import std/dynamicsql` includes it a second time, in `lib/sl_dynamicsql_sqlite.c`, which is always compiled with
   `-DSLOPPY_USES_TASKS` and never with `SL_SQLITE_DECIMAL`, since the library is `on_tasks` in `libraries.odin` and opens no connections. That's safe
   only because a build leaves an `on_tasks` library out of a program without tasks, so both copies always wait the same way. It's also why
   `sl_sqlite_open_failure` is `weak`: the two copies share one, and the code that asks why a file didn't open may be in the other C file. */
#ifndef SLOPPY_SQLITE_H
#define SLOPPY_SQLITE_H
#include <sqlite3.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>

/* A program with tasks doesn't hold the thread for a database call. A statement runs on the task that called it and gives way every millisecond from SQLite's progress handler.
   A quick one costs nothing more, and a slow one is just another task, which leaving a scope or `withTimeout` stops like any. Waiting for another connection's lock is
   a sleep, which lets the task holding the lock get on and release it. Only what ends in an fsync goes to the blocking pool: a commit, and a statement that writes
   outside a transaction. A program without tasks links none of that, and gets SQLite's plain calls. */
#ifdef SLOPPY_USES_TASKS
#include "tasks.h"
#define SL_SQLITE_SLICE_NS 1000000ull
/* Where a connection's statement is running: on its task, which can give way, on the blocking pool, or on a task that mustn't give way, as inside an `Atom`'s `update`. */
enum { SL_SQLITE_HERE, SL_SQLITE_AWAY, SL_SQLITE_STILL };
#endif

#define SL_SQLITE_MAX_PARAMS 256

#ifdef SL_SQLITE_DECIMAL
int sl_sqlite_decimal_open(sqlite3 *db);
#endif

#ifndef SL_DB_READER
#define SL_DB_READER
/* What a typed stream's `DbStream` holds, which is dropped with it: the connection until the stream ends or the connection closes, which forget it, and which
   stream it reads. A drop can't wait, so it only tells a connection that still has the stream, which ends it without waiting or before its next statement. */
typedef struct SlDbReader {
    void *db;
    int64_t stream;
} SlDbReader;
static void sl_db_reader_forget(SlDbReader **reader) {
    if (*reader) (*reader)->db = NULL;
    *reader = NULL;
}
#endif

typedef struct SlSqliteDb {
    int engine; /* 's', first, so sloppy_db.h can tell */
    sqlite3 *conn;
    sqlite3_stmt **prepared;
    uint64_t *shapes;  /* each prepared query's columns as it was first prepared, see sl_sqlite_same_shape */
    int *reprepared;   /* and how many times SQLite had prepared it again when they were last seen to be the same */
    int64_t prepared_size;
    char *params[SL_SQLITE_MAX_PARAMS];
    char state[16];
    char *message;
    char *constraint;
    int64_t stream;  /* the number of the stream that has this connection, or 0 */
    int64_t streams; /* how many there have been, to number the next */
    sqlite3_stmt *streaming;
    SlDbReader *reader; /* the typed stream's, while it's going */
    /* What holds the connection with a statement of its own, as `import std/dynamicsql`'s query does, and what ends it: when the connection is taken back, or
       with `closing` when it's closed, and then the holder lets go of this pointer too. NULL for none, as with a typed stream. */
    void *holder;
    void (*end_holder)(void *holder, bool closing);
    int64_t fetch;
    int64_t stream_id;              /* the query the stream is of */
    const char *stream_columns;     /* and the columns the compiler saw, a literal in the program */
    bool stream_done; /* it's stepped to the end, which is said after the last batch */
    bool stream_ran;  /* it's a write, whose rows are all in `batch` and haven't been asked for yet */
    struct SlSqliteRows *batch;
    int64_t statement_ms;    /* the connection's statement timeout, or 0 */
    int64_t tx_statement_ms; /* the transaction's, which goes first while it lasts, or 0 */
    int64_t next_ms;         /* the next statement's own, from `.timeout(...)`, or 0 */
    uint64_t deadline_ns;    /* when the statement that's running is stopped, or 0 */
    bool timed_out;
    bool watching;           /* the progress handler that stops it is installed */
    int64_t lock_ms;         /* how long another connection's lock is waited for */
    int64_t busy_before;     /* the lock timeout a transaction replaced, or -1 */
#ifdef SLOPPY_USES_TASKS
    uint8_t where;
    bool parked;             /* its statement has given way, and is still in SQLite */
    bool on_disk;           /* it's a file, so a commit waits for the disk */
    uint64_t slice_ns;       /* when the statement that's running last gave way, or 0 if it hasn't been going long enough to ask */
    uint64_t busy_since;     /* when the lock being waited for was first asked for */
    /* What's called on the task once text run by `import std/dynamicsql` is back from the thread that waits for the disk, or NULL. That library is built without
       knowing whether the program imports `notify`, so it can't call what hands over the notes itself. */
    void (*came_back)(struct SlSqliteDb *db);
#endif
    bool query_only;         /* a read-only transaction set it */
    pid_t pid;               /* the process that opened it, the only one that can close it */
    struct SlSqliteList *list;  /* the list of rows being built, see sl_sqlite_rows_begin */
    sqlite3_stmt **chunked;     /* each query's statement of many rows, for a list of rows */
    int64_t chunked_size;
    char *not_wal;              /* why a file that was to be in WAL mode isn't, for a lock error to say, or NULL */
} SlSqliteDb;

typedef struct SlSqliteRows {
    int64_t rows, columns, affected, capacity;
    char **cells; /* rows * columns, and NULL is a NULL */
} SlSqliteRows;

/* One per program, like sloppy_db.h's: the code asking why a file didn't open may be in another C file than the code that opened it. */
__attribute__((weak)) _Thread_local char *sl_sqlite_open_failure;

static void sl_sqlite_note(SlSqliteDb *db, const char *state, const char *message, const char *constraint) {
    snprintf(db->state, sizeof db->state, "%s", state ? state : "");
    free(db->message);
    free(db->constraint);
    db->message = strdup(message ? message : "");
    db->constraint = strdup(constraint ? constraint : "");
}

/* Constraint errors use PostgreSQL's codes, since generated code is the same for both. The rest are SQLite's own. */
static void sl_sqlite_note_error(SlSqliteDb *db) {
    int code = sqlite3_extended_errcode(db->conn);
    const char *message = sqlite3_errmsg(db->conn);
    char state[16];
    const char *constraint = NULL;
    switch (code) {
    case SQLITE_CONSTRAINT_UNIQUE:
    case SQLITE_CONSTRAINT_PRIMARYKEY:
    case SQLITE_CONSTRAINT_ROWID: snprintf(state, sizeof state, "23505"); break;
    case SQLITE_CONSTRAINT_FOREIGNKEY: snprintf(state, sizeof state, "23503"); break;
    case SQLITE_CONSTRAINT_CHECK: snprintf(state, sizeof state, "23514"); break;
    case SQLITE_CONSTRAINT_NOTNULL: snprintf(state, sizeof state, "23502"); break;
    default: snprintf(state, sizeof state, "SQ%d", code); break;
    }
    /* Stopped for taking too long: what PostgreSQL calls that. */
    if (code == SQLITE_INTERRUPT && db->timed_out) {
        sl_sqlite_note(db, "57014", "canceling statement due to statement timeout", NULL);
        return;
    }
    /* "UNIQUE constraint failed: users.email" is all there is to say which one. */
    const char *colon = strstr(message, "failed: ");
    if (colon && (code & 0xff) == SQLITE_CONSTRAINT) constraint = colon + strlen("failed: ");
    if ((code & 0xff) == SQLITE_BUSY && db->not_wal) {
        char said[512];
        snprintf(said, sizeof said, "%s, and this file isn't in WAL mode, where reading doesn't keep others from writing: %s", message, db->not_wal);
        sl_sqlite_note(db, state, said, constraint);
        return;
    }
    sl_sqlite_note(db, state, message, constraint);
}

static uint64_t sl_sqlite_now_ns(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
}

#ifdef SLOPPY_USES_TASKS
/* Every thousand steps of a statement. The first time only notes when, so a statement that's over before the second never asks the scheduler anything. */
static int sl_sqlite_progress(void *arg) {
    SlSqliteDb *db = arg;
    const uint64_t now = sl_sqlite_now_ns();
    if (db->deadline_ns && now >= db->deadline_ns) {
        db->timed_out = true;
        return 1;
    }
    if (db->where != SL_SQLITE_HERE) return 0;
    if (!db->slice_ns) {
        db->slice_ns = now;
    } else if (now - db->slice_ns >= SL_SQLITE_SLICE_NS) {
        db->parked = true;
        sl_yield();
        db->parked = false;
        if (sl_unwinding) return 1;
        db->slice_ns = sl_sqlite_now_ns();
    }
    return 0;
}

/* Another connection has the lock. On its task that's a sleep, which lets the others run, one of which may hold it. On the pool it gives up at once, for
   `sl_sqlite_away` to sleep on the task and try again: a pool thread that waited would be one fewer for the lock's holder to commit on. */
static int sl_sqlite_busy(void *arg, int tries) {
    SlSqliteDb *db = arg;
    const uint64_t now = sl_sqlite_now_ns();
    if (tries == 0) db->busy_since = now;
    const int64_t left = db->lock_ms - (int64_t)((now - db->busy_since) / 1000000);
    if (db->where == SL_SQLITE_AWAY || left <= 0) return 0;
    const int64_t most = tries < 12 ? tries + 1 : 12, ms = left < most ? left : most;
    if (db->where == SL_SQLITE_STILL) {
        sqlite3_sleep((int)ms);
        return 1;
    }
    db->parked = true;
    sl_sleep_ms(ms);
    db->parked = false;
    return !sl_unwinding;
}

/* Before anything that can wait: whether this task can give way now. */
static void sl_sqlite_here(SlSqliteDb *db) { db->where = sl_task_held() ? SL_SQLITE_STILL : SL_SQLITE_HERE; }
static void sl_sqlite_lock_timeout(SlSqliteDb *db, int64_t ms) { db->lock_ms = ms; }
#else
static int sl_sqlite_progress(void *arg) {
    SlSqliteDb *db = arg;
    if (!db->deadline_ns || sl_sqlite_now_ns() < db->deadline_ns) return 0;
    db->timed_out = true;
    return 1;
}

static void sl_sqlite_here(SlSqliteDb *db) { (void)db; }
static void sl_sqlite_lock_timeout(SlSqliteDb *db, int64_t ms) {
    db->lock_ms = ms;
    sqlite3_busy_timeout(db->conn, (int)ms);
}
#endif

/* A statement's timeout is its own, then its transaction's, then its connection's. Nothing's watched until one has been asked for. */
static void sl_sqlite_arm(SlSqliteDb *db) {
    const int64_t ms = db->next_ms ? db->next_ms : db->tx_statement_ms ? db->tx_statement_ms : db->statement_ms;
    db->next_ms = 0;
    db->timed_out = false;
    db->deadline_ns = ms ? sl_sqlite_now_ns() + (uint64_t)ms * 1000000ull : 0;
#ifdef SLOPPY_USES_TASKS
    db->slice_ns = 0;
#endif
    if (ms && !db->watching) {
        sqlite3_progress_handler(db->conn, 1000, sl_sqlite_progress, db);
        db->watching = true;
    }
}

static void sl_sqlite_disarm(SlSqliteDb *db) { db->deadline_ns = 0; }

static void sl_sqlite_deadline(SlSqliteDb *db, int64_t ms) { db->next_ms = ms; }

/* A file goes into WAL mode, where readers don't keep a writer waiting, nor a writer them, and with `synchronous = normal` a commit doesn't wait for the disk: the
   last commits before a power cut can be lost, and the file is never left broken. The mode stays with the file, which has `-wal` and `-shm` beside it while it's
   open. Not in memory, nor for a file that can only be read. A file system that can't share memory between processes can't have it, and SQLite keeps the journal
   it had, as it does when another connection is writing as this one opens; why is kept, for a lock error to say. */
static void sl_sqlite_wal(SlSqliteDb *db) {
    const char *file = sqlite3_db_filename(db->conn, "main");
    if (!file || !*file || sqlite3_db_readonly(db->conn, "main") == 1) return;
    sl_sqlite_here(db);
    sqlite3_stmt *stmt = NULL;
    const char *mode = NULL;
    if (sqlite3_prepare_v2(db->conn, "pragma journal_mode = wal", -1, &stmt, NULL) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) mode = (const char *)sqlite3_column_text(stmt, 0);
    char why[256];
    if (mode && strcmp(mode, "wal") == 0) {
        sqlite3_finalize(stmt);
        sqlite3_exec(db->conn, "pragma synchronous = normal", NULL, NULL, NULL);
        return;
    }
    if (mode) {
        snprintf(why, sizeof why, "SQLite kept its %s journal, as this file system can't share memory between processes", mode);
    } else {
        snprintf(why, sizeof why, "it couldn't be put in it as it opened: %s", sqlite3_errmsg(db->conn));
    }
    sqlite3_finalize(stmt);
    db->not_wal = strdup(why);
}

static SlSqliteDb *sl_sqlite_open(const char *path, int64_t statement_ms, int64_t lock_ms, bool wal) {
    sqlite3 *conn = NULL;
    if (sqlite3_open_v2(path, &conn, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL) != SQLITE_OK) {
        free(sl_sqlite_open_failure);
        sl_sqlite_open_failure = strdup(conn ? sqlite3_errmsg(conn) : "out of memory");
        sqlite3_close(conn);
        return NULL;
    }
    sqlite3_extended_result_codes(conn, 1);
    /* What the compiler checked against: foreign keys are enforced, and `"x"` isn't a string. */
    sqlite3_db_config(conn, SQLITE_DBCONFIG_ENABLE_FKEY, 1, NULL);
    sqlite3_db_config(conn, SQLITE_DBCONFIG_DQS_DML, 0, NULL);
    sqlite3_db_config(conn, SQLITE_DBCONFIG_DQS_DDL, 0, NULL);
#ifdef SL_SQLITE_DECIMAL
    /* The schema has a decimal column, whose collation and `decimal_sum` are SQLite's own extension's, in sl_sqlite_decimal.c. */
    if (sl_sqlite_decimal_open(conn) != SQLITE_OK) {
        free(sl_sqlite_open_failure);
        sl_sqlite_open_failure = strdup(sqlite3_errmsg(conn));
        sqlite3_close(conn);
        return NULL;
    }
#endif
    SlSqliteDb *db = calloc(1, sizeof(SlSqliteDb));
    db->engine = 's';
    db->conn = conn;
    /* A second process shouldn't be an immediate error. */
    sl_sqlite_lock_timeout(db, lock_ms);
#ifdef SLOPPY_USES_TASKS
    const char *file = sqlite3_db_filename(conn, "main");
    db->on_disk = file && *file;
    sqlite3_busy_handler(conn, sl_sqlite_busy, db);
    sqlite3_progress_handler(conn, 1000, sl_sqlite_progress, db);
    db->watching = true;
#endif
    db->statement_ms = statement_ms;
    db->busy_before = -1;
    db->pid = getpid();
    if (wal) sl_sqlite_wal(db);
    return db;
}

static const char *sl_sqlite_open_error(void) { return sl_sqlite_open_failure ? sl_sqlite_open_failure : ""; }

static void sl_sqlite_clear(SlSqliteRows *rows);

/* Called by a `Db`'s last release as well as `close`, so it never waits: closing rolls back a transaction that's still open, and a stream's statement is finalized
   with the others. One a forked worker inherited is its parent's, so it's only freed there, as `sl_sqlite_abandon` says. */
static void sl_sqlite_close(SlSqliteDb *db) {
    /* A query still holding it finalizes its statement, without which SQLite couldn't close all the way, and forgets this connection. */
    if (db->holder) db->end_holder(db->holder, true);
    sl_db_reader_forget(&db->reader);
    if (db->batch) sl_sqlite_clear(db->batch);
    if (db->conn && db->pid == getpid()) {
        for (int64_t i = 0; i < db->prepared_size; i++) sqlite3_finalize(db->prepared[i]);
        for (int64_t i = 0; i < db->chunked_size; i++) sqlite3_finalize(db->chunked[i]);
        sqlite3_close_v2(db->conn);
    }
    for (int i = 0; i < SL_SQLITE_MAX_PARAMS; i++) free(db->params[i]);
    free(db->prepared);
    free(db->shapes);
    free(db->reprepared);
    free(db->chunked);
    free(db->message);
    free(db->constraint);
    free(db->not_wal);
    free(db);
}

static const char *sl_sqlite_error_state(SlSqliteDb *db) { return db->state; }
static const char *sl_sqlite_error_message(SlSqliteDb *db) { return db->message ? db->message : ""; }
static const char *sl_sqlite_error_constraint(SlSqliteDb *db) { return db->constraint ? db->constraint : ""; }

static void sl_sqlite_param(SlSqliteDb *db, int64_t index, const char *value) {
    /* The compiler refuses a query with more, so only C that goes around it gets here. */
    if (index < 0 || index >= SL_SQLITE_MAX_PARAMS) sl_panic("SQL", "a query can send at most 256 parameters");
    free(db->params[index]);
    db->params[index] = value ? strdup(value) : NULL;
}

static int sl_sqlite_hex_digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

#ifdef SLOPPY_USES_TASKS
/* A statement that's given way is still inside SQLite, on its task's stack, and nothing else may touch its connection until it's back. The compiler already ensures that: a `Db`
   can change, so no task can capture one, a `Channel` can't carry one, an `Atom` can't hold one, and a `Pool` lends each to one task at a time. So this only happens with a
   connection C has passed along behind the compiler's back, and it's refused, as libpq refuses a second statement on a connection still waiting for its first. */
static bool sl_sqlite_elsewhere(SlSqliteDb *db) {
    if (!db->parked) return false;
    sl_sqlite_note(db, "SL004", "another task is in the middle of a statement on this connection, and a connection runs one at a time", NULL);
    return true;
}
#endif

/* A stream keeps its statement going until it's read to the end or closed. A connection runs one at a time, as on PostgreSQL, where it must. */
static bool sl_sqlite_streaming(SlSqliteDb *db) {
#ifdef SLOPPY_USES_TASKS
    if (sl_sqlite_elsewhere(db)) return true;
#endif
    if (!db->stream) return false;
    sl_sqlite_note(db, "SL003", "a stream on this connection hasn't been read to the end or closed, and a connection runs one statement at a time", NULL);
    return true;
}

/* What has no parameters and no rows: a transaction's own words, or a script of several statements. */
static bool sl_sqlite_exec(SlSqliteDb *db, const char *text) {
    if (sl_sqlite_streaming(db)) return false;
    sl_sqlite_here(db);
    sl_sqlite_arm(db);
    const bool ok = sqlite3_exec(db->conn, text, NULL, NULL, NULL) == SQLITE_OK;
    if (!ok) sl_sqlite_note_error(db);
    sl_sqlite_disarm(db);
    return ok;
}

#ifdef SLOPPY_USES_TASKS
struct SlSqliteRows;
static int sl_sqlite_step_into(sqlite3_stmt *stmt, struct SlSqliteRows *rows, int64_t most);
static void sl_sqlite_drop_rows(struct SlSqliteRows *rows);

typedef struct SlSqliteJob {
    SlSqliteDb *db;
    sqlite3_stmt *stmt; /* stepped to its end into `rows`, or NULL to run `text` */
    struct SlSqliteRows *rows;
    const char *text;
    int (*list)(void *); /* or this, which runs a list of rows into `rows` and starts again from nothing if it's run again */
    void *list_arg;
    int result;
} SlSqliteJob;

static void sl_sqlite_job(void *arg) {
    SlSqliteJob *job = arg;
    job->result = job->list ? job->list(job->list_arg) : job->stmt ? sl_sqlite_step_into(job->stmt, job->rows, INT64_MAX) : sqlite3_exec(job->db->conn, job->text, NULL, NULL, NULL);
}

/* What waits for the disk: run on the blocking pool with the task parked, or here, as `fs` does, when nothing else could be waiting for this thread. A connection is only
   ever on one thread at a time, which is all SQLite asks; if SQLite was built without threads, it stays here. Once it's there, only its own timeout can stop it. A lock it
   finds taken is waited for here, between tries. */
static int sl_sqlite_away_job(SlSqliteDb *db, SlSqliteJob *job) {
    if (db->where != SL_SQLITE_HERE || !db->on_disk || !sqlite3_threadsafe()) {
        sl_sqlite_job(job);
        return job->result;
    }
    const uint64_t began = sl_sqlite_now_ns();
    db->parked = true;
    for (int tries = 0;; tries++) {
        db->where = SL_SQLITE_AWAY;
        sl_blocking_fs(sl_sqlite_job, job);
        db->where = SL_SQLITE_HERE;
        if (job->result != SQLITE_BUSY || sl_unwinding || (int64_t)((sl_sqlite_now_ns() - began) / 1000000) >= db->lock_ms) break;
        if (job->stmt) {
            sqlite3_reset(job->stmt);
            sl_sqlite_drop_rows(job->rows);
        }
        sl_sleep_ms(tries < 12 ? tries + 1 : 12);
        if (sl_unwinding) break;
    }
    db->parked = false;
    return job->result;
}

static int sl_sqlite_away(SlSqliteDb *db, sqlite3_stmt *stmt, struct SlSqliteRows *rows, const char *text) {
    SlSqliteJob job = {db, stmt, rows, text, NULL, NULL, 0};
    return sl_sqlite_away_job(db, &job);
}

/* Whether a write outside a transaction runs as `sl_sqlite_then_commit` does: one to a file, from a task that can give way, of a statement a transaction can
   hold. VACUUM, ATTACH, DETACH and a PRAGMA that changes the journal can't be, so they still run to their end on the pool. */
static bool sl_sqlite_holds(SlSqliteDb *db, sqlite3_stmt *stmt) {
    if (db->where != SL_SQLITE_HERE || !db->on_disk || !sqlite3_threadsafe()) return false;
    const char *p = sqlite3_sql(stmt);
    for (;;) {
        while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
        if (p[0] == '-' && p[1] == '-') {
            while (*p && *p != '\n') p++;
        } else if (p[0] == '/' && p[1] == '*') {
            const char *end = strstr(p + 2, "*/");
            p = end ? end + 2 : p + strlen(p);
        } else {
            break;
        }
    }
    static const char *const VERBS[] = {"insert", "replace", "update", "delete", "create", "drop", "alter", "with"};
    for (size_t i = 0; i < sizeof VERBS / sizeof *VERBS; i++) {
        const size_t n = strlen(VERBS[i]);
        const char after = p[n];
        if (strncasecmp(p, VERBS[i], n) == 0 && !(after == '_' || (after >= 'a' && after <= 'z') || (after >= 'A' && after <= 'Z') || (after >= '0' && after <= '9'))) return true;
    }
    return false;
}

/* A write outside a transaction, which would be its own commit, in a transaction of its own here on its task: it gives way, and a cancel or a timeout stops it
   with nothing kept. Only the commit waits for the disk, on the pool. `begin immediate` waits for another connection's lock as a statement on the task does. A
   failure is noted before the rollback, which would change what SQLite says, and `noted` says it has been. What runs a list of rows notes its own. */
static int sl_sqlite_then_commit(SlSqliteDb *db, SlSqliteJob *job, bool *noted) {
    int rc = sqlite3_exec(db->conn, "begin immediate", NULL, NULL, NULL);
    if (rc == SQLITE_OK) {
        sl_sqlite_job(job);
        rc = job->result;
        if (rc == SQLITE_DONE) {
            SlSqliteJob commit = {db, NULL, NULL, "commit", NULL, NULL, 0};
            rc = sl_sqlite_away_job(db, &commit);
            if (rc == SQLITE_OK) return SQLITE_DONE;
        } else if (job->list) {
            *noted = true;
        }
    }
    if (!*noted && !sl_unwinding) sl_sqlite_note_error(db);
    *noted = true;
    /* An interrupted write has rolled the transaction back already. */
    if (!sqlite3_get_autocommit(db->conn)) sqlite3_exec(db->conn, "rollback", NULL, NULL, NULL);
    return rc;
}
#endif

/* Puts back what a transaction changed, once it's over either way. */
static void sl_sqlite_finish(SlSqliteDb *db) {
    if (db->query_only) sqlite3_exec(db->conn, "pragma query_only = 0", NULL, NULL, NULL);
    db->query_only = false;
    if (db->busy_before >= 0) sl_sqlite_lock_timeout(db, db->busy_before);
    db->busy_before = -1;
    db->tx_statement_ms = 0;
}

/* `begin immediate` waits for the lock here, where a busy database is waited for, and not at the first write, where it would have to give up. A transaction that
   only reads doesn't need it. Everything's serializable, so `isolation` asks for nothing more. */
static bool sl_sqlite_begin(SlSqliteDb *db, int64_t isolation, bool read_only, int64_t statement_ms, int64_t lock_ms) {
    (void)isolation;
    if (lock_ms) {
        db->busy_before = db->lock_ms;
        sl_sqlite_lock_timeout(db, lock_ms);
    }
    db->tx_statement_ms = statement_ms;
    if (!sl_sqlite_exec(db, read_only ? "begin deferred" : "begin immediate")) {
        sl_sqlite_finish(db);
        return false;
    }
    if (read_only) {
        sqlite3_exec(db->conn, "pragma query_only = 1", NULL, NULL, NULL);
        db->query_only = true;
    }
    return true;
}


static bool sl_sqlite_in_transaction(SlSqliteDb *db) { return !sqlite3_get_autocommit(db->conn); }

static bool sl_sqlite_savepoint(SlSqliteDb *db) { return sl_sqlite_exec(db, "savepoint sloppy_tx"); }
static bool sl_sqlite_release(SlSqliteDb *db) { return sl_sqlite_exec(db, "release sloppy_tx"); }

static void sl_sqlite_stream_close(SlSqliteDb *db, int64_t stream);

/* Undoes the transaction, or with `nested` the savepoint it's in, and lets go of it, and a stream that's still going with it. Failures are ignored: they mean
   there's nothing left to undo. */
static void sl_sqlite_rollback(SlSqliteDb *db, bool nested) {
    sl_sqlite_stream_close(db, 0);
    if (nested) (void)sl_sqlite_exec(db, "rollback to sloppy_tx");
    (void)sl_sqlite_exec(db, nested ? "release sloppy_tx" : "rollback");
}
#ifdef SLOPPY_USES_TASKS
static bool sl_sqlite_commit(SlSqliteDb *db) {
    if (sl_sqlite_streaming(db)) return false;
    sl_sqlite_here(db);
    sl_sqlite_arm(db);
    const bool ok = sl_sqlite_away(db, NULL, NULL, "commit") == SQLITE_OK;
    if (!ok) sl_sqlite_note_error(db);
    sl_sqlite_disarm(db);
    return ok;
}
#else
static bool sl_sqlite_commit(SlSqliteDb *db) { return sl_sqlite_exec(db, "commit"); }
#endif

/* `kind` is what the compiler worked out: i(nteger), f(loat), b(ool), x (hex, as `\xab`) or t(ext). */
static int sl_sqlite_bind(sqlite3_stmt *stmt, int index, const char *value, char kind) {
    if (!value) return sqlite3_bind_null(stmt, index);
    switch (kind) {
    case 'i': return sqlite3_bind_int64(stmt, index, strtoll(value, NULL, 10));
    case 'f': return sqlite3_bind_double(stmt, index, strtod(value, NULL));
    case 'b': return sqlite3_bind_int(stmt, index, strcmp(value, "true") == 0);
    case 'x': {
        const char *hex = strncmp(value, "\\x", 2) == 0 ? value + 2 : value;
        size_t size = strlen(hex) / 2;
        unsigned char *bytes = sqlite3_malloc64(size ? size : 1);
        if (!bytes) return SQLITE_NOMEM;
        for (size_t i = 0; i < size; i++) bytes[i] = (unsigned char)(sl_sqlite_hex_digit(hex[i * 2]) * 16 + sl_sqlite_hex_digit(hex[i * 2 + 1]));
        return sqlite3_bind_blob64(stmt, index, bytes, size, sqlite3_free);
    }
    }
    return sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT);
}

/* The text form of whatever's in a column, as its own storage class. NULL stays NULL. */
static char *sl_sqlite_cell(sqlite3_stmt *stmt, int column) {
    switch (sqlite3_column_type(stmt, column)) {
    case SQLITE_NULL: return NULL;
    case SQLITE_INTEGER: {
        char text[32];
        snprintf(text, sizeof text, "%lld", (long long)sqlite3_column_int64(stmt, column));
        return strdup(text);
    }
    case SQLITE_FLOAT: {
        char text[40];
        snprintf(text, sizeof text, "%.17g", sqlite3_column_double(stmt, column));
        return strdup(text);
    }
    case SQLITE_BLOB: {
        const unsigned char *bytes = sqlite3_column_blob(stmt, column);
        int size = sqlite3_column_bytes(stmt, column);
        char *text = malloc((size_t)size * 2 + 3);
        memcpy(text, "\\x", 2);
        for (int i = 0; i < size; i++) snprintf(text + 2 + i * 2, 3, "%02x", bytes[i]);
        text[2 + size * 2] = 0;
        return text;
    }
    }
    const char *text = (const char *)sqlite3_column_text(stmt, column);
    return strdup(text ? text : "");
}

static void sl_sqlite_mismatch(SlSqliteDb *db, const char *expected_columns) {
    char message[512];
    snprintf(message, sizeof message, "the database doesn't match the schema this was compiled against: expected the columns (%s)", expected_columns);
    sl_sqlite_note(db, "SL001", message, NULL);
}

/* A statement's columns as one number: how many, and their names. */
static uint64_t sl_sqlite_shape(sqlite3_stmt *stmt) {
    const int columns = sqlite3_column_count(stmt);
    uint64_t hash = 1469598103934665603ull ^ (uint64_t)columns;
    for (int c = 0; c < columns; c++) {
        for (const char *at = sqlite3_column_name(stmt, c); at && *at; at++) hash = (hash ^ (unsigned char)*at) * 1099511628211ull;
        hash = (hash ^ ',') * 1099511628211ull;
    }
    return hash;
}

/* SQLite prepares a statement again by itself, in its first step, once another connection has changed the schema, and `select *` can then have other columns,
   which would be read into the wrong fields. So after a step, one that's been prepared again has to have the columns it had. False, with the error noted, if
   it hasn't. It goes on failing until the columns are back as they were, as PostgreSQL's does once its columns aren't the compiler's. */
static bool sl_sqlite_same_shape(SlSqliteDb *db, int64_t id, sqlite3_stmt *stmt, const char *expected_columns) {
    if (!expected_columns[0]) return true;
    const int again = sqlite3_stmt_status(stmt, SQLITE_STMTSTATUS_REPREPARE, 0);
    if (again == db->reprepared[id]) return true;
    if (sl_sqlite_shape(stmt) != db->shapes[id]) {
        sl_sqlite_mismatch(db, expected_columns);
        return false;
    }
    db->reprepared[id] = again;
    return true;
}

/* Query `id`, prepared the first time this connection runs it, checked against what was compiled in, and with its parameters bound. NULL on failure, and the error
   fields say why. */
static sqlite3_stmt *sl_sqlite_bound(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    if (id >= db->prepared_size) {
        int64_t size = id + 16;
        db->prepared = realloc(db->prepared, (size_t)size * sizeof(sqlite3_stmt *));
        db->shapes = realloc(db->shapes, (size_t)size * sizeof(uint64_t));
        db->reprepared = realloc(db->reprepared, (size_t)size * sizeof(int));
        if (!db->prepared || !db->shapes || !db->reprepared) abort();
        memset(db->prepared + db->prepared_size, 0, (size_t)(size - db->prepared_size) * sizeof(sqlite3_stmt *));
        db->prepared_size = size;
    }
    if (!db->prepared[id]) {
        if (sqlite3_prepare_v3(db->conn, text, -1, SQLITE_PREPARE_PERSISTENT, &db->prepared[id], NULL) != SQLITE_OK) {
            sl_sqlite_note_error(db);
            return NULL;
        }
        db->shapes[id] = sl_sqlite_shape(db->prepared[id]);
        db->reprepared[id] = 0;
    }
    sqlite3_stmt *stmt = db->prepared[id];
    int columns = sqlite3_column_count(stmt);

    /* A statement with no columns expected might still give some, like a pragma, and they don't matter. Names aren't compared,
       because SQLite's name for an expression is its text, which isn't what the compiler calls it. */
    if (expected_columns[0]) {
        int expected = 1;
        for (const char *at = expected_columns; *at; at++) {
            if (*at == ',') expected++;
        }
        if (expected != columns) {
            sl_sqlite_mismatch(db, expected_columns);
            return NULL;
        }
    }

    int bindable = sqlite3_bind_parameter_count(stmt);
    for (int64_t i = 0; i < param_count && i < bindable; i++) {
        if (sl_sqlite_bind(stmt, (int)i + 1, db->params[i], kinds[i]) != SQLITE_OK) {
            sl_sqlite_note_error(db);
            sqlite3_clear_bindings(stmt);
            return NULL;
        }
    }
    return stmt;
}

/* Steps up to `most` rows into `rows`, and says what the last step was. */
static int sl_sqlite_step_into(sqlite3_stmt *stmt, SlSqliteRows *rows, int64_t most) {
    const int64_t columns = rows->columns;
    int step = SQLITE_ROW;
    while (rows->rows < most && (step = sqlite3_step(stmt)) == SQLITE_ROW) {
        if ((rows->rows + 1) * columns > rows->capacity) {
            rows->capacity = rows->capacity ? rows->capacity * 2 : columns * 16;
            rows->cells = realloc(rows->cells, (size_t)rows->capacity * sizeof(char *));
        }
        for (int c = 0; c < columns; c++) rows->cells[rows->rows * columns + c] = sl_sqlite_cell(stmt, c);
        rows->rows++;
    }
    return step;
}

/* A list of rows, as `insert ... values ${rows}` sends it. The generated code gives each row's values here, and the statement's text has one row's
   placeholders, at `at`. It runs as a statement of `SL_SQLITE_CHUNK` rows, made from that text and prepared once for each connection, as many
   times as that fits, and then a row at a time for the rest, all in a savepoint, so a failure leaves none of them. A number, a float and a bool
   are bound as themselves, with no text in between. Anything else comes as text, and is bound as its parameter's kind says, as a single
   parameter is. They nest, as a row's value can come from a query of its own on the same connection. */
#define SL_SQLITE_CHUNK 100

typedef union SlSqliteValue {
    int64_t i;
    double f;
    size_t text; /* where it starts in the list's `text` */
} SlSqliteValue;

typedef struct SlSqliteList {
    struct SlSqliteList *outer;
    int64_t first, width, at, cells, room;
    char *kinds;
    char *types; /* each cell's: i, f, t, or n for NULL */
    SlSqliteValue *values;
    char *text;
    size_t text_used, text_room;
} SlSqliteList;

static int sl_sqlite_bind_cell(sqlite3_stmt *stmt, int index, SlSqliteList *list, int64_t cell) {
    switch (list->types[cell]) {
    case 'i': return sqlite3_bind_int64(stmt, index, list->values[cell].i);
    case 'f': return sqlite3_bind_double(stmt, index, list->values[cell].f);
    case 'n': return sqlite3_bind_null(stmt, index);
    }
    const char *text = list->text + list->values[cell].text;
    const char kind = list->kinds[cell % list->width];
    /* It's there until the statement's bindings are cleared. */
    return kind == 't' ? sqlite3_bind_text(stmt, index, text, -1, SQLITE_STATIC) : sl_sqlite_bind(stmt, index, text, kind);
}

/* The statement of many rows for query `id`, with its other parameters bound, or NULL if it couldn't be prepared. Each row's placeholders are numbered after
   the query's own. */
static sqlite3_stmt *sl_sqlite_chunked(SlSqliteDb *db, int64_t id, const char *text, int64_t param_count, const char *kinds, SlSqliteList *list, int64_t chunk) {
    if (id >= db->chunked_size) {
        int64_t size = id + 16;
        db->chunked = realloc(db->chunked, (size_t)size * sizeof(sqlite3_stmt *));
        memset(db->chunked + db->chunked_size, 0, (size_t)(size - db->chunked_size) * sizeof(sqlite3_stmt *));
        db->chunked_size = size;
    }
    if (!db->chunked[id]) {
        /* The row's placeholders are `(?n, ?n, ...)`, with no brackets inside. */
        const char *after = strchr(text + list->at, ')') + 1;
        const size_t head = (size_t)list->at, tail = strlen(after);
        char *many = malloc(head + (size_t)(chunk * list->width) * 24 + tail + 1);
        memcpy(many, text, head);
        size_t used = head;
        for (int64_t r = 0; r < chunk; r++) {
            used += (size_t)sprintf(many + used, r ? ", (" : "(");
            for (int64_t c = 0; c < list->width; c++) used += (size_t)sprintf(many + used, "%s?%lld", c ? ", " : "", (long long)(param_count + r * list->width + c + 1));
            many[used++] = ')';
        }
        memcpy(many + used, after, tail + 1);
        const int prepared = sqlite3_prepare_v3(db->conn, many, -1, SQLITE_PREPARE_PERSISTENT, &db->chunked[id], NULL);
        free(many);
        if (prepared != SQLITE_OK) {
            sl_sqlite_note_error(db);
            return NULL;
        }
    }
    sqlite3_stmt *stmt = db->chunked[id];
    for (int64_t i = 0; i < param_count; i++) {
        if (i >= list->first && i < list->first + list->width) continue;
        if (sl_sqlite_bind(stmt, (int)i + 1, db->params[i], kinds[i]) != SQLITE_OK) {
            sl_sqlite_note_error(db);
            sqlite3_clear_bindings(stmt);
            return NULL;
        }
    }
    return stmt;
}

typedef struct SlSqliteListRun {
    SlSqliteDb *db;
    SlSqliteList *list;
    sqlite3_stmt *one, *many; /* a row at a time, and `chunk` rows at a time, or NULL */
    int64_t chunk, param_count;
    SlSqliteRows *rows;
} SlSqliteListRun;

/* All of a list's rows, in a savepoint of their own, which is the transaction if there isn't one. A failure is noted as it happens, since undoing the
   savepoint would forget it, and leaves nothing behind. It can be run again from the start, as when the lock was taken. */
static int sl_sqlite_list_steps(void *arg) {
    SlSqliteListRun *run = arg;
    SlSqliteDb *db = run->db;
    SlSqliteList *list = run->list;
    for (int64_t i = 0; i < run->rows->rows * run->rows->columns; i++) free(run->rows->cells[i]);
    run->rows->rows = 0;
    run->rows->affected = 0;
    int rc = sqlite3_exec(db->conn, "savepoint sl_rows", NULL, NULL, NULL);
    if (rc != SQLITE_OK) {
        sl_sqlite_note_error(db);
        return rc;
    }
    const int64_t width = list->width, count = list->cells / width;
    rc = SQLITE_DONE;
    for (int64_t done = 0; done < count;) {
        const bool whole = run->many && count - done >= run->chunk;
        sqlite3_stmt *stmt = whole ? run->many : run->one;
        const int64_t take = whole ? run->chunk : 1;
        const int base = whole ? (int)run->param_count + 1 : (int)list->first + 1;
        for (int64_t cell = 0; cell < take * width && rc == SQLITE_DONE; cell++) {
            if (sl_sqlite_bind_cell(stmt, base + (int)cell, list, done * width + cell) != SQLITE_OK) rc = SQLITE_ERROR;
        }
        if (rc == SQLITE_DONE) {
            const int64_t changes_before = sqlite3_total_changes64(db->conn);
            rc = sl_sqlite_step_into(stmt, run->rows, INT64_MAX);
            if (rc == SQLITE_DONE && sqlite3_total_changes64(db->conn) != changes_before) run->rows->affected += sqlite3_changes64(db->conn);
        }
        if (rc != SQLITE_DONE) sl_sqlite_note_error(db);
        sqlite3_reset(stmt);
        if (rc != SQLITE_DONE) break;
        done += take;
    }
    if (rc == SQLITE_DONE) {
        if (sqlite3_exec(db->conn, "release sl_rows", NULL, NULL, NULL) == SQLITE_OK) return SQLITE_DONE;
        /* A commit that couldn't be made. */
        rc = sqlite3_extended_errcode(db->conn);
        sl_sqlite_note_error(db);
    }
    /* An interrupted write has already rolled back the whole transaction, savepoint and all, which these then find gone. */
    sqlite3_exec(db->conn, "rollback to sl_rows", NULL, NULL, NULL);
    sqlite3_exec(db->conn, "release sl_rows", NULL, NULL, NULL);
    return rc;
}

static SlSqliteRows *sl_sqlite_run_list(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    SlSqliteList *list = db->list;
    sqlite3_stmt *one = sl_sqlite_bound(db, id, text, expected_columns, param_count, kinds);
    if (!one) {
        db->next_ms = 0;
        return NULL;
    }
    SlSqliteListRun run = {db, list, one, NULL, 0, param_count, NULL};
    const int64_t limit = sqlite3_limit(db->conn, SQLITE_LIMIT_VARIABLE_NUMBER, -1);
    run.chunk = (limit - param_count) / list->width;
    if (run.chunk > SL_SQLITE_CHUNK) run.chunk = SL_SQLITE_CHUNK;
    if (run.chunk > 1 && list->cells / list->width >= run.chunk) {
        run.many = sl_sqlite_chunked(db, id, text, param_count, kinds, list, run.chunk);
        if (!run.many) {
            sqlite3_clear_bindings(one);
            db->next_ms = 0;
            return NULL;
        }
    }
    run.rows = calloc(1, sizeof(SlSqliteRows));
    run.rows->columns = sqlite3_column_count(one);
    sl_sqlite_arm(db);
#ifdef SLOPPY_USES_TASKS
    /* Outside a transaction, the savepoint's end is a commit. */
    SlSqliteJob job = {db, NULL, run.rows, NULL, sl_sqlite_list_steps, &run, 0};
    bool noted = false;
    const int step = !sqlite3_get_autocommit(db->conn) ? sl_sqlite_list_steps(&run) : sl_sqlite_holds(db, one) ? sl_sqlite_then_commit(db, &job, &noted) : sl_sqlite_away_job(db, &job);
    const bool unwinding = sl_unwinding;
#else
    const int step = sl_sqlite_list_steps(&run);
    const bool unwinding = false;
#endif
    sl_sqlite_disarm(db);
    sqlite3_clear_bindings(one);
    if (run.many) sqlite3_clear_bindings(run.many);
    if (step != SQLITE_DONE || unwinding) {
        sl_sqlite_clear(run.rows);
        return NULL;
    }
    return run.rows;
}

/* `sl_sqlite_run` for a statement with a list of rows, which only a program that has one calls. */
static SlSqliteRows *sl_sqlite_run_rows(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    if (sl_sqlite_streaming(db)) {
        db->next_ms = 0;
        return NULL;
    }
    sl_sqlite_here(db);
    return sl_sqlite_run_list(db, id, text, expected_columns, param_count, kinds);
}

/* Runs query `id`, which is `stmt`, to its end. NULL means it failed, and the error fields say why. */
static SlSqliteRows *sl_sqlite_run_bound(SlSqliteDb *db, int64_t id, sqlite3_stmt *stmt, const char *expected_columns) {
    const int columns = sqlite3_column_count(stmt);
    SlSqliteRows *rows = calloc(1, sizeof(SlSqliteRows));
    rows->columns = columns;
    int64_t changes_before = sqlite3_total_changes64(db->conn);
    sl_sqlite_arm(db);
    bool noted = false;
#ifdef SLOPPY_USES_TASKS
    /* One that writes outside a transaction is its own commit. */
    SlSqliteJob job = {db, stmt, rows, NULL, NULL, NULL, 0};
    const int step = sqlite3_stmt_readonly(stmt) || !sqlite3_get_autocommit(db->conn) ? sl_sqlite_step_into(stmt, rows, INT64_MAX)
                     : sl_sqlite_holds(db, stmt)                                       ? sl_sqlite_then_commit(db, &job, &noted)
                                                                                       : sl_sqlite_away_job(db, &job);
#else
    const int step = sl_sqlite_step_into(stmt, rows, INT64_MAX);
#endif
    sl_sqlite_disarm(db);
#ifdef SLOPPY_USES_TASKS
    /* Cancelled while it waited, as leaving a scope cancels what's in it: no one will take the rows, and the caller is about to unwind. sl_pg_run_prepared does the same. */
    const bool unwinding = sl_unwinding;
#else
    const bool unwinding = false;
#endif
    if (!noted && !sl_sqlite_same_shape(db, id, stmt, expected_columns)) noted = true;
    if (step != SQLITE_DONE || unwinding || noted) {
        if (step != SQLITE_DONE && !noted) sl_sqlite_note_error(db);
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
        for (int64_t i = 0; i < rows->rows * columns; i++) free(rows->cells[i]);
        free(rows->cells);
        free(rows);
        return NULL;
    }
    /* `sqlite3_changes` keeps its old value through a statement that changes nothing, so make sure this one did. */
    if (sqlite3_total_changes64(db->conn) != changes_before) rows->affected = sqlite3_changes64(db->conn);
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    return rows;
}

/* NULL means it failed, and the error fields say why. */
static SlSqliteRows *sl_sqlite_run(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    if (sl_sqlite_streaming(db)) {
        db->next_ms = 0;
        return NULL;
    }
    sl_sqlite_here(db);
    sqlite3_stmt *stmt = sl_sqlite_bound(db, id, text, expected_columns, param_count, kinds);
    if (!stmt) {
        db->next_ms = 0;
        return NULL;
    }
    return sl_sqlite_run_bound(db, id, stmt, expected_columns);
}

static void sl_sqlite_clear(SlSqliteRows *rows) {
    for (int64_t i = 0; i < rows->rows * rows->columns; i++) free(rows->cells[i]);
    free(rows->cells);
    free(rows);
}

#ifdef SLOPPY_USES_TASKS
/* The rows a statement gave before it has to be started again. */
static void sl_sqlite_drop_rows(SlSqliteRows *rows) {
    for (int64_t i = 0; i < rows->rows * rows->columns; i++) free(rows->cells[i]);
    rows->rows = 0;
}
#endif

static int64_t sl_sqlite_rows(SlSqliteRows *rows) { return rows->rows; }
static int64_t sl_sqlite_affected(SlSqliteRows *rows) { return rows->affected; }
static const char *sl_sqlite_value(SlSqliteRows *rows, int64_t row, int64_t column) { return rows->cells[row * rows->columns + column]; }

/* A statement whose rows are stepped through `fetch` at a time, as they're asked for. It keeps the connection until it's read to the end or closed. 0 if it couldn't
   start, and the error fields say why. One that writes runs to its end right here, as its commit can fail, and nobody would hear of that from a stream that's let go
   of early. SQLite makes all of its changes before it gives the first row anyway, and keeps the rows until then. They're the first batch, whatever `fetch` is. */
static int64_t sl_sqlite_stream(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds, int64_t fetch) {
    sl_sqlite_here(db);
    sqlite3_stmt *stmt = sl_sqlite_streaming(db) ? NULL : sl_sqlite_bound(db, id, text, expected_columns, param_count, kinds);
    if (!stmt) {
        db->next_ms = 0;
        return 0;
    }
    db->stream_ran = !sqlite3_stmt_readonly(stmt);
    if (db->stream_ran) {
        SlSqliteRows *rows = sl_sqlite_run_bound(db, id, stmt, expected_columns);
        if (!rows) return 0;
        db->batch = rows;
        stmt = NULL;
    } else {
        /* Its timeout is for all of it, until it's read to the end or closed. */
        sl_sqlite_arm(db);
    }
    db->streaming = stmt;
    db->stream_id = id;
    db->stream_columns = expected_columns;
    db->fetch = fetch;
    db->stream_done = db->stream_ran;
    db->stream = ++db->streams;
    return db->stream;
}

/* A typed stream is over, and its statement is put back for the next time. */
static void sl_sqlite_stream_over(SlSqliteDb *db) {
    sl_sqlite_disarm(db);
    if (db->streaming) {
        sqlite3_reset(db->streaming);
        sqlite3_clear_bindings(db->streaming);
    }
    db->streaming = NULL;
    db->stream = 0;
    sl_db_reader_forget(&db->reader);
}

/* What `stream`'s `DbStream` holds, which its drop ends it with. */
static SlDbReader *sl_sqlite_stream_reader(SlSqliteDb *db, int64_t stream) {
    SlDbReader *reader = malloc(sizeof *reader);
    if (!reader) abort();
    *reader = (SlDbReader){stream && db->stream == stream ? db : NULL, stream};
    if (reader->db) db->reader = reader;
    return reader;
}

static void sl_sqlite_stream_close(SlSqliteDb *db, int64_t stream);

/* A `DbStream` was dropped before its stream ended: its statement is put back there and then, which doesn't wait. */
static void sl_sqlite_stream_drop(SlSqliteDb *db, int64_t stream) {
    db->reader = NULL;
    sl_sqlite_stream_close(db, stream);
}

/* How many rows are in the next batch, 0 once it's over, or -1 if it failed or isn't this connection's stream any more, as sl_pg_stream_next says. A stream
   of 0 is one that's over. */
static int64_t sl_sqlite_stream_next(SlSqliteDb *db, int64_t stream) {
#ifdef SLOPPY_USES_TASKS
    if (sl_sqlite_elsewhere(db)) return -1;
#endif
    if (!stream) return 0;
    if (db->stream != stream) {
        sl_sqlite_note(db, "SL003", "this stream was ended before it was read to the end, as when the pool it's from took its connection back or its transaction "
                                    "was undone, so its rows are gone: read it inside `use` or the transaction", NULL);
        return -1;
    }
    if (db->stream_ran) {
        db->stream_ran = false;
        if (db->batch->rows > 0) return db->batch->rows;
    }
    /* Only now, as the batch can be another stream's until here. */
    if (db->batch) sl_sqlite_clear(db->batch);
    db->batch = NULL;
    if (db->stream_done) {
        sl_sqlite_stream_over(db);
        return 0;
    }
    SlSqliteRows *rows = calloc(1, sizeof(SlSqliteRows));
    rows->columns = sqlite3_column_count(db->streaming);
    sl_sqlite_here(db);
#ifdef SLOPPY_USES_TASKS
    db->slice_ns = 0;
#endif
    const int step = sl_sqlite_step_into(db->streaming, rows, db->fetch);
    const bool same = sl_sqlite_same_shape(db, db->stream_id, db->streaming, db->stream_columns);
    if (!same || (step != SQLITE_ROW && step != SQLITE_DONE)) {
        if (same) sl_sqlite_note_error(db);
        sl_sqlite_clear(rows);
        sl_sqlite_stream_over(db);
        return -1;
    }
    if (step == SQLITE_DONE) db->stream_done = true;
    if (rows->rows == 0) {
        sl_sqlite_clear(rows);
        sl_sqlite_stream_over(db);
        return 0;
    }
    db->batch = rows;
    return rows->rows;
}

static const char *sl_sqlite_stream_value(SlSqliteDb *db, int64_t row, int64_t column) { return db->batch->cells[row * db->batch->columns + column]; }

/* Ends stream `stream` if it's still going, or whichever one is if `stream` is 0. Its remaining rows are never stepped to. */
static void sl_sqlite_stream_close(SlSqliteDb *db, int64_t stream) {
#ifdef SLOPPY_USES_TASKS
    if (db->parked) return;
#endif
    if (!db->stream || (stream && db->stream != stream)) return;
    /* A query of `import std/dynamicsql`'s ends itself, and knows it has. */
    if (db->holder) {
        db->end_holder(db->holder, false);
        return;
    }
    if (db->batch) sl_sqlite_clear(db->batch);
    db->batch = NULL;
    sl_sqlite_stream_over(db);
}

static bool sl_sqlite_healthy(SlSqliteDb *db) { return !db->stream; }
static bool sl_sqlite_ping(SlSqliteDb *db) {
    (void)db;
    return true;
}

/* `check()`: reading the schema is the least that asks the file anything. It has `ms` both to run and to wait for another connection's lock. */
static bool sl_sqlite_check(SlSqliteDb *db, int64_t ms) {
    if (sl_sqlite_streaming(db)) return false;
    const int64_t lock_ms = db->lock_ms;
    if (ms < lock_ms) sl_sqlite_lock_timeout(db, ms);
    db->next_ms = ms;
    const bool ok = sl_sqlite_exec(db, "select 1 from sqlite_master limit 1");
    if (ms < lock_ms) sl_sqlite_lock_timeout(db, lock_ms);
    return ok;
}

/* A connection another process opened before a fork belongs to that process, and SQLite says one mustn't be carried across. So nothing's closed: what's left of it
   stays until the process ends, and its release frees the rest. */
static void sl_sqlite_abandon(SlSqliteDb *db) {
    if (db->batch) sl_sqlite_clear(db->batch);
    db->batch = NULL;
    db->conn = NULL;
}

/* How far `db.migrate()` had got before it kept `sloppy_migrations`, back when it counted in the file's own `user_version`. */
static int64_t sl_sqlite_user_version(SlSqliteDb *db) {
    sqlite3_stmt *stmt;
    int64_t version = 0;
    sl_sqlite_here(db);
    if (sqlite3_prepare_v2(db->conn, "pragma user_version", -1, &stmt, NULL) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) version = sqlite3_column_int64(stmt, 0);
    sqlite3_finalize(stmt);
    return version;
}

/* `db.migrate()`'s record of what each package has applied, in a transaction it has begun, which on SQLite already holds the write lock. */
static bool sl_sqlite_ledger_open(SlSqliteDb *db) {
    return sl_sqlite_exec(db, "create table if not exists sloppy_migrations (package text not null, database text not null, number integer not null, "
                              "checksum text not null, applied_at text not null default (strftime('%Y-%m-%dT%H:%M:%fZ')), primary key (package, database, number))");
}

/* The checksums of what's been applied, in order, one to a line, or NULL if they couldn't be read. */
static const char *sl_sqlite_ledger_read(SlSqliteDb *db, const char *package, const char *database) {
    static _Thread_local char *out;
    if (sl_sqlite_streaming(db)) return NULL;
    sl_sqlite_here(db);
    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(db->conn, "select checksum from sloppy_migrations where package = ?1 and database = ?2 order by number", -1, &stmt, NULL) != SQLITE_OK) {
        sl_sqlite_note_error(db);
        return NULL;
    }
    sqlite3_bind_text(stmt, 1, package, -1, SQLITE_STATIC);
    sqlite3_bind_text(stmt, 2, database, -1, SQLITE_STATIC);
    size_t length = 0, capacity = 64;
    free(out);
    out = malloc(capacity);
    out[0] = 0;
    int step;
    while ((step = sqlite3_step(stmt)) == SQLITE_ROW) {
        const char *checksum = (const char *)sqlite3_column_text(stmt, 0);
        size_t more = strlen(checksum ? checksum : "") + 2;
        if (length + more > capacity) {
            capacity = (length + more) * 2;
            out = realloc(out, capacity);
        }
        length += (size_t)sprintf(out + length, "%s%s", length ? "\n" : "", checksum ? checksum : "");
    }
    if (step != SQLITE_DONE) {
        sl_sqlite_note_error(db);
        sqlite3_finalize(stmt);
        return NULL;
    }
    sqlite3_finalize(stmt);
    return out;
}

/* One migration, and the row that says it's been applied, in the transaction `sl_sqlite_ledger_open` was given. */
static bool sl_sqlite_ledger_apply(SlSqliteDb *db, const char *package, const char *database, int64_t number, const char *checksum, const char *script) {
    if (!sl_sqlite_exec(db, script)) return false;
    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(db->conn, "insert into sloppy_migrations (package, database, number, checksum) values (?1, ?2, ?3, ?4)", -1, &stmt, NULL) != SQLITE_OK) {
        sl_sqlite_note_error(db);
        return false;
    }
    sqlite3_bind_text(stmt, 1, package, -1, SQLITE_STATIC);
    sqlite3_bind_text(stmt, 2, database, -1, SQLITE_STATIC);
    sqlite3_bind_int64(stmt, 3, number);
    sqlite3_bind_text(stmt, 4, checksum, -1, SQLITE_STATIC);
    const bool ok = sqlite3_step(stmt) == SQLITE_DONE;
    if (!ok) sl_sqlite_note_error(db);
    sqlite3_finalize(stmt);
    return ok;
}

/* A string as JSON, for sending many rows as one parameter. */
static const char *sl_sqlite_json_quote(const char *text) {
    static _Thread_local char *quoted;
    free(quoted);
    quoted = malloc(strlen(text) * 6 + 3);
    char *out = quoted;
    *out++ = '"';
    for (const unsigned char *at = (const unsigned char *)text; *at; at++) {
        if (*at == '"' || *at == '\\') {
            *out++ = '\\';
            *out++ = (char)*at;
        } else if (*at < 0x20) {
            out += sprintf(out, "\\u%04x", *at);
        } else {
            *out++ = (char)*at;
        }
    }
    *out++ = '"';
    *out = 0;
    return quoted;
}

/* Starts a list of `count` rows whose values go in the parameters from `first` on, bound as the letters of `kinds` say, with one row's placeholders at
   `at` in the statement's text. See sl_sqlite_run_list. */
static void sl_sqlite_rows_begin(SlSqliteDb *db, int64_t first, const char *kinds, int64_t count, int64_t at) {
    SlSqliteList *list = calloc(1, sizeof(SlSqliteList));
    if (!list) abort();
    list->outer = db->list;
    db->list = list;
    list->first = first;
    list->width = (int64_t)strlen(kinds);
    list->at = at;
    list->kinds = strdup(kinds);
    list->room = count * list->width + 1;
    list->types = malloc((size_t)list->room);
    list->values = malloc((size_t)list->room * sizeof(SlSqliteValue));
    if (!list->kinds || !list->types || !list->values) abort();
}

static void sl_sqlite_put_cell(SlSqliteDb *db, char type, SlSqliteValue value) {
    SlSqliteList *list = db->list;
    if (list->cells == list->room) {
        list->room = list->room * 2 + 16;
        list->types = realloc(list->types, (size_t)list->room);
        list->values = realloc(list->values, (size_t)list->room * sizeof(SlSqliteValue));
        if (!list->types || !list->values) abort();
    }
    list->types[list->cells] = type;
    list->values[list->cells++] = value;
}

static void sl_sqlite_cell_int(SlSqliteDb *db, int64_t value) { sl_sqlite_put_cell(db, 'i', (SlSqliteValue){.i = value}); }
static void sl_sqlite_cell_float(SlSqliteDb *db, double value) { sl_sqlite_put_cell(db, 'f', (SlSqliteValue){.f = value}); }
static void sl_sqlite_cell_bool(SlSqliteDb *db, bool value) { sl_sqlite_put_cell(db, 'i', (SlSqliteValue){.i = value}); }
static void sl_sqlite_cell_null(SlSqliteDb *db) { sl_sqlite_put_cell(db, 'n', (SlSqliteValue){.i = 0}); }

static void sl_sqlite_cell_text(SlSqliteDb *db, const char *text) {
    SlSqliteList *list = db->list;
    const size_t length = strlen(text) + 1;
    if (list->text_used + length > list->text_room) {
        list->text_room = list->text_room * 2 + length + 256;
        list->text = realloc(list->text, list->text_room);
        if (!list->text) abort();
    }
    memcpy(list->text + list->text_used, text, length);
    sl_sqlite_put_cell(db, 't', (SlSqliteValue){.text = list->text_used});
    list->text_used += length;
}

/* The rows are bound as the statement runs, so there's nothing to finish here. */
static void sl_sqlite_rows_end(SlSqliteDb *db) { (void)db; }

/* After the statement, or a failure on the way to it. The generated code defers this, so a list never outlives its statement. */
static void sl_sqlite_rows_done(SlSqliteDb *db) {
    SlSqliteList *list = db->list;
    if (!list) return;
    db->list = list->outer;
    free(list->kinds);
    free(list->types);
    free(list->values);
    free(list->text);
    free(list);
}

#ifdef SLOPPY_USES_NOTIFY

/* What `import std/notify` keeps on SQLite, which has no LISTEN: what a transaction has published waits beside its connection until the commit, and then goes
   to every hub in the process. Only what's compiled with `SLOPPY_USES_NOTIFY`, for a program that imports it, has any of this, its globals
   included, which are `weak` as `sl_sqlite_open_failure` is. */
#include <pthread.h>

/* What one connection's open transaction has published, in order, each a channel, a 0, a payload and a 0. It's kept by the connection's address and not in
   it, so a connection is the same size in every program. `slots` finds one that's the same as another without reading them all: each is 0 or one more than
   where a note is in `notes`, found from the note's hash, and there are always at least twice as many as notes. Nothing's left here once the outermost
   transaction has ended. */
typedef struct SlSqlitePending {
    void *db;
    char **notes;
    size_t *sizes;
    uint64_t *hashes;
    int64_t *slots;
    int64_t count, room, slot_room;
    struct SlSqlitePending *next;
} SlSqlitePending;

__attribute__((weak)) pthread_mutex_t sl_sqlite_notify_lock = PTHREAD_MUTEX_INITIALIZER;
__attribute__((weak)) SlSqlitePending *sl_sqlite_pending;

#ifdef SLOPPY_USES_TASKS
/* A hub's place on the process's bus: a channel of notes, which any thread puts into and the hub's task waits on. A NULL in it is only a wake. `lost` says a
   note didn't fit, or the task that committed it was stopped before it could hand it over. */
typedef struct SlSqlitePort {
    int64_t id;
    pid_t pid;
    SlChan *notes;
    bool lost;
    struct SlSqlitePort *next;
} SlSqlitePort;

#define SL_SQLITE_PORT_ROOM 16384

__attribute__((weak)) SlSqlitePort *sl_sqlite_ports;
__attribute__((weak)) int64_t sl_sqlite_port_ids;
__attribute__((weak)) _Thread_local char *sl_sqlite_heard;

static void sl_sqlite_port_drop(SlObj *o) {
    char *note;
    while (sl_chan_pop((SlChan *)o, &note)) free(note);
}

/* Hands a copy of `note` to each hub of this process. It doesn't wait, so it can run where a transaction has just committed. It's a task that calls it, as
   a channel is a task's to put into. */
static void sl_sqlite_notify_post(const char *note, size_t size) {
    const pid_t pid = getpid();
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    for (SlSqlitePort *port = sl_sqlite_ports; port; port = port->next) {
        if (port->pid != pid) continue;
        char *copy = malloc(size);
        if (!copy) abort();
        memcpy(copy, note, size);
        if (!sl_chan_try_send(port->notes, &copy)) {
            free(copy);
            port->lost = true;
        }
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}

/* A new place on the bus, for a hub, and its number. What's published from now on waits in it. */
static int64_t sl_sqlite_notify_join(void) {
    SlSqlitePort *port = calloc(1, sizeof *port);
    if (!port) abort();
    port->pid = getpid();
    port->notes = sl_chan_new(SL_SQLITE_PORT_ROOM, sizeof(char *), sl_sqlite_port_drop);
    /* Nothing else has seen it yet, so an ordinary write will do, as `sl_share_add` says. From here on any thread can put into it. A simulated test has
       one thread, and its clock stands still while a task waits on a shared channel, which a hub always would. */
#ifndef SL_SIM
    port->notes->h.flags |= SL_SHARED;
#endif
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    port->id = ++sl_sqlite_port_ids;
    port->next = sl_sqlite_ports;
    sl_sqlite_ports = port;
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    return port->id;
}

static SlSqlitePort *sl_sqlite_port(int64_t id) {
    for (SlSqlitePort *port = sl_sqlite_ports; port; port = port->next) {
        if (port->id == id && port->pid == getpid()) return port;
    }
    return NULL;
}

/* The hub is done with it. Its own task calls this, so nothing is waiting on the channel. */
static void sl_sqlite_notify_leave(int64_t id) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePort *found = NULL;
    for (SlSqlitePort **at = &sl_sqlite_ports; *at; at = &(*at)->next) {
        if ((*at)->id != id || (*at)->pid != getpid()) continue;
        found = *at;
        *at = found->next;
        break;
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    if (!found) return;
    sl_release(&found->notes->h);
    free(found);
    free(sl_sqlite_heard);
    sl_sqlite_heard = NULL;
}

/* Waits for a note, for at most `ms`. 1 with one to read, 0 if the time ran out or `sl_sqlite_notify_nudge` woke it, 3 if some were lost since it was last
   asked, and -2 if the task was stopped. */
static int64_t sl_sqlite_notify_wait(int64_t id, int64_t ms) {
    free(sl_sqlite_heard);
    sl_sqlite_heard = NULL;
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePort *port = sl_sqlite_port(id);
    const bool lost = port && port->lost;
    if (port) port->lost = false;
    SlChan *notes = port ? port->notes : NULL;
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    if (!notes) return -2;
    if (lost) return 3;
    char *note = NULL;
    if (!sl_chan_recv_within(notes, &note, ms <= 0 ? 0 : ms > INT64_MAX / 1000000 ? INT64_MAX : ms * 1000000)) return sl_unwinding ? -2 : 0;
    if (!note) return 0;
    /* Another hub of this thread may have heard one while this was parked. */
    free(sl_sqlite_heard);
    sl_sqlite_heard = note;
    return 1;
}

static const char *sl_sqlite_notify_channel(void) { return sl_sqlite_heard ? sl_sqlite_heard : ""; }
static const char *sl_sqlite_notify_payload(void) { return sl_sqlite_heard ? sl_sqlite_heard + strlen(sl_sqlite_heard) + 1 : ""; }

/* From any thread: the hub waiting in `sl_sqlite_notify_wait` returns 0. A channel that's full needs no wake, as its hub has notes to come back for. */
static void sl_sqlite_notify_nudge(int64_t id) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePort *port = sl_sqlite_port(id);
    char *none = NULL;
    if (port) (void)sl_chan_try_send(port->notes, &none);
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}

static int64_t sl_sqlite_notify_pid(void) { return (int64_t)getpid(); }
#else
/* A program without tasks has no hub to hear it. */
static void sl_sqlite_notify_post(const char *note, size_t size) {
    (void)note;
    (void)size;
}
#endif

/* `db`'s list, or NULL. Called with the lock held. */
static SlSqlitePending *sl_sqlite_pending_of(void *db) {
    for (SlSqlitePending *p = sl_sqlite_pending; p; p = p->next) {
        if (p->db == db) return p;
    }
    return NULL;
}

static uint64_t sl_sqlite_note_hash(const char *note, size_t size) {
    uint64_t hash = 1469598103934665603ull;
    for (size_t i = 0; i < size; i++) hash = (hash ^ (unsigned char)note[i]) * 1099511628211ull;
    return hash;
}

/* Where in `slots` the note at `index` is, or with -1 one the same as `note`, or the empty slot where the search for either ended. */
static int64_t sl_sqlite_pending_slot(const SlSqlitePending *p, int64_t index, const char *note, size_t size, uint64_t hash) {
    int64_t at = (int64_t)(hash & (uint64_t)(p->slot_room - 1));
    for (;; at = (at + 1) & (p->slot_room - 1)) {
        const int64_t held = p->slots[at] - 1;
        if (held < 0 || held == index) return at;
        if (index < 0 && p->hashes[held] == hash && p->sizes[held] == size && memcmp(p->notes[held], note, size) == 0) return at;
    }
}

/* Room for one more note, and twice that in `slots`, which are filled again in the order the notes came. */
static void sl_sqlite_pending_grow(SlSqlitePending *p) {
    if (p->count < p->room) return;
    p->room = p->room ? p->room * 2 : 8;
    p->slot_room = p->room * 2;
    p->notes = realloc(p->notes, (size_t)p->room * sizeof *p->notes);
    p->sizes = realloc(p->sizes, (size_t)p->room * sizeof *p->sizes);
    p->hashes = realloc(p->hashes, (size_t)p->room * sizeof *p->hashes);
    free(p->slots);
    p->slots = calloc((size_t)p->slot_room, sizeof *p->slots);
    if (!p->notes || !p->sizes || !p->hashes || !p->slots) abort();
    for (int64_t i = 0; i < p->count; i++) p->slots[sl_sqlite_pending_slot(p, i, NULL, 0, p->hashes[i])] = i + 1;
}

/* Takes the list out of the lists, and frees it but for its notes. Called with the lock held. */
static void sl_sqlite_pending_free(SlSqlitePending *p) {
    for (SlSqlitePending **at = &sl_sqlite_pending; *at; at = &(*at)->next) {
        if (*at != p) continue;
        *at = p->next;
        break;
    }
    free(p->notes);
    free(p->sizes);
    free(p->hashes);
    free(p->slots);
    free(p);
}

/* Takes out what `db`'s list has from `mark` on, and the list with it once it's empty. The newest goes first: nothing was put in after it, so no other
   note's place in `slots` was found by passing over its own, and that can be emptied. Called with the lock held. */
static void sl_sqlite_pending_cut(SlSqlitePending *p, int64_t mark) {
    while (p->count > mark) {
        const int64_t last = p->count - 1;
        p->slots[sl_sqlite_pending_slot(p, last, NULL, 0, p->hashes[last])] = 0;
        free(p->notes[last]);
        p->count = last;
    }
    if (p->count == 0) sl_sqlite_pending_free(p);
}

/* SQLite calls this when a transaction is rolled back, whoever began it and however it ended, a connection closing among them: what it published goes
   with it. It can run on the thread a commit waits for the disk on, so it touches nothing a task has. */
static void sl_sqlite_notify_undone(void *db) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    if (p) sl_sqlite_pending_cut(p, 0);
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}

/* The transaction has committed: everything waiting is handed over, in the order it was published. */
static void sl_sqlite_notify_flush(SlSqliteDb *db) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    char **notes = p ? p->notes : NULL;
    size_t *sizes = p ? p->sizes : NULL;
    const int64_t count = p ? p->count : 0;
    if (p) {
        p->notes = NULL;
        p->sizes = NULL;
        sl_sqlite_pending_free(p);
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    for (int64_t i = 0; i < count; i++) {
        sl_sqlite_notify_post(notes[i], sizes[i]);
        free(notes[i]);
    }
    free(notes);
    free(sizes);
}

/* SQLite calls this as each statement on the connection ends. With notes waiting and no transaction open, that statement was the commit, since a rollback
   would have taken them, so this is where a transaction begun by hand, as text through `import std/dynamicsql`, hands its notes over. A commit to a
   file ends on the thread that waits for the disk, which can't put into a channel, so `sl_sqlite_notify_flush` follows it on its task: `db.transaction`
   calls it, and `sl_sqlite_notify_came_back` does after a commit by hand. */
static int sl_sqlite_notify_ended(unsigned kind, void *arg, void *statement, void *elapsed) {
    (void)kind;
    (void)statement;
    (void)elapsed;
    SlSqliteDb *db = arg;
    if (!sqlite3_get_autocommit(db->conn)) return 0;
#ifdef SLOPPY_USES_TASKS
    if (db->where == SL_SQLITE_AWAY) return 0;
#endif
    sl_sqlite_notify_flush(db);
    return 0;
}

#ifdef SLOPPY_USES_TASKS
static void sl_sqlite_notify_came_back(SlSqliteDb *db) {
    if (sqlite3_get_autocommit(db->conn)) sl_sqlite_notify_flush(db);
}
#endif

/* `publish`: outside a transaction the statement is its own commit, so it's handed over now. Inside one it waits for the commit, and one the same as
   another the transaction has waiting is left out, as PostgreSQL folds them. The first in a transaction asks SQLite to say how the transaction ends.
   False is a `Db` that's been closed, which is the caller's to panic about: a library's call isn't checked for one as a program's is. */
static bool sl_sqlite_notify_publish(SlSqliteDb *db, const char *channel, const char *payload) {
    if (!db) return false;
    const size_t named = strlen(channel) + 1, size = named + strlen(payload) + 1;
    char *note = malloc(size);
    if (!note) abort();
    memcpy(note, channel, named);
    memcpy(note + named, payload, size - named);
    if (sqlite3_get_autocommit(db->conn)) {
        sl_sqlite_notify_post(note, size);
        free(note);
        return true;
    }
    const uint64_t hash = sl_sqlite_note_hash(note, size);
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    if (!p) {
        /* Not under the lock, as SQLite takes the connection's own, which it holds when it calls back. Only this task has the connection. */
        pthread_mutex_unlock(&sl_sqlite_notify_lock);
        sqlite3_rollback_hook(db->conn, sl_sqlite_notify_undone, db);
        sqlite3_trace_v2(db->conn, SQLITE_TRACE_PROFILE, sl_sqlite_notify_ended, db);
#ifdef SLOPPY_USES_TASKS
        db->came_back = sl_sqlite_notify_came_back;
#endif
        p = calloc(1, sizeof *p);
        if (!p) abort();
        p->db = db;
        pthread_mutex_lock(&sl_sqlite_notify_lock);
        p->next = sl_sqlite_pending;
        sl_sqlite_pending = p;
    }
    sl_sqlite_pending_grow(p);
    const int64_t at = sl_sqlite_pending_slot(p, -1, note, size, hash);
    if (p->slots[at]) {
        free(note);
    } else {
        p->slots[at] = p->count + 1;
        p->notes[p->count] = note;
        p->sizes[p->count] = size;
        p->hashes[p->count++] = hash;
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    return true;
}

/* How many are waiting, which is where a savepoint that's rolled back cuts the list back to. */
static int64_t sl_sqlite_notify_mark(SlSqliteDb *db) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    const int64_t count = p ? p->count : 0;
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    return count;
}

/* A savepoint was undone, which SQLite doesn't say: what was published since `mark` goes with it. */
static void sl_sqlite_notify_cut(SlSqliteDb *db, int64_t mark) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    if (p) sl_sqlite_pending_cut(p, mark < 0 ? 0 : mark);
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}

#endif

#endif
