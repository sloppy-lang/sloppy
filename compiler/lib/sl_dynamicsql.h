/* What `import std/dynamicsql` keeps in C. See lib/dynamicsql.slop. A program links sl_dynamicsql.c and the part for its engine,
   sl_dynamicsql_postgres.c or sl_dynamicsql_sqlite.c, which each have every function here. A `Db` is either engine's connection. */
#ifndef SL_DYNAMICSQL_H
#define SL_DYNAMICSQL_H

#include "sloppy.h"

typedef struct DynamicHandle DynamicHandle;

/* The parameters are the ones the engine's `param` left on the connection. `db` is NULL once `close` has been called on it. While the query
   runs it holds the connection, and the connection tells it when it's taken back or closed, so neither outlives the other's pointer. `refusal` is why the text
   or a parameter can't be sent, or "" if they can. With one, nothing is sent, and the query fails with it as the message and 22021 as the state. */
DynamicHandle *sl_dyn_start(void *db, SlString *sql, int64_t params, const SlString *refusal);
void sl_dyn_param(void *db, int64_t index, const SlString *value); /* the engine's `param`, which does nothing on a closed one, so `sl_dyn_start` can say so */
/* 0 for the end, 1 for columns, 2 for rows, 3 for a statement's end, 4 for a failure, 5 for part of a COPY's data. */
int64_t sl_dyn_next(DynamicHandle *q, int64_t rows);
SlString *sl_dyn_take_copy(DynamicHandle *q);
/* A COPY ... FROM STDIN started with `sl_dyn_start`: 6 while it takes rows, 3 once it has ended, 4 for a failure. */
int64_t sl_dyn_copy_wait(DynamicHandle *q);
int64_t sl_dyn_copy_send(DynamicHandle *q, const SlString *data);
int64_t sl_dyn_copy_end(DynamicHandle *q);
int64_t sl_dyn_column_count(DynamicHandle *q);
SlString *sl_dyn_column_name(DynamicHandle *q, int64_t column);
int64_t sl_dyn_column_type(DynamicHandle *q, int64_t column);
SlString *sl_dyn_column_type_name(DynamicHandle *q, int64_t column); /* SQLite's declared type, or what the first row holds */
int64_t sl_dyn_column_mod(DynamicHandle *q, int64_t column);
int64_t sl_dyn_column_table(DynamicHandle *q, int64_t column); /* the table's OID, or 0 */
int64_t sl_dyn_column_table_column(DynamicHandle *q, int64_t column); /* its number in that table, or 0 */
int64_t sl_dyn_rows_ready(DynamicHandle *q);
int64_t sl_dyn_width_ready(DynamicHandle *q);
SlString *sl_dyn_take_rows(DynamicHandle *q);
SlString *sl_dyn_tag(DynamicHandle *q);
int64_t sl_dyn_affected(DynamicHandle *q);
/* The state, message, detail, hint and position, then the severity, constraint, schema, table, column, data type and context, each "" when there's none. */
SlString *sl_dyn_error(DynamicHandle *q, int64_t field);
void sl_dyn_close(DynamicHandle *q); /* ends it, waiting for that if it must, and leaves the rest for `sl_dyn_free` */
void sl_dyn_free(DynamicHandle *q);  /* its last reference, which never waits */
SlString *sl_dyn_cell(const SlString *data, int64_t row, int64_t column); /* NULL for a NULL */
bool sl_dyn_cell_is_null(const SlString *data, int64_t row, int64_t column);
int64_t sl_dyn_transaction(void *db); /* libpq's PGTransactionStatusType, and PQTRANS_UNKNOWN for a closed one */
int64_t sl_dyn_backend_pid(void *db);
void sl_dyn_keep_notices(void *db);
SlString *sl_dyn_next_notice(void *db); /* "" when there are none left */

/* Rows being gathered into a batch, which `sl_dyn_rows_take` makes one object of. Whoever adds a row's `width` values counts it in `rows`. */
typedef struct SlDynRows {
    int64_t rows, cells;
    int width;
    uint32_t *ends;
    int64_t ends_room;
    char *values;
    int64_t used, room;
} SlDynRows;

/* The next value, NULL for a NULL. */
void sl_dyn_rows_add(SlDynRows *b, const char *value, int64_t length);
/* Room for `more` bytes past what's used, for whoever writes into `values` directly. */
void sl_dyn_rows_room(SlDynRows *b, int64_t more);
SlString *sl_dyn_rows_take(SlDynRows *b);
void sl_dyn_rows_free(SlDynRows *b);

#endif
