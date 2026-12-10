/* PostgreSQL servers on 127.0.0.1 for tests that have no real one: three that never answer, for tests/run/pg_connect_timeout.slop and
   pg_connect_timeout_plain.slop, and one that answers just enough of the protocol for tests/run/pg_fake.slop. Each gives its port. */
#ifndef FAKE_PG_H
#define FAKE_PG_H
#include <stdint.h>

/* Takes a connection and says nothing, as a server that's stuck would. */
int64_t fake_pg_silent(void);
/* Never finishes a connection, as a host that's gone: its queue is full, so the system drops what asks. */
int64_t fake_pg_gone(void);
/* Nothing's there, so a connection is refused at once. */
int64_t fake_pg_refusing(void);

/* Answers each connection on a thread of its own. A `select` has one text column, named by what follows `select`, and gives the rows 1 and 2, except as
   fake_pg_rows says. One with `from stdin` asks for a COPY's rows and refuses what it gets, and anything else just completes. Its transactions are as real
   ones are: begun, failed and ended. A statement prepared before an `alter table` that reads `plan_changes` fails with 0A000, one that reads `slow_prepare`
   takes 300 ms to prepare, and a cancel is counted and does nothing. */
int64_t fake_pg_serve(void);
/* What the last connection's startup packet said its `client_encoding` was, or "" if it didn't. */
const char *fake_pg_client_encoding(void);
/* How many times a statement that reads `slow_prepare` has been run, and how many cancels have come. */
int64_t fake_pg_slow_ran(void);
int64_t fake_pg_cancelled(void);
/* The parameters of the last statement run that writes `text_array`, each one's text or (null), with ` | ` between. */
const char *fake_pg_last_written(void);
/* What a `select` from `pg_constraint` gives from now on: each line of `rows` a row of one column. "" gives none. */
void fake_pg_set_constraints(const char *rows);
/* From now on a query sent on its own, not prepared, gets no answer, as a `select 1` that checks a connection. */
void fake_pg_stop_answering(void);
#endif
