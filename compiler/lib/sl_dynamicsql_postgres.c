/*
 * What `import std/dynamicsql` keeps in C on PostgreSQL: a statement in single-row mode, with its rows gathered into batches that are one object each.
 */
#include <stdio.h>
#include "sloppy.h"
#include "sl_pg_own.h"
#include "sl_dynamicsql.h"

/* How big a batch may grow, and how long gathering its rows may hold everything else up, before it's sent on. They're there to hold frames to a millisecond or so. */
#define BATCH_BYTES (1 << 20)
#define BATCH_NS 1000000ull

enum { STEP_END, STEP_COLUMNS, STEP_ROWS, STEP_FINISHED, STEP_FAILED, STEP_COPY, STEP_COPY_IN };

struct DynamicHandle {
    SlPgDb *db;        /* NULL once it's let the connection go, after which nothing here touches it */
    int64_t stream;    /* what it holds the connection as, as a stream does */
    SlPgWait wait;
    PGresult *columns; /* the first of a statement's results, which says what its columns are */
    PGresult *failure;
    PGresult *held; /* what came after the rows being gathered, for when those have gone */
    bool described; /* its columns have been said for this statement */
    bool finish_due; /* the statement's over, and that's still to be said, after its columns */
    bool ended;
    bool failure_due; /* it failed, and that's to be said after the rows that came first */
    bool copying; /* a COPY ... TO STDOUT's data is coming, which is gathered in `values` */
    bool copy_in; /* a COPY ... FROM STDIN is waiting for what `sl_dyn_copy_send` sends, until `sl_dyn_copy_end` */
    char *send_error; /* why it wasn't sent, which isn't on a result */
    const char *refusal; /* why this side wouldn't go on, which isn't the server's to say */
    const char *refusal_state; /* and its SQLSTATE, or NULL for none */
    char *tag;
    int64_t affected;
    SlDynRows batch; /* a COPY's data is gathered in its `values` */
};

static void *must(void *p) {
    if (!p) abort();
    return p;
}

static const char CLOSED[] = "the connection was closed, so this query can't go on";

/* Lets the connection go, for good, and forgets it, so nothing here touches it again whatever becomes of it. */
static void let_go(DynamicHandle *q) {
    q->ended = true;
    SlPgDb *db = q->db;
    if (!db) return;
    if (db->holder == q) db->holder = NULL;
    if (q->stream && db->stream == q->stream) db->stream = 0;
    q->stream = 0;
    q->db = NULL;
}

/* A failure this side says, before or instead of anything from the server. */
static void refuse(DynamicHandle *q, const char *state, const char *why) {
    PQclear(q->failure);
    q->failure = NULL;
    q->refusal_state = state;
    q->refusal = why;
    q->failure_due = true;
}

static int64_t end_copy(DynamicHandle *q, const char *reason);
static void drain(DynamicHandle *q);

/* Cancels what's left and waits to hear it's stopped, so the connection's as good as new, or ends a COPY that's taking rows. */
static void end_now(DynamicHandle *q) {
    if (q->copy_in) {
        (void)end_copy(q, "it was closed before it ended");
    } else if (!q->ended && PQstatus(q->db->conn) != CONNECTION_BAD) {
        sl_pg_begin_cancel(q->db, &q->wait);
        drain(q);
    }
    let_go(q);
}

/* The connection is being taken back, by a pool or a transaction that ended, which ends the query as `close` does, or it's being closed, which mustn't wait, and
   which `next` then says. */
static void end_held(void *holder, bool closing) {
    DynamicHandle *q = holder;
    if (!closing) {
        end_now(q);
        return;
    }
    q->copy_in = false;
    q->copying = false;
    let_go(q);
    if (!q->failure_due) refuse(q, "08006", CLOSED);
}

void sl_dyn_param(void *db, int64_t index, const SlString *value) {
    if (db) sl_pg_param(db, index, value ? value->bytes : NULL);
}

DynamicHandle *sl_dyn_start(void *connection, SlString *sql, int64_t params, const SlString *refusal) {
    SlPgDb *db = connection;
    DynamicHandle *q = must(calloc(1, sizeof *q));
    q->db = db;
    /* `db.close()` has been called, or another query or stream has the connection. */
    if (!db || sl_pg_streaming(db)) {
        refuse(q, db ? "SL003" : "08006", db ? "a query or stream on this connection hasn't been read to the end or closed, and a connection runs one statement at a time" : CLOSED);
        let_go(q);
        return q;
    }
    if (refusal->len > 0) {
        q->send_error = must(strdup(refusal->bytes));
        refuse(q, "22021", q->send_error);
        let_go(q);
        return q;
    }
    /* A transaction that has run nothing yet hasn't been begun on the server, and what's run here has to be in it, so it's begun now. */
    PGresult *unsettled = sl_pg_settle(db);
    if (unsettled) {
        q->failure = unsettled;
        q->failure_due = true;
        let_go(q);
        return q;
    }
    const bool in_transaction = PQtransactionStatus(db->conn) != PQTRANS_IDLE;
    const int sent = params == 0 ? PQsendQuery(db->conn, sql->bytes) : PQsendQueryParams(db->conn, sql->bytes, (int)params, NULL, (const char *const *)db->params, NULL, NULL, 0);
    if (sent) {
        PQsetSingleRowMode(db->conn);
        db->stream = q->stream = ++db->streams;
        db->stream_in_transaction = in_transaction;
        db->holder = q;
        db->end_holder = end_held;
    } else {
        /* The connection's gone, and libpq's message says so. */
        q->send_error = must(strdup(PQerrorMessage(db->conn)));
        q->failure = PQmakeEmptyPGresult(db->conn, PGRES_FATAL_ERROR);
        q->failure_due = true;
        let_go(q);
    }
    return q;
}

static void add_row(DynamicHandle *q, PGresult *row) {
    q->batch.width = PQnfields(row);
    for (int c = 0; c < q->batch.width; c++) {
        const bool null = PQgetisnull(row, 0, c);
        sl_dyn_rows_add(&q->batch, null ? NULL : PQgetvalue(row, 0, c), null ? 0 : PQgetlength(row, 0, c));
    }
    q->batch.rows++;
}

static void note_finish(DynamicHandle *q, PGresult *res) {
    free(q->tag);
    q->tag = must(strdup(PQcmdStatus(res)));
    q->affected = strtoll(PQcmdTuples(res), NULL, 10);
    q->finish_due = true;
}

/* What a COPY being stopped still sends is read and dropped. One that wants rows sent through `unchecked`, which has none to send, is told so and fails. */
static void step_past_copy(DynamicHandle *q, ExecStatusType status) {
    PGconn *conn = q->db->conn;
    if (status == PGRES_COPY_IN) {
        PQputCopyEnd(conn, "there's nothing here to send a COPY's data");
        return;
    }
    if (status != PGRES_COPY_OUT) return;
    for (;;) {
        char *row = NULL;
        const int got = PQgetCopyData(conn, &row, 1);
        if (row) PQfreemem(row);
        if (got < 0) return;
        if (got == 0) {
            /* `sl_pg_ready` can't be asked here, as libpq isn't busy in a COPY: it's only that no whole row has arrived. */
            if (sl_pg_copy_wait(conn, q->wait.cancelling) == SL_CANCELLED) sl_pg_begin_cancel(q->db, &q->wait);
            if (!PQconsumeInput(conn)) return;
        }
    }
}

/* What the statement's own results come to once it's being cancelled: none of them are of any use, only that they end. */
static void drain(DynamicHandle *q) {
    for (;;) {
        (void)sl_pg_ready(q->db, &q->wait);
        PGresult *res = PQgetResult(q->db->conn);
        if (!res) break;
        const ExecStatusType status = PQresultStatus(res);
        PQclear(res);
        step_past_copy(q, status);
        if (PQstatus(q->db->conn) == CONNECTION_BAD) break;
    }
    sl_pg_wait_end(q->db, &q->wait);
    let_go(q);
}

static int64_t rows_or(DynamicHandle *q, int64_t step) {
    return q->batch.rows > 0 ? STEP_ROWS : step;
}

/* A COPY ... TO STDOUT's rows as they come, gathered in `values` like a batch's, and passed on as one piece once there's a megabyte or a
   millisecond of them, or nothing more has arrived. -1 once its data has ended and its result is next. */
static int64_t copy_out(DynamicHandle *q, uint64_t began) {
    PGconn *conn = q->db->conn;
    for (;;) {
        if (q->batch.used > 0 && (q->batch.used >= BATCH_BYTES || sl_now_ns() - began >= BATCH_NS)) return STEP_COPY;
        char *row = NULL;
        const int got = PQgetCopyData(conn, &row, 1);
        if (got > 0) {
            sl_dyn_rows_room(&q->batch, got);
            memcpy(q->batch.values + q->batch.used, row, (size_t)got);
            q->batch.used += got;
            PQfreemem(row);
            continue;
        }
        if (got < 0) {
            q->copying = false;
            return q->batch.used > 0 ? STEP_COPY : -1;
        }
        /* No whole row is here yet. What is goes now, and otherwise the socket's waited on: libpq isn't busy in a COPY, so `sl_pg_ready` can't. */
        if (q->batch.used > 0) return STEP_COPY;
        if (sl_pg_copy_wait(conn, q->wait.cancelling) == SL_CANCELLED) {
            sl_pg_begin_cancel(q->db, &q->wait);
            q->copying = false;
            drain(q);
            return STEP_END;
        }
        if (!PQconsumeInput(conn)) {
            q->copying = false;
            return -1;
        }
    }
}

SlString *sl_dyn_take_copy(DynamicHandle *q) {
    SlString *out = sl_string_copy(q->batch.values, q->batch.used);
    q->batch.used = 0;
    return out;
}

int64_t sl_dyn_next(DynamicHandle *q, int64_t max_rows) {
    if (q->failure_due && q->batch.rows == 0) {
        q->failure_due = false;
        return STEP_FAILED;
    }
    if (q->ended) return rows_or(q, STEP_END);
    /* Whether or not there's more already, everything else gets a turn between batches. */
    const bool goes_on = sl_wait_turn();
    if (!q->db) return sl_dyn_next(q, max_rows);
    if (!goes_on) {
        sl_pg_begin_cancel(q->db, &q->wait);
        drain(q);
        q->batch.rows = q->batch.cells = q->batch.used = 0;
        return STEP_END;
    }
    PGconn *conn = q->db->conn;
    const uint64_t began = sl_now_ns();
    for (;;) {
        if (q->copying) {
            const int64_t step = copy_out(q, began);
            if (step >= 0) return step;
        }
        if (q->finish_due) {
            q->finish_due = false;
            q->described = false;
            return STEP_FINISHED;
        }
        PGresult *res = q->held;
        q->held = NULL;
        if (!res) {
            if (q->batch.rows > 0 && (q->batch.rows >= max_rows || q->batch.used >= BATCH_BYTES || sl_now_ns() - began >= BATCH_NS)) return STEP_ROWS;
            if (PQisBusy(conn)) {
                if (!PQconsumeInput(conn)) {
                    /* It's gone, and PQgetResult says so once what's already here has been passed on. */
                    if (q->batch.rows > 0) return STEP_ROWS;
                } else if (PQisBusy(conn)) {
                    /* What's here doesn't wait for what might be a long time coming. */
                    if (q->batch.rows > 0) return STEP_ROWS;
                    (void)sl_pg_ready(q->db, &q->wait);
                    if (q->wait.cancelling) {
                        drain(q);
                        return STEP_END;
                    }
                }
            }
            res = PQgetResult(conn);
        }
        if (!res) {
            /* A connection that's gone doesn't always have a result to say so. */
            const bool gone = PQstatus(conn) == CONNECTION_BAD && !q->failure;
            if (gone) q->failure = PQmakeEmptyPGresult(conn, PGRES_FATAL_ERROR);
            let_go(q);
            if (!gone) return rows_or(q, STEP_END);
            if (q->batch.rows == 0) return STEP_FAILED;
            q->failure_due = true;
            return STEP_ROWS;
        }
        const ExecStatusType status = PQresultStatus(res);
        switch (status) {
        case PGRES_SINGLE_TUPLE: {
            const bool first = !q->described;
            if (first) {
                PQclear(q->columns);
                q->columns = PQcopyResult(res, PG_COPYRES_ATTRS);
                q->described = true;
            }
            /* A statement's first row is said after its columns, and comes along with the next. */
            add_row(q, res);
            PQclear(res);
            if (first) return STEP_COLUMNS;
            continue;
        }
        case PGRES_TUPLES_OK:
        case PGRES_COMMAND_OK:
        case PGRES_EMPTY_QUERY:
            if (q->batch.rows > 0) {
                q->held = res;
                return STEP_ROWS;
            }
            note_finish(q, res);
            if (status == PGRES_TUPLES_OK && !q->described) {
                PQclear(q->columns);
                q->columns = res;
                q->described = true;
                return STEP_COLUMNS;
            }
            PQclear(res);
            continue;
        case PGRES_COPY_OUT:
            if (q->batch.rows > 0) {
                q->held = res;
                return STEP_ROWS;
            }
            PQclear(res);
            q->copying = true;
            continue;
        case PGRES_COPY_IN:
        case PGRES_COPY_BOTH:
            PQclear(res);
            step_past_copy(q, status);
            continue;
        default:
            if (q->batch.rows > 0) {
                q->held = res;
                return STEP_ROWS;
            }
            PQclear(q->failure);
            q->failure = res;
            return STEP_FAILED;
        }
    }
}

int64_t sl_dyn_column_count(DynamicHandle *q) { return q->columns ? PQnfields(q->columns) : 0; }

SlString *sl_dyn_column_name(DynamicHandle *q, int64_t column) {
    const char *name = PQfname(q->columns, (int)column);
    return sl_string_copy_valid(name, (int64_t)strlen(name));
}

int64_t sl_dyn_column_type(DynamicHandle *q, int64_t column) { return (int64_t)PQftype(q->columns, (int)column); }
int64_t sl_dyn_column_mod(DynamicHandle *q, int64_t column) { return PQfmod(q->columns, (int)column); }
/* The table a column comes from and its number there, or 0 for a computed one. The server sends both, so they cost nothing. */
int64_t sl_dyn_column_table(DynamicHandle *q, int64_t column) { return (int64_t)PQftable(q->columns, (int)column); }
int64_t sl_dyn_column_table_column(DynamicHandle *q, int64_t column) { return PQftablecol(q->columns, (int)column); }
int64_t sl_dyn_rows_ready(DynamicHandle *q) { return q->batch.rows; }
int64_t sl_dyn_width_ready(DynamicHandle *q) { return q->batch.width; }
SlString *sl_dyn_take_rows(DynamicHandle *q) { return sl_dyn_rows_take(&q->batch); }
/* SQLite's, which this never has to give. */
SlString *sl_dyn_column_type_name(DynamicHandle *q, int64_t column) { return sl_string_copy_valid("", 0); }

SlString *sl_dyn_tag(DynamicHandle *q) {
    const char *tag = q->tag ? q->tag : "";
    return sl_string_copy_valid(tag, (int64_t)strlen(tag));
}

int64_t sl_dyn_affected(DynamicHandle *q) { return q->affected; }

SlString *sl_dyn_error(DynamicHandle *q, int64_t field) {
    /* In the order of sl_dynamicsql.h's list. The severity is the one that isn't translated, so it's the same whatever the server's language. */
    static const int FIELDS[] = {PG_DIAG_SQLSTATE, PG_DIAG_MESSAGE_PRIMARY, PG_DIAG_MESSAGE_DETAIL, PG_DIAG_MESSAGE_HINT, PG_DIAG_STATEMENT_POSITION,
                                 PG_DIAG_SEVERITY_NONLOCALIZED, PG_DIAG_CONSTRAINT_NAME, PG_DIAG_SCHEMA_NAME, PG_DIAG_TABLE_NAME, PG_DIAG_COLUMN_NAME,
                                 PG_DIAG_DATATYPE_NAME, PG_DIAG_CONTEXT};
    if (field < 0 || field >= (int64_t)(sizeof FIELDS / sizeof FIELDS[0])) return sl_string_copy_valid("", 0);
    /* This side's own refusal, with the state it chose: none for a COPY it wouldn't go on with, as the server never said anything was wrong. */
    if (q->refusal && !q->failure) {
        const char *text = field == 1 ? q->refusal : field == 0 && q->refusal_state ? q->refusal_state : "";
        return sl_string_copy_valid(text, (int64_t)strlen(text));
    }
    const char *text = q->failure ? PQresultErrorField(q->failure, FIELDS[field]) : NULL;
    /* An error from libpq itself, such as a lost connection, has only the message. */
    if (!text && field == 1) text = q->send_error ? q->send_error : q->failure ? PQresultErrorMessage(q->failure) : q->db ? PQerrorMessage(q->db->conn) : CLOSED;
    if (!text && field == 0) text = "08006";
    if (!text) text = "";
    return sl_string_copy_valid(text, (int64_t)strlen(text));
}

/* The server's answer to a COPY ... FROM STDIN: STEP_COPY_IN once it's waiting for rows, or STEP_FAILED with the statement over, and the
   connection as it was, if it was anything else. */
int64_t sl_dyn_copy_wait(DynamicHandle *q) {
    if (q->failure_due) return STEP_FAILED;
    PGconn *conn = q->db->conn;
    for (;;) {
        (void)sl_pg_ready(q->db, &q->wait);
        PGresult *res = PQgetResult(conn);
        if (!res) break;
        const ExecStatusType status = PQresultStatus(res);
        if (status == PGRES_FATAL_ERROR && !q->failure) {
            q->failure = res;
        } else {
            PQclear(res);
            if (status == PGRES_COPY_IN) {
                /* A cancel that came too late to stop it ends it here instead. */
                if (!q->wait.cancelling && !q->failure && !q->refusal) {
                    q->copy_in = true;
                    return STEP_COPY_IN;
                }
                PQputCopyEnd(conn, "it was stopped");
            } else if (status == PGRES_COPY_OUT || status == PGRES_COPY_BOTH) {
                step_past_copy(q, status);
                q->refusal = "this COPY sends rows rather than taking them, and `unchecked` reads those";
            } else if (status != PGRES_FATAL_ERROR && !q->refusal) {
                q->refusal = "this isn't a COPY ... FROM STDIN";
            }
        }
        if (PQstatus(conn) == CONNECTION_BAD) break;
    }
    sl_pg_wait_end(q->db, &q->wait);
    if (!q->failure && (!q->refusal || PQstatus(conn) == CONNECTION_BAD)) q->failure = PQmakeEmptyPGresult(conn, PGRES_FATAL_ERROR);
    let_go(q);
    return STEP_FAILED;
}

/* Ends a COPY ... FROM STDIN, normally with no `reason` and as a failure with one, and reads the server's answer: STEP_FINISHED
   with its tag, such as `COPY 3`, or STEP_FAILED. */
static int64_t end_copy(DynamicHandle *q, const char *reason) {
    PGconn *conn = q->db->conn;
    q->copy_in = false;
    while (PQputCopyEnd(conn, reason) == 0) {
        if (sl_wait_fd(PQsocket(conn), SL_TO_WRITE, SL_PG_LOOK_AGAIN_NS) == SL_CANCELLED && !reason) reason = "it was cancelled";
    }
    for (;;) {
        (void)sl_pg_ready(q->db, &q->wait);
        PGresult *res = PQgetResult(conn);
        if (!res) break;
        const ExecStatusType status = PQresultStatus(res);
        if (status == PGRES_COMMAND_OK) {
            note_finish(q, res);
            PQclear(res);
        } else if (q->failure) {
            PQclear(res);
        } else {
            q->failure = res;
        }
        if (PQstatus(conn) == CONNECTION_BAD) break;
    }
    q->finish_due = false;
    sl_pg_wait_end(q->db, &q->wait);
    if (!q->failure && PQstatus(conn) == CONNECTION_BAD) q->failure = PQmakeEmptyPGresult(conn, PGRES_FATAL_ERROR);
    let_go(q);
    return q->failure ? STEP_FAILED : STEP_FINISHED;
}

/* Some of the rows, in whatever form the COPY said, as the socket takes them: STEP_COPY_IN, or STEP_FAILED with the COPY ended, for a
   connection that's gone or a task that's been cancelled. A failure in the rows themselves is only said when it ends. */
int64_t sl_dyn_copy_send(DynamicHandle *q, const SlString *data) {
    if (!q->copy_in) return STEP_FAILED;
    PGconn *conn = q->db->conn;
    for (int64_t sent = 0; sent < data->len;) {
        const int part = (int)(data->len - sent < (1 << 30) ? data->len - sent : (1 << 30));
        const int put = PQputCopyData(conn, data->bytes + sent, part);
        if (put < 0) return end_copy(q, "the connection failed");
        if (put > 0) {
            sent += part;
            continue;
        }
        if (sl_wait_fd(PQsocket(conn), SL_TO_WRITE, SL_PG_LOOK_AGAIN_NS) == SL_CANCELLED) return end_copy(q, "it was cancelled");
    }
    /* As far as the socket takes it now, so a slow server makes this wait rather than libpq's buffer grow, reading what the server says
       meanwhile so that neither waits for the other. */
    for (;;) {
        const int left = PQflush(conn);
        if (left == 0) return STEP_COPY_IN;
        if (left < 0 || !PQconsumeInput(conn)) return end_copy(q, "the connection failed");
        if (sl_wait_fd(PQsocket(conn), SL_TO_WRITE, SL_PG_LOOK_AGAIN_NS) == SL_CANCELLED) return end_copy(q, "it was cancelled");
    }
}

int64_t sl_dyn_copy_end(DynamicHandle *q) { return q->copy_in ? end_copy(q, NULL) : STEP_FAILED; }

/* What it holds of its own stays until its last reference goes, so `next` after it is only the end. */
void sl_dyn_close(DynamicHandle *q) {
    end_now(q);
    q->batch.rows = q->batch.cells = q->batch.used = 0;
    q->failure_due = false;
}

/* Its last reference, closed or not. A release mustn't wait, so one that's still going is left holding the connection for the connection to end, by cancelling and
   reading the rest, before it's next used or as a pool or transaction takes it back. */
void sl_dyn_free(DynamicHandle *q) {
    if (q->db) {
        q->db->holder = NULL;
        q->db->stream_orphaned = true;
        q->db = NULL;
    }
    PQclear(q->columns);
    PQclear(q->failure);
    PQclear(q->held);
    free(q->send_error);
    free(q->tag);
    sl_dyn_rows_free(&q->batch);
    free(q);
}

int64_t sl_dyn_transaction(void *db) { return db ? sl_pg_transaction_status(db) : PQTRANS_UNKNOWN; }

int64_t sl_dyn_backend_pid(void *db) { return db ? PQbackendPID(((SlPgDb *)db)->conn) : 0; }

/* libpq calls this as it reads, in the middle of whatever's waiting on the connection. A server can send a lot in a loop, so past a megabyte nobody has asked for, the rest is dropped. */
enum { NOTICES_MOST = 1 << 20 };

static void keep_notice(void *arg, const PGresult *result) {
    SlPgDb *db = arg;
    const char *severity = PQresultErrorField(result, PG_DIAG_SEVERITY);
    const char *message = PQresultErrorField(result, PG_DIAG_MESSAGE_PRIMARY);
    if (!severity || !message) return;
    const size_t size = strlen(severity) + 2 + strlen(message) + 1;
    if (db->notices_used + size > NOTICES_MOST) return;
    if (db->notices_used + size > db->notices_room) {
        db->notices_room = db->notices_room * 2 > db->notices_used + size ? db->notices_room * 2 : db->notices_used + size + 4096;
        db->notices = must(realloc(db->notices, db->notices_room));
    }
    snprintf(db->notices + db->notices_used, size, "%s: %s", severity, message);
    db->notices_used += size;
}

void sl_dyn_keep_notices(void *db) {
    if (db) PQsetNoticeReceiver(((SlPgDb *)db)->conn, keep_notice, db);
}

SlString *sl_dyn_next_notice(void *connection) {
    SlPgDb *db = connection;
    if (!db) return sl_string_copy_valid("", 0);
    if (db->notices_read == db->notices_used) {
        db->notices_read = db->notices_used = 0;
        return sl_string_copy_valid("", 0);
    }
    const char *text = db->notices + db->notices_read;
    const size_t length = strlen(text);
    db->notices_read += length + 1;
    return sl_string_copy_valid(text, (int64_t)length);
}
