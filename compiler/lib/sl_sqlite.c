/* SQLite for generated code, which has the same functions for PostgreSQL.

   Each query in a program has a number, and is prepared the first time a connection runs it. SQLite has no types of
   its own to send, so a parameter's text is bound as the type the compiler worked out, and results are read into the
   same text forms PostgreSQL gives. Bad text in a column of a table that isn't STRICT is a decode error, later.

   A database call doesn't hold up the program's other tasks. A statement runs on the task that called it and gives way every millisecond from SQLite's progress
   handler. A quick one costs nothing more, and a slow one is just another task, which leaving a scope or `withTimeout` stops like any. Waiting for another
   connection's lock is a sleep, which lets the task holding the lock get on and release it. Only what ends in an fsync is a call that can be made on another
   thread: a commit, and a statement that writes outside a transaction and can't be put in one. All of them wait by sloppy.h's functions for that, which hold the
   thread in a program without tasks, so nothing here asks which kind it's in. A statement that's over within a millisecond and waits for no disk calls none. */
#include "sl_sqlite_own.h"

/* For size, as nearly all the time of a statement is SQLite's own, and a program with a database has most of this. */
#pragma clang attribute push(__attribute__((minsize)), apply_to = function)

#define SL_SQLITE_SLICE_NS 1000000ull

/* In sl_sqlite_decimal.c, which only a program whose schema has a decimal column links. */
#pragma weak sl_sqlite_decimal_open
int sl_sqlite_decimal_open(sqlite3 *db);

static void sl_db_reader_forget(SlDbReader **reader) {
    if (*reader) (*reader)->db = NULL;
    *reader = NULL;
}

static _Thread_local char *sl_sqlite_open_failure;

static void sl_sqlite_note(SlSqliteDb *db, const char *state, const char *message, const char *constraint) {
    snprintf(db->state, sizeof db->state, "%s", state ? state : "");
    free(db->message);
    free(db->constraint);
    db->message = strdup(message ? message : "");
    db->constraint = strdup(constraint ? constraint : "");
}

/* Constraint errors use PostgreSQL's codes, since generated code is the same for both. The rest are SQLite's own. */
void sl_sqlite_note_error(SlSqliteDb *db) {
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

uint64_t sl_sqlite_now_ns(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
}

/* Every thousand steps of a statement. The first time only notes when, so a statement that's over before the second never gives way. */
static int sl_sqlite_progress(void *arg) {
    SlSqliteDb *db = arg;
    const uint64_t now = sl_sqlite_now_ns();
    if (db->deadline_ns && now >= db->deadline_ns) {
        db->timed_out = true;
        return 1;
    }
    if (db->away) return 0;
    if (!db->slice_ns) {
        db->slice_ns = now;
    } else if (now - db->slice_ns >= SL_SQLITE_SLICE_NS) {
        db->parked = true;
        const bool goes_on = sl_wait_turn();
        db->parked = false;
        if (!goes_on) {
            db->stopped = true;
            return 1;
        }
        db->slice_ns = sl_sqlite_now_ns();
    }
    return 0;
}

/* Another connection has the lock. On its task that's a sleep, which lets the others run, one of which may hold it. In a call that `sl_sqlite_away` made it gives
   up at once, for that to sleep on the task and try again: a pool thread that waited would be one fewer for the lock's holder to commit on. */
static int sl_sqlite_busy(void *arg, int tries) {
    SlSqliteDb *db = arg;
    const uint64_t now = sl_sqlite_now_ns();
    if (tries == 0) db->busy_since = now;
    const int64_t left = db->lock_ms - (int64_t)((now - db->busy_since) / 1000000);
    if (db->away || left <= 0) return 0;
    const int64_t most = tries < 12 ? tries + 1 : 12, ms = left < most ? left : most;
    db->parked = true;
    const bool goes_on = sl_wait_ns(ms * 1000000);
    db->parked = false;
    if (!goes_on) db->stopped = true;
    return goes_on;
}

void sl_sqlite_lock_timeout(SlSqliteDb *db, int64_t ms) { db->lock_ms = ms; }

/* A statement's timeout is its own, then its transaction's, then its connection's. Nothing's watched until one has been asked for. */
void sl_sqlite_arm(SlSqliteDb *db) {
    const int64_t ms = db->next_ms ? db->next_ms : db->tx_statement_ms ? db->tx_statement_ms : db->statement_ms;
    db->next_ms = 0;
    db->timed_out = false;
    db->stopped = false;
    db->deadline_ns = ms ? sl_sqlite_now_ns() + (uint64_t)ms * 1000000ull : 0;
    db->slice_ns = 0;
    if (ms && !db->watching) {
        sqlite3_progress_handler(db->conn, 1000, sl_sqlite_progress, db);
        db->watching = true;
    }
}

void sl_sqlite_disarm(SlSqliteDb *db) { db->deadline_ns = 0; }

void sl_sqlite_deadline(SlSqliteDb *db, int64_t ms) { db->next_ms = ms; }

/* A file goes into WAL mode, where readers don't keep a writer waiting, nor a writer them, and with `synchronous = normal` a commit doesn't wait for the disk: the
   last commits before a power cut can be lost, and the file is never left broken. The mode stays with the file, which has `-wal` and `-shm` beside it while it's
   open. Not in memory, nor for a file that can only be read. A file system that can't share memory between processes can't have it, and SQLite keeps the journal
   it had, as it does when another connection is writing as this one opens; why is kept, for a lock error to say. */
static void sl_sqlite_wal(SlSqliteDb *db) {
    const char *file = sqlite3_db_filename(db->conn, "main");
    if (!file || !*file || sqlite3_db_readonly(db->conn, "main") == 1) return;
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

SlSqliteDb *sl_sqlite_open(const char *path, int64_t statement_ms, int64_t lock_ms, bool wal) {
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
    if (sl_sqlite_decimal_open && sl_sqlite_decimal_open(conn) != SQLITE_OK) {
        free(sl_sqlite_open_failure);
        sl_sqlite_open_failure = strdup(sqlite3_errmsg(conn));
        sqlite3_close(conn);
        return NULL;
    }
    SlSqliteDb *db = calloc(1, sizeof(SlSqliteDb));
    db->engine = 's';
    db->conn = conn;
    /* A second process shouldn't be an immediate error. */
    sl_sqlite_lock_timeout(db, lock_ms);
    const char *file = sqlite3_db_filename(conn, "main");
    db->on_disk = file && *file;
    sqlite3_busy_handler(conn, sl_sqlite_busy, db);
    sqlite3_progress_handler(conn, 1000, sl_sqlite_progress, db);
    db->watching = true;
    db->statement_ms = statement_ms;
    db->busy_before = -1;
    db->pid = getpid();
    if (wal) sl_sqlite_wal(db);
    return db;
}

const char *sl_sqlite_open_error(void) { return sl_sqlite_open_failure ? sl_sqlite_open_failure : ""; }

/* Called by a `Db`'s last release as well as `close`, so it never waits: closing rolls back a transaction that's still open, and a stream's statement is finalized
   with the others. One a forked worker inherited is its parent's, so it's only freed there, as `sl_sqlite_abandon` says. */
void sl_sqlite_close(SlSqliteDb *db) {
    /* A query still holding it finalizes its statement, without which SQLite couldn't close all the way, and forgets this connection. */
    if (db->holder) db->end_holder(db->holder, true);
    sl_db_reader_forget(&db->reader);
    if (db->batch) sl_sqlite_clear(db->batch);
    if (db->conn && db->pid == getpid()) {
        for (int64_t i = 0; i < db->prepared_size; i++) sqlite3_finalize(db->prepared[i]);
        for (int64_t i = 0; i < db->chunked_size; i++) sqlite3_finalize(db->chunked[i]);
        sqlite3_finalize(db->begin);
        sqlite3_finalize(db->commit);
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

const char *sl_sqlite_error_state(SlSqliteDb *db) { return db->state; }
const char *sl_sqlite_error_message(SlSqliteDb *db) { return db->message ? db->message : ""; }
const char *sl_sqlite_error_constraint(SlSqliteDb *db) { return db->constraint ? db->constraint : ""; }

void sl_sqlite_param(SlSqliteDb *db, int64_t index, const char *value) {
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

/* A statement that's given way is still inside SQLite, on its task's stack, and nothing else may touch its connection until it's back. The compiler already ensures that: a `Db`
   can change, so no task can capture one, a `Channel` can't carry one, an `Atom` can't hold one, and a `Pool` lends each to one task at a time. So this only happens with a
   connection C has passed along behind the compiler's back, and it's refused, as libpq refuses a second statement on a connection still waiting for its first. */
static bool sl_sqlite_elsewhere(SlSqliteDb *db) {
    if (!db->parked) return false;
    sl_sqlite_note(db, "SL004", "another task is in the middle of a statement on this connection, and a connection runs one at a time", NULL);
    return true;
}

/* A stream keeps its statement going until it's read to the end or closed. A connection runs one at a time, as on PostgreSQL, where it must. */
bool sl_sqlite_streaming(SlSqliteDb *db) {
    if (sl_sqlite_elsewhere(db)) return true;
    if (!db->stream) return false;
    sl_sqlite_note(db, "SL003", "a stream on this connection hasn't been read to the end or closed, and a connection runs one statement at a time", NULL);
    return true;
}

/* What has no parameters and no rows: a transaction's own words, or a script of several statements. With no `text`, it commits the open transaction. */
static bool sl_sqlite_exec(SlSqliteDb *db, const char *text) {
    if (sl_sqlite_streaming(db)) return false;
    sl_sqlite_arm(db);
    const bool ok = (text ? sqlite3_exec(db->conn, text, NULL, NULL, NULL) : sl_sqlite_commit_now(db)) == SQLITE_OK;
    if (!ok) sl_sqlite_note_error(db);
    sl_sqlite_disarm(db);
    return ok;
}

typedef struct SlSqliteJob {
    int (*run)(void *);
    void *arg;
    int result;
} SlSqliteJob;

static void sl_sqlite_job(void *arg) {
    SlSqliteJob *job = arg;
    job->result = job->run(job->arg);
}

/* What waits for the disk, in a call that lets the other tasks run. A connection is only ever on one thread at a time, which is all SQLite asks; if SQLite was
   built without threads, it stays on this one. Once it's running, only its own timeout can stop it. A lock it finds taken is waited for here, between tries, so
   `run` has to start again from nothing each time. */
int sl_sqlite_away(SlSqliteDb *db, int (*run)(void *), void *arg) {
    if (!db->on_disk || !sqlite3_threadsafe()) return run(arg);
    SlSqliteJob job = {run, arg, SQLITE_OK};
    const uint64_t began = sl_sqlite_now_ns();
    db->parked = true;
    for (int tries = 0;; tries++) {
        db->away = true;
        if (!sl_wait_call(sl_sqlite_job, &job)) db->stopped = true;
        db->away = false;
        if (job.result != SQLITE_BUSY || db->stopped || (int64_t)((sl_sqlite_now_ns() - began) / 1000000) >= db->lock_ms) break;
        if (!sl_wait_ns((tries < 12 ? tries + 1 : 12) * 1000000ll)) {
            db->stopped = true;
            break;
        }
    }
    db->parked = false;
    return job.result;
}

/* Whether a write outside a transaction runs as `sl_sqlite_then_commit` does: one to a file, of a statement a transaction can hold. VACUUM, ATTACH, DETACH and a
   PRAGMA that changes the journal can't be in one, so they run to their end by `sl_sqlite_away`. */
static bool sl_sqlite_holds(SlSqliteDb *db, sqlite3_stmt *stmt) {
    if (!db->on_disk || !sqlite3_threadsafe()) return false;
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
    static const char VERBS[][8] = {"insert", "replace", "update", "delete", "create", "drop", "alter", "with"};
    for (size_t i = 0; i < sizeof VERBS / sizeof *VERBS; i++) {
        const size_t n = strlen(VERBS[i]);
        const char after = p[n];
        if (strncasecmp(p, VERBS[i], n) == 0 && !(after == '_' || (after >= 'a' && after <= 'z') || (after >= 'A' && after <= 'Z') || (after >= '0' && after <= '9'))) return true;
    }
    return false;
}

/* One of a transaction's own words, kept prepared. */
static int sl_sqlite_word(SlSqliteDb *db, sqlite3_stmt **stmt, const char *text) {
    if (!*stmt) {
        const int rc = sqlite3_prepare_v3(db->conn, text, -1, SQLITE_PREPARE_PERSISTENT, stmt, NULL);
        if (rc != SQLITE_OK) return rc;
    }
    sqlite3_step(*stmt);
    return sqlite3_reset(*stmt);
}

static int sl_sqlite_commit_word(void *arg) {
    SlSqliteDb *db = arg;
    return sl_sqlite_word(db, &db->commit, "commit");
}

/* Commits the transaction that's open, which waits for the disk. */
int sl_sqlite_commit_now(SlSqliteDb *db) { return sl_sqlite_away(db, sl_sqlite_commit_word, db); }

/* A write outside a transaction, which would be its own commit, in a transaction of its own here on its task: it gives way, and a cancel or a timeout stops it
   with nothing kept. Only the commit waits for the disk. `begin immediate` waits for another connection's lock as a statement on the task does. A failure is
   noted before the rollback, which would change what SQLite says, and `noted` says it has been, by this or by `run`. */
static int sl_sqlite_then_commit(SlSqliteDb *db, int (*run)(void *), void *arg, bool *noted) {
    int rc = sl_sqlite_word(db, &db->begin, "begin immediate");
    if (rc == SQLITE_OK) {
        rc = run(arg);
        if (rc == SQLITE_DONE) {
            rc = sl_sqlite_commit_now(db);
            if (rc == SQLITE_OK) return SQLITE_DONE;
        }
    }
    if (!*noted && !db->stopped) sl_sqlite_note_error(db);
    *noted = true;
    /* An interrupted write has rolled the transaction back already. */
    if (!sqlite3_get_autocommit(db->conn)) sqlite3_exec(db->conn, "rollback", NULL, NULL, NULL);
    return rc;
}

/* Puts back what a transaction changed, once it's over either way. */
void sl_sqlite_finish(SlSqliteDb *db) {
    if (db->query_only) sqlite3_exec(db->conn, "pragma query_only = 0", NULL, NULL, NULL);
    db->query_only = false;
    if (db->busy_before >= 0) sl_sqlite_lock_timeout(db, db->busy_before);
    db->busy_before = -1;
    db->tx_statement_ms = 0;
}

/* `begin immediate` waits for the lock here, where a busy database is waited for, and not at the first write, where it would have to give up. A transaction that
   only reads doesn't need it. Everything's serializable, so `isolation` asks for nothing more. */
bool sl_sqlite_begin(SlSqliteDb *db, int64_t isolation, bool read_only, int64_t statement_ms, int64_t lock_ms) {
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

bool sl_sqlite_in_transaction(SlSqliteDb *db) { return !sqlite3_get_autocommit(db->conn); }

bool sl_sqlite_savepoint(SlSqliteDb *db) { return sl_sqlite_exec(db, "savepoint sloppy_tx"); }
bool sl_sqlite_release(SlSqliteDb *db) { return sl_sqlite_exec(db, "release sloppy_tx"); }

/* Undoes the transaction, or with `nested` the savepoint it's in, and lets go of it, and a stream that's still going with it. Failures are ignored: they mean
   there's nothing left to undo. */
void sl_sqlite_rollback(SlSqliteDb *db, bool nested) {
    sl_sqlite_stream_close(db, 0);
    if (nested) (void)sl_sqlite_exec(db, "rollback to sloppy_tx");
    (void)sl_sqlite_exec(db, nested ? "release sloppy_tx" : "rollback");
}
bool sl_sqlite_commit(SlSqliteDb *db) { return sl_sqlite_exec(db, NULL); }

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

/* Forgets the rows a statement gave, before it starts again. */
static void sl_sqlite_drop_rows(SlSqliteRows *rows) {
    for (int64_t i = 0; i < rows->rows * rows->columns; i++) free(rows->cells[i]);
    rows->rows = 0;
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
    bool noted; /* why it failed */
} SlSqliteListRun;

/* All of a list's rows, in a savepoint of their own, which is the transaction if there isn't one. A failure is noted as it happens, since undoing the
   savepoint would forget it, and leaves nothing behind. It can be run again from the start, as when the lock was taken. */
static int sl_sqlite_list_steps(void *arg) {
    SlSqliteListRun *run = arg;
    SlSqliteDb *db = run->db;
    SlSqliteList *list = run->list;
    sl_sqlite_drop_rows(run->rows);
    run->rows->affected = 0;
    int rc = sqlite3_exec(db->conn, "savepoint sl_rows", NULL, NULL, NULL);
    if (rc != SQLITE_OK) {
        sl_sqlite_note_error(db);
        run->noted = true;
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
    run->noted = true;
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
    SlSqliteListRun run = {.db = db, .list = list, .one = one, .param_count = param_count};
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
    /* Outside a transaction, the savepoint's end is a commit. */
    const int step = !sqlite3_get_autocommit(db->conn) ? sl_sqlite_list_steps(&run)
                     : sl_sqlite_holds(db, one)        ? sl_sqlite_then_commit(db, sl_sqlite_list_steps, &run, &run.noted)
                                                       : sl_sqlite_away(db, sl_sqlite_list_steps, &run);
    const bool unwinding = db->stopped;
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
SlSqliteRows *sl_sqlite_run_rows(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    if (sl_sqlite_streaming(db)) {
        db->next_ms = 0;
        return NULL;
    }
    return sl_sqlite_run_list(db, id, text, expected_columns, param_count, kinds);
}

typedef struct SlSqliteSteps {
    sqlite3_stmt *stmt;
    SlSqliteRows *rows;
} SlSqliteSteps;

/* All of a statement's rows, from the start each time it's run. */
static int sl_sqlite_all_steps(void *arg) {
    SlSqliteSteps *all = arg;
    sqlite3_reset(all->stmt);
    sl_sqlite_drop_rows(all->rows);
    return sl_sqlite_step_into(all->stmt, all->rows, INT64_MAX);
}

/* Runs query `id`, which is `stmt`, to its end. NULL means it failed, and the error fields say why. */
static SlSqliteRows *sl_sqlite_run_bound(SlSqliteDb *db, int64_t id, sqlite3_stmt *stmt, const char *expected_columns) {
    const int columns = sqlite3_column_count(stmt);
    SlSqliteRows *rows = calloc(1, sizeof(SlSqliteRows));
    rows->columns = columns;
    int64_t changes_before = sqlite3_total_changes64(db->conn);
    sl_sqlite_arm(db);
    bool noted = false;
    /* One that writes outside a transaction is its own commit. */
    SlSqliteSteps all = {stmt, rows};
    const int step = !db->on_disk || sqlite3_stmt_readonly(stmt) || !sqlite3_get_autocommit(db->conn) ? sl_sqlite_step_into(stmt, rows, INT64_MAX)
                     : sl_sqlite_holds(db, stmt)                                                      ? sl_sqlite_then_commit(db, sl_sqlite_all_steps, &all, &noted)
                                                                                                      : sl_sqlite_away(db, sl_sqlite_all_steps, &all);
    sl_sqlite_disarm(db);
    /* Cancelled while it waited, as leaving a scope cancels what's in it: no one will take the rows, and the caller is about to unwind. sl_pg_run_prepared does the same. */
    const bool unwinding = db->stopped;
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
SlSqliteRows *sl_sqlite_run(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    if (sl_sqlite_streaming(db)) {
        db->next_ms = 0;
        return NULL;
    }
    sqlite3_stmt *stmt = sl_sqlite_bound(db, id, text, expected_columns, param_count, kinds);
    if (!stmt) {
        db->next_ms = 0;
        return NULL;
    }
    return sl_sqlite_run_bound(db, id, stmt, expected_columns);
}

void sl_sqlite_clear(SlSqliteRows *rows) {
    for (int64_t i = 0; i < rows->rows * rows->columns; i++) free(rows->cells[i]);
    free(rows->cells);
    free(rows);
}

int64_t sl_sqlite_rows(SlSqliteRows *rows) { return rows->rows; }
int64_t sl_sqlite_affected(SlSqliteRows *rows) { return rows->affected; }
const char *sl_sqlite_value(SlSqliteRows *rows, int64_t row, int64_t column) { return rows->cells[row * rows->columns + column]; }

/* A statement whose rows are stepped through `fetch` at a time, as they're asked for. It keeps the connection until it's read to the end or closed. 0 if it couldn't
   start, and the error fields say why. One that writes runs to its end right here, as its commit can fail, and nobody would hear of that from a stream that's let go
   of early. SQLite makes all of its changes before it gives the first row anyway, and keeps the rows until then. They're the first batch, whatever `fetch` is. */
int64_t sl_sqlite_stream(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds, int64_t fetch) {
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
SlDbReader *sl_sqlite_stream_reader(SlSqliteDb *db, int64_t stream) {
    SlDbReader *reader = malloc(sizeof *reader);
    if (!reader) abort();
    *reader = (SlDbReader){stream && db->stream == stream ? db : NULL, stream};
    if (reader->db) db->reader = reader;
    return reader;
}

/* A `DbStream` was dropped before its stream ended: its statement is put back there and then, which doesn't wait. */
void sl_sqlite_stream_drop(SlSqliteDb *db, int64_t stream) {
    db->reader = NULL;
    sl_sqlite_stream_close(db, stream);
}

/* How many rows are in the next batch, 0 once it's over, or -1 if it failed or isn't this connection's stream any more, as sl_pg_stream_next says. A stream
   of 0 is one that's over. */
int64_t sl_sqlite_stream_next(SlSqliteDb *db, int64_t stream) {
    if (sl_sqlite_elsewhere(db)) return -1;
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
    db->slice_ns = 0;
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

const char *sl_sqlite_stream_value(SlSqliteDb *db, int64_t row, int64_t column) { return db->batch->cells[row * db->batch->columns + column]; }

/* Ends stream `stream` if it's still going, or whichever one is if `stream` is 0. Its remaining rows are never stepped to. */
void sl_sqlite_stream_close(SlSqliteDb *db, int64_t stream) {
    if (db->parked) return;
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

bool sl_sqlite_healthy(SlSqliteDb *db) { return !db->stream; }
bool sl_sqlite_ping(SlSqliteDb *db) {
    (void)db;
    return true;
}

/* `check()`: reading the schema is the least that asks the file anything. It has `ms` both to run and to wait for another connection's lock. */
bool sl_sqlite_check(SlSqliteDb *db, int64_t ms) {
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
void sl_sqlite_abandon(SlSqliteDb *db) {
    if (db->batch) sl_sqlite_clear(db->batch);
    db->batch = NULL;
    db->conn = NULL;
}

/* How far `db.migrate()` had got before it kept `sloppy_migrations`, back when it counted in the file's own `user_version`. */
int64_t sl_sqlite_user_version(SlSqliteDb *db) {
    sqlite3_stmt *stmt;
    int64_t version = 0;
    if (sqlite3_prepare_v2(db->conn, "pragma user_version", -1, &stmt, NULL) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) version = sqlite3_column_int64(stmt, 0);
    sqlite3_finalize(stmt);
    return version;
}

/* `db.migrate()`'s record of what each package has applied, in a transaction it has begun, which on SQLite already holds the write lock. */
bool sl_sqlite_ledger_open(SlSqliteDb *db) {
    return sl_sqlite_exec(db, "create table if not exists sloppy_migrations (package text not null, database text not null, number integer not null, "
                              "checksum text not null, applied_at text not null default (strftime('%Y-%m-%dT%H:%M:%fZ')), primary key (package, database, number))");
}

/* The checksums of what's been applied, in order, one to a line, or NULL if they couldn't be read. */
const char *sl_sqlite_ledger_read(SlSqliteDb *db, const char *package, const char *database) {
    static _Thread_local char *out;
    if (sl_sqlite_streaming(db)) return NULL;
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
bool sl_sqlite_ledger_apply(SlSqliteDb *db, const char *package, const char *database, int64_t number, const char *checksum, const char *script) {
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
const char *sl_sqlite_json_quote(const char *text) {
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
void sl_sqlite_rows_begin(SlSqliteDb *db, int64_t first, const char *kinds, int64_t count, int64_t at) {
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

void sl_sqlite_cell_int(SlSqliteDb *db, int64_t value) { sl_sqlite_put_cell(db, 'i', (SlSqliteValue){.i = value}); }
void sl_sqlite_cell_float(SlSqliteDb *db, double value) { sl_sqlite_put_cell(db, 'f', (SlSqliteValue){.f = value}); }
void sl_sqlite_cell_bool(SlSqliteDb *db, bool value) { sl_sqlite_put_cell(db, 'i', (SlSqliteValue){.i = value}); }
void sl_sqlite_cell_null(SlSqliteDb *db) { sl_sqlite_put_cell(db, 'n', (SlSqliteValue){.i = 0}); }

void sl_sqlite_cell_text(SlSqliteDb *db, const char *text) {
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
void sl_sqlite_rows_end(SlSqliteDb *db) { (void)db; }

/* After the statement, or a failure on the way to it. The generated code defers this, so a list never outlives its statement. */
void sl_sqlite_rows_done(SlSqliteDb *db) {
    SlSqliteList *list = db->list;
    if (!list) return;
    db->list = list->outer;
    free(list->kinds);
    free(list->types);
    free(list->values);
    free(list->text);
    free(list);
}

#pragma clang attribute pop
