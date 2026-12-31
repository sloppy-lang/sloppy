/*
 * What `import std/dynamicsql` keeps in C on SQLite: the statements in a text, prepared one at a time and stepped a batch at a time.
 *
 * They run as sloppy_sqlite.h runs a program's own. A statement runs on its task and gives way every millisecond from the progress handler, a lock that's
 * taken is a sleep on the task, and a cancelled task interrupts it. What ends in an fsync goes to the blocking pool: a COMMIT, and the commit of a statement
 * that writes outside a transaction. Such a statement is run to its end in a transaction of its own, on its task, and has its rows handed out from what it
 * gathered, so it can still be stopped. One a transaction can't hold, such as VACUUM, runs to its end on the pool. While a query is open it holds the
 * connection as a stream does, so nothing else runs on it, and a transaction that ends takes it back.
 */
#include <math.h>
#include <stdio.h>
#include "sloppy.h"
#include "tasks.h"
#include "sloppy_sqlite.h"
#include "sl_dynamicsql.h"

/* How big a batch may grow, and how long gathering its rows may hold everything else up, as on PostgreSQL. */
#define BATCH_BYTES (1 << 20)
#define BATCH_NS 1000000ull

enum { STEP_END, STEP_COLUMNS, STEP_ROWS, STEP_FINISHED, STEP_FAILED, STEP_COPY, STEP_COPY_IN };
/* Where the statement that's prepared is: not yet stepped, giving rows, or over, with its end still to be said. */
enum { FRESH, STEPPING, DONE };

struct DynamicHandle {
    SlSqliteDb *db;
    char *text;
    int64_t length;
    int64_t at;        /* where the next statement starts */
    int64_t began_at;  /* where the one that's prepared started, which an error's offset counts from */
    int64_t params;
    int64_t prepared;  /* how many statements have been */
    int64_t stream;    /* what this query holds the connection as, or 0 once it's let go */
    sqlite3_stmt *stmt;
    char word[16];     /* the statement's first word, in capitals */
    uint8_t phase;
    bool ended;
    bool failure_due;  /* it failed, and that's to be said after the rows that came first */
    bool away;         /* it ran to its end before its rows were handed out, and they're in `held` */
    bool noted;        /* why it failed has been kept already, before a rollback could change what SQLite says */
    int away_result;
    SlDynRows held;
    int64_t held_next;
    int *classes;      /* the storage class of each value of the statement's first row */
    bool classed;
    int64_t statement_rows, changes_before;
    SlDynRows batch;
    char state[16];
    char *message;
    char *failed;      /* for a constraint, what SQLite's message says after "failed: ", which is all it says of which one; NULL otherwise */
    int64_t position;  /* in characters from 1, or 0 */
    char tag[64];
    int64_t affected;
};

static void *must(void *p) {
    if (!p) abort();
    return p;
}

/* Why it failed. `byte` is where in the text, or -1. */
static void fail_with(DynamicHandle *q, const char *state, const char *message, int64_t byte) {
    snprintf(q->state, sizeof q->state, "%s", state);
    free(q->message);
    q->message = must(strdup(message));
    free(q->failed);
    q->failed = NULL;
    q->position = 0;
    if (byte < 0 || byte > q->length) return;
    /* A character is any byte that doesn't continue one. */
    for (int64_t i = 0; i < byte; i++) q->position += ((unsigned char)q->text[i] & 0xc0) != 0x80;
    q->position++;
}

/* Where in the text a query is wrong, which SQLite says from 3.38. A release's kit is made with Ubuntu 22.04's 3.37 and links with whatever a machine has,
 * so it's declared here, and is NULL where there's none. */
extern int sqlite3_error_offset(sqlite3 *) __attribute__((weak));

/* What SQLite said, in the codes a program's own queries get. */
static void fail_from_sqlite(DynamicHandle *q) {
    const int offset = sqlite3_error_offset ? sqlite3_error_offset(q->db->conn) : -1;
    sl_sqlite_note_error(q->db);
    fail_with(q, q->db->state, q->db->message, offset >= 0 ? q->began_at + offset : -1);
    if (q->db->constraint && q->db->constraint[0]) q->failed = must(strdup(q->db->constraint));
}

/* Lets the connection go, for good, and forgets it, so nothing here touches it again whatever becomes of it. */
static void stop(DynamicHandle *q) {
    SlSqliteDb *db = q->db;
    q->ended = true;
    if (!db) return;
    const bool holding = q->stream && db->stream == q->stream;
    if (holding) db->streaming = NULL;
    /* One a forked process inherited isn't this process's to finalize, as `sl_sqlite_close` says. */
    if (q->stmt && db->conn && db->pid == getpid()) sqlite3_finalize(q->stmt);
    q->stmt = NULL;
    if (holding) {
        db->stream = 0;
        sl_sqlite_disarm(db);
    }
    if (db->holder == q) db->holder = NULL;
    q->stream = 0;
    q->db = NULL;
}

static const char CLOSED[] = "the connection was closed, so this query can't go on";

/* The connection is being taken back, by a pool or a transaction that ended, which ends the query quietly, or closed, which `next` then says. */
static void end_held(void *holder, bool closing) {
    DynamicHandle *q = holder;
    stop(q);
    if (!closing || q->failure_due) return;
    fail_with(q, "08006", CLOSED, -1);
    q->failure_due = true;
}

static const char *past_space(const char *p, const char *end) {
    for (;;) {
        while (p < end && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == '\f' || *p == ';')) p++;
        if (end - p >= 2 && p[0] == '-' && p[1] == '-') {
            while (p < end && *p != '\n') p++;
        } else if (end - p >= 2 && p[0] == '/' && p[1] == '*') {
            p += 2;
            while (end - p >= 2 && !(p[0] == '*' && p[1] == '/')) p++;
            p = end - p >= 2 ? p + 2 : end;
        } else {
            return p;
        }
    }
}

/* The word at `p`, in capitals, and where it ends. */
static const char *read_word(const char *p, const char *end, char word[16]) {
    p = past_space(p, end);
    int n = 0;
    while (p < end && ((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z'))) {
        if (n < 15) word[n++] = (char)(*p >= 'a' ? *p - 32 : *p);
        p++;
    }
    word[n] = 0;
    return p;
}

static bool is(const char *word, const char *what) { return strcmp(word, what) == 0; }

static bool name_byte(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '$' || (unsigned char)c >= 0x80;
}

/* Past a quoted name or string at `p`, or one character. */
static const char *past_token(const char *p, const char *end) {
    const char close = *p == '\'' ? '\'' : *p == '"' ? '"' : *p == '`' ? '`' : *p == '[' ? ']' : 0;
    if (!close) return p + 1;
    for (p++; p < end; p++) {
        if (*p != close) continue;
        /* A quote written twice is one inside. */
        if (close != ']' && end - p >= 2 && p[1] == close) {
            p++;
            continue;
        }
        return p + 1;
    }
    return end;
}

/* The statement a `WITH` leads to, as `INSERT`, which is the first word outside its brackets that starts one. */
static void verb_after_with(const char *p, const char *end, char word[16]) {
    int depth = 0;
    while ((p = past_space(p, end)) < end) {
        if (name_byte(*p) && !(*p >= '0' && *p <= '9')) {
            /* A whole name, so `my_select` isn't `SELECT`. */
            const char *start = p;
            while (p < end && name_byte(*p)) p++;
            char found[16];
            read_word(start, p - start < 16 ? p : start, found);
            if (depth == 0 && p - start == (ptrdiff_t)strlen(found) && (is(found, "SELECT") || is(found, "VALUES") || is(found, "INSERT") || is(found, "REPLACE") || is(found, "UPDATE") || is(found, "DELETE"))) {
                memcpy(word, found, sizeof found);
                return;
            }
            continue;
        }
        depth += *p == '(' ? 1 : *p == ')' ? -1 : 0;
        p = past_token(p, end);
    }
}

/* Each parameter, by its number: `$1` or `?1`, or a bare `?` by its place. A name isn't one, and neither is a number past those given. */
static bool bind(DynamicHandle *q) {
    const int count = sqlite3_bind_parameter_count(q->stmt);
    int64_t highest = 0;
    char message[200];
    for (int j = 1; j <= count; j++) {
        const char *name = sqlite3_bind_parameter_name(q->stmt, j);
        int64_t n = j;
        if (name) {
            char *after = NULL;
            n = (name[0] == '$' || name[0] == '?') && name[1] >= '0' && name[1] <= '9' ? strtoll(name + 1, &after, 10) : 0;
            if (!after || *after) {
                snprintf(message, sizeof message, "`%s` is a name, and parameters are numbered: $1, $2 and so on", name);
                fail_with(q, "42P02", message, -1);
                return false;
            }
        }
        if (n < 1 || n > q->params) {
            snprintf(message, sizeof message, "there is no parameter $%lld", (long long)n);
            fail_with(q, "42P02", message, -1);
            return false;
        }
        if (n > highest) highest = n;
        const char *value = q->db->params[n - 1];
        if ((value ? sqlite3_bind_text(q->stmt, j, value, -1, SQLITE_TRANSIENT) : sqlite3_bind_null(q->stmt, j)) != SQLITE_OK) {
            fail_from_sqlite(q);
            return false;
        }
    }
    if (highest < q->params) {
        snprintf(message, sizeof message, "%lld parameters were given, and the statement uses %lld", (long long)q->params, (long long)highest);
        fail_with(q, "08P01", message, -1);
        return false;
    }
    return true;
}

/* The next statement in the text, prepared and bound. False once there are none left, or if it failed, which `failure_due` says. */
static bool prepare_next(DynamicHandle *q) {
    const char *end = q->text + q->length;
    while (q->at < q->length) {
        const char *tail = NULL;
        q->began_at = q->at;
        /* With its NUL, as SQLite only says where an error is in text it didn't have to copy. */
        if (sqlite3_prepare_v3(q->db->conn, q->text + q->at, (int)(q->length - q->at + 1), 0, &q->stmt, &tail) != SQLITE_OK) {
            fail_from_sqlite(q);
            q->stmt = NULL;
            q->failure_due = true;
            return false;
        }
        /* A NUL byte ends the text for SQLite. */
        const int64_t next = tail ? tail - q->text : q->length;
        q->at = next > q->at ? next : q->length;
        if (q->stmt) break;
    }
    if (!q->stmt) return false;
    /* So a pool or a transaction that takes the connection back stops it there, and it holds no lock after. */
    q->db->streaming = q->stmt;
    q->phase = FRESH;
    const char *after = read_word(q->text + q->began_at, end, q->word);
    if (is(q->word, "WITH")) verb_after_with(after, end, q->word);
    /* As PostgreSQL's extended protocol does, parameters are for one statement. */
    if (q->prepared++ == 0 && q->params > 0 && past_space(q->text + q->at, end) < end) {
        fail_with(q, "42601", "cannot insert multiple commands into a prepared statement", -1);
        q->failure_due = true;
        return false;
    }
    /* A later statement has none to bind, so any it names is an error, where SQLite would make it NULL. */
    if (!bind(q)) {
        q->failure_due = true;
        return false;
    }
    return true;
}

void sl_dyn_param(void *db, int64_t index, const char *value) {
    if (db) sl_sqlite_param(db, index, value);
}

DynamicHandle *sl_dyn_start(void *connection, SlString *sql, int64_t params) {
    SlSqliteDb *db = connection;
    DynamicHandle *q = must(calloc(1, sizeof *q));
    q->db = db;
    q->text = must(malloc((size_t)sql->len + 1));
    memcpy(q->text, sql->bytes, (size_t)sql->len);
    q->text[sql->len] = 0;
    q->length = sql->len;
    q->params = params;
    /* `db.close()` has been called. */
    if (!db) {
        fail_with(q, "08006", CLOSED, -1);
        q->failure_due = true;
        q->ended = true;
        return q;
    }
    /* Another query or stream has the connection, or a statement on it has given way. */
    if (sl_sqlite_streaming(db)) {
        fail_with(q, db->state, db->message, -1);
        q->failure_due = true;
        stop(q);
        return q;
    }
    db->stream = q->stream = ++db->streams;
    db->holder = q;
    db->end_holder = end_held;
    sl_sqlite_here(db);
    /* Its timeout is for all of it, until it's read to the end or closed. */
    sl_sqlite_arm(db);
    if (!prepare_next(q)) stop(q);
    return q;
}

/* The shortest text that reads back as the same number, as PostgreSQL writes a float8. */
static int float_text(double v, char *out, size_t size) {
    if (isinf(v)) return snprintf(out, size, "%s", v > 0 ? "Inf" : "-Inf");
    int n = 0;
    for (int digits = 15; digits <= 17; digits++) {
        n = snprintf(out, size, "%.*g", digits, v);
        if (strtod(out, NULL) == v) break;
    }
    return n;
}

/* The statement's current row, each value as SQLite's own text, a blob as `\x` and its bytes in hex, and NULL as NULL. */
static void gather(DynamicHandle *q, SlDynRows *b) {
    const int width = sqlite3_column_count(q->stmt);
    b->width = width;
    if (!q->classed) {
        q->classes = must(realloc(q->classes, (size_t)(width ? width : 1) * sizeof *q->classes));
        for (int c = 0; c < width; c++) q->classes[c] = sqlite3_column_type(q->stmt, c);
        q->classed = true;
    }
    char text[48];
    for (int c = 0; c < width; c++) {
        switch (sqlite3_column_type(q->stmt, c)) {
        case SQLITE_NULL: sl_dyn_rows_add(b, NULL, 0); break;
        case SQLITE_INTEGER: sl_dyn_rows_add(b, text, snprintf(text, sizeof text, "%lld", (long long)sqlite3_column_int64(q->stmt, c))); break;
        case SQLITE_FLOAT: sl_dyn_rows_add(b, text, float_text(sqlite3_column_double(q->stmt, c), text, sizeof text)); break;
        case SQLITE_BLOB: {
            const unsigned char *bytes = sqlite3_column_blob(q->stmt, c);
            const int size = sqlite3_column_bytes(q->stmt, c);
            char *hex = must(malloc((size_t)size * 2 + 3));
            memcpy(hex, "\\x", 2);
            for (int i = 0; i < size; i++) snprintf(hex + 2 + i * 2, 3, "%02x", bytes[i]);
            sl_dyn_rows_add(b, hex, 2 + (int64_t)size * 2);
            free(hex);
            break;
        }
        default: {
            const unsigned char *value = sqlite3_column_text(q->stmt, c);
            sl_dyn_rows_add(b, value ? (const char *)value : "", sqlite3_column_bytes(q->stmt, c));
        }
        }
    }
    b->rows++;
}

typedef struct DynJob {
    DynamicHandle *q;
    int result;
} DynJob;

static void run_to_end(void *arg) {
    DynJob *job = arg;
    int step;
    while ((step = sqlite3_step(job->q->stmt)) == SQLITE_ROW) gather(job->q, &job->q->held);
    job->result = step;
}

/* What waits for the disk, on the blocking pool with the task parked, as `sl_sqlite_away` runs a program's own. A lock it finds taken is waited for here, between
   tries. Once it's there, only its timeout stops it. */
static int run_away(DynamicHandle *q) {
    SlSqliteDb *db = q->db;
    DynJob job = {q, 0};
    if (db->where != SL_SQLITE_HERE || !db->on_disk || !sqlite3_threadsafe()) {
        run_to_end(&job);
        return job.result;
    }
    const uint64_t began = sl_sqlite_now_ns();
    db->parked = true;
    for (int tries = 0;; tries++) {
        db->where = SL_SQLITE_AWAY;
        sl_blocking_fs(run_to_end, &job);
        db->where = SL_SQLITE_HERE;
        if (job.result != SQLITE_BUSY || sl_unwinding || (int64_t)((sl_sqlite_now_ns() - began) / 1000000) >= db->lock_ms) break;
        sqlite3_reset(q->stmt);
        q->held.rows = q->held.cells = q->held.used = 0;
        q->classed = false;
        sl_sleep_ms(tries < 12 ? tries + 1 : 12);
        if (sl_unwinding) break;
    }
    db->parked = false;
    if (db->came_back) db->came_back(db);
    return job.result;
}

/* A write to a file outside a transaction, which would be its own commit. It runs in a transaction of its own here, on its task, so it gives way, and a
   cancelled task or a timeout stops it with nothing kept, and only the commit waits for the disk, on the pool. `begin immediate` waits for another
   connection's lock as a statement on the task does. What fails is kept before the rollback, which would change what SQLite says. */
static int run_then_commit(DynamicHandle *q) {
    SlSqliteDb *db = q->db;
    int result = sqlite3_exec(db->conn, "begin immediate", NULL, NULL, NULL);
    if (result != SQLITE_OK) return result;
    DynJob job = {q, 0};
    run_to_end(&job);
    if (job.result == SQLITE_DONE) {
        result = sl_sqlite_away(db, NULL, NULL, "commit");
        if (result == SQLITE_OK) return SQLITE_DONE;
    } else {
        result = job.result;
    }
    if (!sl_unwinding) {
        fail_from_sqlite(q);
        q->noted = true;
    }
    sqlite3_reset(q->stmt);
    if (!sqlite3_get_autocommit(db->conn)) sqlite3_exec(db->conn, "rollback", NULL, NULL, NULL);
    return result;
}

/* Whether a write outside a transaction can run as `run_then_commit` does: one that goes to the disk, and is a statement a transaction can hold. */
static bool runs_then_commits(DynamicHandle *q) {
    const SlSqliteDb *db = q->db;
    if (db->where != SL_SQLITE_HERE || !db->on_disk || !sqlite3_threadsafe() || !sqlite3_get_autocommit(db->conn) || sqlite3_stmt_readonly(q->stmt)) return false;
    const char *w = q->word;
    return is(w, "INSERT") || is(w, "REPLACE") || is(w, "UPDATE") || is(w, "DELETE") || is(w, "CREATE") || is(w, "DROP") || is(w, "ALTER");
}

/* The next row into the batch, from SQLite or from what the pool gathered. */
static int next_row(DynamicHandle *q) {
    if (q->away) {
        SlDynRows *h = &q->held;
        if (q->held_next >= h->rows) return q->away_result;
        q->batch.width = h->width;
        for (int64_t c = 0; c < h->width; c++) {
            const int64_t index = q->held_next * h->width + c;
            const uint32_t end = h->ends[index], start = index == 0 ? 0 : h->ends[index - 1] & 0x7fffffffu;
            sl_dyn_rows_add(&q->batch, end & 0x80000000u ? NULL : h->values + start, (int64_t)((end & 0x7fffffffu) - start));
        }
        q->batch.rows++;
        q->held_next++;
        q->statement_rows++;
        return SQLITE_ROW;
    }
    const int step = sqlite3_step(q->stmt);
    if (step == SQLITE_ROW) {
        gather(q, &q->batch);
        q->statement_rows++;
    }
    return step;
}

/* A tag that reads like PostgreSQL's: `INSERT 0 3`, `UPDATE 3`, `SELECT 2`, `CREATE TABLE`. */
static void note_finish(DynamicHandle *q) {
    sqlite3 *conn = q->db->conn;
    const int64_t changes = sqlite3_total_changes64(conn) != q->changes_before ? sqlite3_changes64(conn) : 0;
    const char *w = q->word;
    q->affected = 0;
    if (is(w, "INSERT") || is(w, "REPLACE")) {
        q->affected = changes;
        snprintf(q->tag, sizeof q->tag, "INSERT 0 %lld", (long long)changes);
    } else if (is(w, "UPDATE") || is(w, "DELETE")) {
        q->affected = changes;
        snprintf(q->tag, sizeof q->tag, "%s %lld", w, (long long)changes);
    } else if (sqlite3_column_count(q->stmt) > 0) {
        q->affected = q->statement_rows;
        snprintf(q->tag, sizeof q->tag, "SELECT %lld", (long long)q->statement_rows);
    } else if (is(w, "CREATE") || is(w, "DROP") || is(w, "ALTER")) {
        const char *end = q->text + q->length, *p = read_word(q->text + q->began_at, end, (char[16]){0});
        char object[16];
        do p = read_word(p, end, object);
        while (is(object, "TEMP") || is(object, "TEMPORARY") || is(object, "UNIQUE") || is(object, "VIRTUAL"));
        snprintf(q->tag, sizeof q->tag, "%s %s", w, object);
    } else {
        snprintf(q->tag, sizeof q->tag, "%s", is(w, "END") ? "COMMIT" : w);
    }
}

static int64_t rows_or(DynamicHandle *q, int64_t step) { return q->batch.rows > 0 ? STEP_ROWS : step; }

/* A step that wasn't a row or the end: the task being cancelled, which ends it quietly, or a failure, said after the rows that came first. */
static int64_t failed(DynamicHandle *q) {
    if (sl_unwinding) {
        stop(q);
        q->batch.rows = q->batch.cells = q->batch.used = 0;
        return STEP_END;
    }
    if (!q->noted) fail_from_sqlite(q);
    q->noted = false;
    stop(q);
    if (q->batch.rows > 0) {
        q->failure_due = true;
        return STEP_ROWS;
    }
    return STEP_FAILED;
}

/* What ends in an fsync: a write that's its own transaction, and a transaction's end. */
static bool goes_away(DynamicHandle *q) {
    const char *w = q->word;
    if (is(w, "COMMIT") || is(w, "END") || is(w, "RELEASE") || is(w, "ROLLBACK")) return true;
    return !sqlite3_stmt_readonly(q->stmt) && sqlite3_get_autocommit(q->db->conn);
}

int64_t sl_dyn_next(DynamicHandle *q, int64_t max_rows) {
    if (q->failure_due && q->batch.rows == 0) {
        q->failure_due = false;
        return STEP_FAILED;
    }
    if (q->ended) return rows_or(q, STEP_END);
    /* Whether or not there's more already, everything else gets a turn between batches. */
    sl_yield();
    SlSqliteDb *db = q->db;
    if (!db) return sl_dyn_next(q, max_rows);
    if (sl_unwinding) {
        stop(q);
        q->batch.rows = q->batch.cells = q->batch.used = 0;
        return STEP_END;
    }
    /* A pool or a transaction that ended has taken the connection back, which `end_held` has already seen to, so this is only in case. */
    if (db->stream != q->stream) {
        stop(q);
        return rows_or(q, STEP_END);
    }
    sl_sqlite_here(db);
    db->slice_ns = 0;
    const uint64_t began = sl_now_ns();
    for (;;) {
        if (!q->stmt) {
            /* The timeout covers the whole text, and SQLite only asks the progress handler during a statement that takes a thousand steps or more, so a text of
               many short ones is looked at here, between them. */
            if (db->deadline_ns && sl_sqlite_now_ns() >= db->deadline_ns && past_space(q->text + q->at, q->text + q->length) < q->text + q->length) {
                db->timed_out = true;
                fail_with(q, "57014", "canceling statement due to statement timeout", -1);
                stop(q);
                if (q->batch.rows == 0) return STEP_FAILED;
                q->failure_due = true;
                return STEP_ROWS;
            }
            if (prepare_next(q)) continue;
            stop(q);
            if (!q->failure_due) return STEP_END;
            q->failure_due = false;
            return STEP_FAILED;
        }
        switch (q->phase) {
        case FRESH: {
            q->phase = STEPPING;
            q->statement_rows = 0;
            q->classed = false;
            q->changes_before = sqlite3_total_changes64(db->conn);
            if (goes_away(q)) {
                q->away = true;
                q->held_next = 0;
                q->held.rows = q->held.cells = q->held.used = 0;
                q->away_result = runs_then_commits(q) ? run_then_commit(q) : run_away(q);
                if (sl_unwinding) return failed(q);
            }
            if (sqlite3_column_count(q->stmt) == 0) continue;
            /* A statement's first row is said after its columns, and comes along with the next, as on PostgreSQL. */
            const int step = next_row(q);
            if (step == SQLITE_DONE) {
                note_finish(q);
                q->phase = DONE;
            } else if (step != SQLITE_ROW) {
                return failed(q);
            }
            return STEP_COLUMNS;
        }
        case STEPPING: {
            if (q->batch.rows > 0 && (q->batch.rows >= max_rows || q->batch.used >= BATCH_BYTES || sl_now_ns() - began >= BATCH_NS)) return STEP_ROWS;
            const int step = next_row(q);
            if (step == SQLITE_ROW) continue;
            if (step != SQLITE_DONE) return failed(q);
            note_finish(q);
            q->phase = DONE;
            continue;
        }
        default:
            if (q->batch.rows > 0) return STEP_ROWS;
            db->streaming = NULL;
            sqlite3_finalize(q->stmt);
            q->stmt = NULL;
            q->away = false;
            return STEP_FINISHED;
        }
    }
}

int64_t sl_dyn_column_count(DynamicHandle *q) { return q->stmt ? sqlite3_column_count(q->stmt) : 0; }

SlString *sl_dyn_column_name(DynamicHandle *q, int64_t column) {
    const char *name = sqlite3_column_name(q->stmt, (int)column);
    return sl_string_copy_valid(name ? name : "", name ? (int64_t)strlen(name) : 0);
}

/* What the column was declared as, in lower case, or for one without, what its first row holds: `integer`, `real`, `text`, `blob`, or "" for NULL or no rows. */
SlString *sl_dyn_column_type_name(DynamicHandle *q, int64_t column) {
    static const char *const CLASSES[] = {"", "integer", "real", "text", "blob", ""};
    const char *declared = sqlite3_column_decltype(q->stmt, (int)column);
    if (!declared) {
        const char *name = q->classed ? CLASSES[q->classes[column]] : "";
        return sl_string_copy_valid(name, (int64_t)strlen(name));
    }
    const int64_t length = (int64_t)strlen(declared);
    char *lower = must(malloc((size_t)length + 1));
    for (int64_t i = 0; i <= length; i++) lower[i] = declared[i] >= 'A' && declared[i] <= 'Z' ? (char)(declared[i] + 32) : declared[i];
    SlString *out = sl_string_copy_valid(lower, length);
    free(lower);
    return out;
}

/* PostgreSQL's, which SQLite hasn't got. */
int64_t sl_dyn_column_type(DynamicHandle *q, int64_t column) { return 0; }
int64_t sl_dyn_column_mod(DynamicHandle *q, int64_t column) { return -1; }
int64_t sl_dyn_column_table(DynamicHandle *q, int64_t column) { return 0; }
int64_t sl_dyn_column_table_column(DynamicHandle *q, int64_t column) { return 0; }

int64_t sl_dyn_rows_ready(DynamicHandle *q) { return q->batch.rows; }
int64_t sl_dyn_width_ready(DynamicHandle *q) { return q->batch.width; }
SlString *sl_dyn_take_rows(DynamicHandle *q) { return sl_dyn_rows_take(&q->batch); }
SlString *sl_dyn_tag(DynamicHandle *q) { return sl_string_copy_valid(q->tag, (int64_t)strlen(q->tag)); }
int64_t sl_dyn_affected(DynamicHandle *q) { return q->affected; }

/* A name as SQLite writes one in a message, with nothing that would make it an expression. */
static bool one_name(const char *text, int64_t length) {
    if (length == 0 || (text[0] >= '0' && text[0] <= '9')) return false;
    for (int64_t i = 0; i < length; i++) {
        const unsigned char c = (unsigned char)text[i];
        if (!(c == '_' || c >= 0x80 || (c >= '0' && c <= '9') || ((c | 0x20) >= 'a' && (c | 0x20) <= 'z'))) return false;
    }
    return true;
}

/* What SQLite's message says of the constraint, as PostgreSQL's fields would: "t.c" for a NOT NULL, the table and column; "t.a, t.b" for a key, the table, as
   PostgreSQL names no column for one; "index 'i'" for a unique index on expressions, its name; and a CHECK's name, when it has one, as one without says its
   expression instead. A foreign key's says nothing. Anything else is "". */
static SlString *constraint_field(DynamicHandle *q, int64_t field) {
    const char *failed = q->failed, *none = "";
    if (!failed) return sl_string_copy_valid(none, 0);
    const int64_t length = (int64_t)strlen(failed);
    const bool unique = strcmp(q->state, "23505") == 0, not_null = strcmp(q->state, "23502") == 0;
    const char *dot = strchr(failed, '.');
    if (field == 6 && unique && strncmp(failed, "index '", 7) == 0 && length > 8 && failed[length - 1] == '\'') {
        char *name = must(malloc((size_t)length));
        int64_t n = 0;
        for (int64_t i = 7; i < length - 1; i++) {
            name[n++] = failed[i];
            if (failed[i] == '\'' && failed[i + 1] == '\'') i++;
        }
        SlString *out = sl_string_copy_valid(name, n);
        free(name);
        return out;
    }
    if (field == 6 && strcmp(q->state, "23514") == 0 && one_name(failed, length)) return sl_string_copy_valid(failed, length);
    if (field == 8 && (unique || not_null) && dot && strncmp(failed, "index '", 7) != 0) return sl_string_copy_valid(failed, (int64_t)(dot - failed));
    if (field == 9 && not_null && dot) return sl_string_copy_valid(dot + 1, (int64_t)strlen(dot + 1));
    return sl_string_copy_valid(none, 0);
}

/* The state, message and position, and what a constraint's message says. There's no detail, hint, severity, schema, data type or context. */
SlString *sl_dyn_error(DynamicHandle *q, int64_t field) {
    if (field == 6 || field == 8 || field == 9) return constraint_field(q, field);
    char position[24] = "";
    if (q->position > 0) snprintf(position, sizeof position, "%lld", (long long)q->position);
    const char *text = field == 0 ? q->state : field == 1 ? (q->message ? q->message : "") : field == 4 ? position : "";
    return sl_string_copy_valid(text, (int64_t)strlen(text));
}

/* There's no COPY in SQLite. */
SlString *sl_dyn_take_copy(DynamicHandle *q) { return sl_string_copy("", 0); }

int64_t sl_dyn_copy_wait(DynamicHandle *q) {
    fail_with(q, "0A000", "SQLite has no COPY, so there's nothing for `copyIn` to send rows to", -1);
    stop(q);
    return STEP_FAILED;
}

int64_t sl_dyn_copy_send(DynamicHandle *q, const SlString *data) { return STEP_FAILED; }
int64_t sl_dyn_copy_end(DynamicHandle *q) { return STEP_FAILED; }

/* Closing it before the end stops it where it is. What it holds of its own stays until its last reference goes, so `next` after it is only the end. */
void sl_dyn_close(DynamicHandle *q) {
    stop(q);
    q->batch.rows = q->batch.cells = q->batch.used = 0;
    q->failure_due = false;
}

/* Its last reference, closed or not. Stopping never waits here, so a query dropped without `close` lets its connection go at once. */
void sl_dyn_free(DynamicHandle *q) {
    stop(q);
    sl_dyn_rows_free(&q->batch);
    sl_dyn_rows_free(&q->held);
    free(q->classes);
    free(q->message);
    free(q->failed);
    free(q->text);
    free(q);
}

/* Idle, a statement in progress, or a transaction open. A failure never leaves one only `rollback` gets out of, as SQLite rolls back what it can't keep. */
int64_t sl_dyn_transaction(void *connection) {
    SlSqliteDb *db = connection;
    if (!db || !db->conn) return 4;
    if (db->stream) return 1;
    return sqlite3_get_autocommit(db->conn) ? 0 : 2;
}

/* There's no server: no process, and nothing said along the way. */
int64_t sl_dyn_backend_pid(void *db) { return 0; }
void sl_dyn_keep_notices(void *db) {}
SlString *sl_dyn_next_notice(void *db) { return sl_string_copy_valid("", 0); }
