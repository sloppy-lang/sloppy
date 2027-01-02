/* The inside of sl_pg.c, for the C that `notify` and `dynamicsql` have for PostgreSQL. */
#ifndef SL_PG_OWN_H
#define SL_PG_OWN_H
#include "sl_pg.h"
#include "sloppy.h"
/* Debian and Ubuntu have it in a folder of its own. */
#if !__has_include(<libpq-fe.h>) && __has_include(<postgresql/libpq-fe.h>)
#include <postgresql/libpq-fe.h>
#else
#include <libpq-fe.h>
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* A statement's first use, and a transaction's `begin`, go in libpq's pipeline mode, with what comes after them in the same round trip. */
#ifndef LIBPQ_HAS_PIPELINING
#error "this libpq is older than PostgreSQL 14's, which is the first with the pipeline mode that SQL here needs"
#endif

#define SL_PG_MAX_PARAMS 256

struct SlPgList;

struct SlPgDb {
    int engine; /* 'p', first, so sl_sql.c can tell */
    PGconn *conn;
    uint8_t *prepared;
    int64_t prepared_size;
    char *params[SL_PG_MAX_PARAMS];
    char state[6];
    char *message;
    char *constraint;
    int64_t stream;   /* the number of the stream that has this connection, or 0 */
    int64_t streams;  /* how many there have been, to number the next */
    bool stream_in_transaction;
    bool stream_orphaned; /* what has the connection was dropped before it ended, so the next thing to use it ends it first */
    SlDbReader *reader;   /* the typed stream's, while it's going */
    /* What holds the connection with a statement of its own, as `import std/dynamicsql`'s query does, and what ends it: when the connection is taken back, or
       with `closing` when it's closed, and then the holder lets go of this pointer too. NULL for none, as with a typed stream. */
    void *holder;
    void (*end_holder)(void *holder, bool closing);
    PGresult *batch;  /* the stream's rows being read */
    uint64_t deadline_ns; /* when the next statement is cancelled, from `.timeout(...)`, or 0 */
    bool timed_out;
    bool stopped;  /* its task was cancelled while the statement waited, so nobody will take what it gives */
    bool checking; /* in `sl_pg_check`, whose statement isn't cancelled if it's late or stopped: the connection is given up on instead */
    pid_t pid; /* the process that opened it, the only one that can end it */
    char *notices; /* what the server said, each ended by a 0, for dynamicsql's `keepNotices`. Only a program that asks has these */
    size_t notices_used, notices_read, notices_room;
    struct SlPgList *list;         /* the list of rows being built, see sl_pg_rows_begin */
    int lengths[SL_PG_MAX_PARAMS]; /* a binary parameter's length */
    int formats[SL_PG_MAX_PARAMS]; /* 1 for a binary one, which only a list of rows sends, until its statement is over */
    FILE *trace; /* where `SLOPPY_PG_TRACE` has libpq write what's said on the connection, or NULL */
    /* What's sent ahead of the next statement, in the same round trip: a transaction's `begin` and `set local`s, and savepoints and their releases. Each ends with
       a 0. See sl_pg_begin. */
    char *pending;
    size_t pending_used, pending_room;
    bool begin_pending; /* the transaction's `begin` is in `pending`, so the server doesn't know of it yet */
    bool pipelined;     /* the stream's statement went in pipeline mode, behind what was pending, which is left once it ends */
};

struct SlPgRows {
    PGresult *result;
};

/* How long a wait on the socket is before it's read anyway. TLS can hold data that it has read already, which the socket says nothing about. */
#define SL_PG_LOOK_AGAIN_NS 100000000ull

/* One statement's waits, from when it's sent until its results are over. */
typedef struct SlPgWait {
    bool cancelling;
    bool sending;     /* a cancel is on its way, as at most one is at a time */
    int arrived;      /* and this can be read once it has got there */
    uint64_t again;   /* when another is sent, if the statement still hasn't answered */
    int sent;         /* how many have been */
    uint64_t give_up; /* when the connection is given up on, if it still hasn't */
} SlPgWait;
bool sl_pg_ready(SlPgDb *db, SlPgWait *wait);
void sl_pg_begin_cancel(SlPgDb *db, SlPgWait *wait);
void sl_pg_wait_end(SlPgDb *db, SlPgWait *wait);
SlWaited sl_pg_copy_wait(PGconn *conn, bool anyway);

PGTransactionStatusType sl_pg_transaction_status(SlPgDb *db);
bool sl_pg_streaming(SlPgDb *db);
PGresult *sl_pg_settle(SlPgDb *db);
PGresult *sl_pg_collect(SlPgDb *db, int sent);
void sl_pg_note(SlPgDb *db, const char *state, const char *message, const char *constraint);
void sl_pg_note_result(SlPgDb *db, PGresult *res);
#endif
