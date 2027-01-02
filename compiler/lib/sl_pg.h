/* What std/sql has in C for PostgreSQL, which generated code calls: see sl_sql.h for what it takes for granted. */
#ifndef SL_PG_H
#define SL_PG_H
#include "sl_sql.h"

typedef struct SlPgDb SlPgDb;
typedef struct SlPgRows SlPgRows;

/* NULL if it couldn't connect, and then the two below it say why. */
SlPgDb *sl_pg_connect(const char *url, int64_t statement_ms, int64_t lock_ms, int64_t idle_ms, const char *application_name, const char *oauth_token, const char *zone);
const char *sl_pg_connect_error(void);
const char *sl_pg_connect_state(void);
void sl_pg_close(SlPgDb *db);
bool sl_pg_healthy(SlPgDb *db);
bool sl_pg_ping(SlPgDb *db);
bool sl_pg_check(SlPgDb *db, int64_t ms);
void sl_pg_abandon(SlPgDb *db);

const char *sl_pg_error_state(SlPgDb *db);
const char *sl_pg_error_message(SlPgDb *db);
const char *sl_pg_error_constraint(SlPgDb *db);
const char *sl_pg_error_violation_state(SlPgDb *db);

/* A statement: its parameters as text, then the statement itself, by its number in the program. */
void sl_pg_param(SlPgDb *db, int64_t index, const char *value);
void sl_pg_deadline(SlPgDb *db, int64_t ms);
SlPgRows *sl_pg_run(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds);
int64_t sl_pg_rows(SlPgRows *rows);
int64_t sl_pg_affected(SlPgRows *rows);
const char *sl_pg_value(SlPgRows *rows, int64_t row, int64_t column);
void sl_pg_clear(SlPgRows *rows);

/* One that inserts a list of rows, whose values come between `rows_begin` and `rows_end`. */
void sl_pg_rows_begin(SlPgDb *db, int64_t first, const char *kinds, int64_t count, int64_t at);
void sl_pg_cell_int(SlPgDb *db, int64_t value);
void sl_pg_cell_float(SlPgDb *db, double value);
void sl_pg_cell_bool(SlPgDb *db, bool value);
void sl_pg_cell_text(SlPgDb *db, const char *text);
void sl_pg_cell_null(SlPgDb *db);
void sl_pg_rows_end(SlPgDb *db);
void sl_pg_rows_done(SlPgDb *db);

/* One whose rows are read a few at a time. */
int64_t sl_pg_stream(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds, int64_t fetch);
int64_t sl_pg_stream_next(SlPgDb *db, int64_t stream);
const char *sl_pg_stream_value(SlPgDb *db, int64_t row, int64_t column);
void sl_pg_stream_close(SlPgDb *db, int64_t stream);
SlDbReader *sl_pg_stream_reader(SlPgDb *db, int64_t stream);
void sl_pg_stream_drop(SlPgDb *db, int64_t stream);

bool sl_pg_in_transaction(SlPgDb *db);
bool sl_pg_begin(SlPgDb *db, int64_t isolation, bool read_only, int64_t statement_ms, int64_t lock_ms);
bool sl_pg_commit(SlPgDb *db);
void sl_pg_rollback(SlPgDb *db, bool nested);
void sl_pg_finish(SlPgDb *db);
bool sl_pg_savepoint(SlPgDb *db);
bool sl_pg_release(SlPgDb *db);

/* `db.migrate()`. */
bool sl_pg_ledger_open(SlPgDb *db);
const char *sl_pg_ledger_read(SlPgDb *db, const char *package, const char *database);
bool sl_pg_ledger_apply(SlPgDb *db, const char *package, const char *database, int64_t number, const char *checksum, const char *script);

/* A PostgreSQL array as text, which a list of parameters is sent as, and a list in a column comes as. */
int64_t sl_pg_array_count(const char *text);
const char *sl_pg_array_next(void);
bool sl_pg_array_end(const char *text);
const char *sl_pg_array_quote(const char *text);
#endif
