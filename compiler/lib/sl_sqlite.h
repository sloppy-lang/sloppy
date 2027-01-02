/* What std/sql has in C for SQLite, which generated code calls: see sl_sql.h for what it takes for granted. */
#ifndef SL_SQLITE_H
#define SL_SQLITE_H
#include "sl_sql.h"

typedef struct SlSqliteDb SlSqliteDb;
typedef struct SlSqliteRows SlSqliteRows;

/* NULL if it couldn't be opened, and then `sl_sqlite_open_error` says why. */
SlSqliteDb *sl_sqlite_open(const char *path, int64_t statement_ms, int64_t lock_ms, bool wal);
const char *sl_sqlite_open_error(void);
void sl_sqlite_close(SlSqliteDb *db);
bool sl_sqlite_healthy(SlSqliteDb *db);
bool sl_sqlite_ping(SlSqliteDb *db);
bool sl_sqlite_check(SlSqliteDb *db, int64_t ms);
void sl_sqlite_abandon(SlSqliteDb *db);
void sl_sqlite_lock_timeout(SlSqliteDb *db, int64_t ms);

const char *sl_sqlite_error_state(SlSqliteDb *db);
const char *sl_sqlite_error_message(SlSqliteDb *db);
const char *sl_sqlite_error_constraint(SlSqliteDb *db);

/* A statement: its parameters as text, then the statement itself, by its number in the program. */
void sl_sqlite_param(SlSqliteDb *db, int64_t index, const char *value);
void sl_sqlite_deadline(SlSqliteDb *db, int64_t ms);
SlSqliteRows *sl_sqlite_run(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds);
int64_t sl_sqlite_rows(SlSqliteRows *rows);
int64_t sl_sqlite_affected(SlSqliteRows *rows);
const char *sl_sqlite_value(SlSqliteRows *rows, int64_t row, int64_t column);
void sl_sqlite_clear(SlSqliteRows *rows);

/* One that inserts a list of rows, whose values come between `rows_begin` and `rows_end`. */
void sl_sqlite_rows_begin(SlSqliteDb *db, int64_t first, const char *kinds, int64_t count, int64_t at);
void sl_sqlite_cell_int(SlSqliteDb *db, int64_t value);
void sl_sqlite_cell_float(SlSqliteDb *db, double value);
void sl_sqlite_cell_bool(SlSqliteDb *db, bool value);
void sl_sqlite_cell_text(SlSqliteDb *db, const char *text);
void sl_sqlite_cell_null(SlSqliteDb *db);
void sl_sqlite_rows_end(SlSqliteDb *db);
SlSqliteRows *sl_sqlite_run_rows(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds);
void sl_sqlite_rows_done(SlSqliteDb *db);

/* One whose rows are read a few at a time. */
int64_t sl_sqlite_stream(SlSqliteDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds, int64_t fetch);
int64_t sl_sqlite_stream_next(SlSqliteDb *db, int64_t stream);
const char *sl_sqlite_stream_value(SlSqliteDb *db, int64_t row, int64_t column);
void sl_sqlite_stream_close(SlSqliteDb *db, int64_t stream);
SlDbReader *sl_sqlite_stream_reader(SlSqliteDb *db, int64_t stream);
void sl_sqlite_stream_drop(SlSqliteDb *db, int64_t stream);

bool sl_sqlite_in_transaction(SlSqliteDb *db);
bool sl_sqlite_begin(SlSqliteDb *db, int64_t isolation, bool read_only, int64_t statement_ms, int64_t lock_ms);
bool sl_sqlite_commit(SlSqliteDb *db);
void sl_sqlite_rollback(SlSqliteDb *db, bool nested);
void sl_sqlite_finish(SlSqliteDb *db);
bool sl_sqlite_savepoint(SlSqliteDb *db);
bool sl_sqlite_release(SlSqliteDb *db);

/* `db.migrate()`. */
int64_t sl_sqlite_user_version(SlSqliteDb *db);
bool sl_sqlite_ledger_open(SlSqliteDb *db);
const char *sl_sqlite_ledger_read(SlSqliteDb *db, const char *package, const char *database);
bool sl_sqlite_ledger_apply(SlSqliteDb *db, const char *package, const char *database, int64_t number, const char *checksum, const char *script);

const char *sl_sqlite_json_quote(const char *text);
#endif
