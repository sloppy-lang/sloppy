/* The inside of sl_sqlite.c, for the C that `notify` and `dynamicsql` have for SQLite. */
#ifndef SL_SQLITE_OWN_H
#define SL_SQLITE_OWN_H
#include "sl_sqlite.h"
#include "sloppy.h"
#include <sqlite3.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>

#define SL_SQLITE_MAX_PARAMS 256

struct SlSqliteDb {
    int engine; /* 's', first, so sl_sql.c can tell */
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
    bool stopped;            /* its task was cancelled while the statement waited, so nobody will take what it gives */
    bool watching;           /* the progress handler that stops it is installed */
    int64_t lock_ms;         /* how long another connection's lock is waited for */
    int64_t busy_before;     /* the lock timeout a transaction replaced, or -1 */
    bool away;               /* it's in a call that `sl_sqlite_away` made */
    bool parked;             /* its statement has given way, and is still in SQLite */
    bool on_disk;            /* it's a file, so a commit waits for the disk */
    uint64_t slice_ns;       /* when the statement that's running last gave way, or 0 if it hasn't been going long enough to ask */
    uint64_t busy_since;     /* when the lock being waited for was first asked for */
    /* What's called on the task once text run by `import std/dynamicsql` is back from a call that waited for the disk, or NULL. That library doesn't know whether
       the program imports `notify`, so it can't call what hands over the notes itself. */
    void (*came_back)(struct SlSqliteDb *db);
    sqlite3_stmt *begin, *commit; /* a write outside a transaction is put in one with these: see sl_sqlite_then_commit */
    bool query_only;         /* a read-only transaction set it */
    pid_t pid;               /* the process that opened it, the only one that can close it */
    struct SlSqliteList *list;  /* the list of rows being built, see sl_sqlite_rows_begin */
    sqlite3_stmt **chunked;     /* each query's statement of many rows, for a list of rows */
    int64_t chunked_size;
    char *not_wal;              /* why a file that was to be in WAL mode isn't, for a lock error to say, or NULL */
};

struct SlSqliteRows {
    int64_t rows, columns, affected, capacity;
    char **cells; /* rows * columns, and NULL is a NULL */
};

uint64_t sl_sqlite_now_ns(void);
void sl_sqlite_arm(SlSqliteDb *db);
void sl_sqlite_disarm(SlSqliteDb *db);
bool sl_sqlite_streaming(SlSqliteDb *db);
void sl_sqlite_note_error(SlSqliteDb *db);
int sl_sqlite_away(SlSqliteDb *db, int (*run)(void *), void *arg);
int sl_sqlite_commit_now(SlSqliteDb *db);
#endif
