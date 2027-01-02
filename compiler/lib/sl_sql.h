/* What std/sql has in C whichever database engine a program uses.

   The generated code calls each engine's own functions, which sl_sqlite.h and sl_pg.h declare with the same names after `sl_sqlite_` and `sl_pg_`. It takes this
   for granted of them, which a change there has to keep:

   - A connection starts with an `int` that says which engine it's for, 's' or 'p'. What takes a `void *db` here looks at it.
   - What `run` returns is the caller's until `clear`. It's NULL if the statement failed, and then the error functions say why, or if the task was cancelled.
   - `value` doesn't wait and can't panic, and what it returns stays as it is until `clear`. The compiler leaves out the check for a panic after it.
   - What waits is known to the compiler by name, as it refuses to wait in some places: see `c_that_waits` in src/waits.odin, and `waits_elsewhere` in
     src/lint_undone.odin. */
#ifndef SL_SQL_H
#define SL_SQL_H
#include <stdbool.h>
#include <stdint.h>

/* What a typed stream's `DbStream` holds, which is dropped with it: the connection until the stream ends or the connection closes, which forget it, and which
   stream it reads. A drop can't wait, so it only tells a connection that still has the stream, which ends it without waiting or before its next statement. */
typedef struct SlDbReader {
    void *db;
    int64_t stream;
} SlDbReader;

void sl_db_close(void *db);
bool sl_db_healthy(void *db);
bool sl_db_ping(void *db);
bool sl_db_check(void *db, int64_t ms);
void sl_db_abandon(void *db);
bool sl_db_in_transaction(void *db);
void sl_db_rollback(void *db, bool nested);
void sl_db_finish(void *db);
int64_t sl_db_stream_next(void *db, int64_t stream);
const char *sl_db_stream_value(void *db, int64_t row, int64_t column);
void sl_db_stream_close(void *db, int64_t stream);
SlDbReader *sl_db_stream_reader(void *db, int64_t stream);
void sl_db_stream_drop(SlDbReader *reader);
const char *sl_db_error_state(void *db);
const char *sl_db_error_message(void *db);

/* For a pool. */
int64_t sl_db_clock_ms(void);
int64_t sl_db_pid(void);
int64_t sl_db_cpus(void);
int64_t sl_db_pool_id(void);
void *sl_db_pool_here(int64_t id);
void sl_db_pool_keep(int64_t id, void *state);
void sl_db_pool_forget(int64_t id);

bool sl_db_is_int(const char *text);
int64_t sl_db_to_int(const char *text);
bool sl_db_is_float(const char *text);
double sl_db_to_float(const char *text);
#endif
