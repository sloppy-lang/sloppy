/* Asks a real PostgreSQL what the analyzer guessed. Usage: oracle URL < queries (separated by NUL bytes)
   For each query, one JSON line: the columns and parameters from Describe, then whether running it shows a
   NULL or a row count the analyzer ruled out. Everything is rolled back. */
#include <libpq-fe.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_OIDS 200000
static const char *base_names[MAX_OIDS];

static void json_string(const char *s) {
    putchar('"');
    for (; *s; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { putchar('\\'); putchar(c); }
        else if (c == '\n') fputs("\\n", stdout);
        else if (c < 0x20) printf("\\u%04x", c);
        else putchar(c);
    }
    putchar('"');
}

static const char *type_name(Oid oid) { return oid < MAX_OIDS && base_names[oid] ? base_names[oid] : "?"; }

/* A value the type will accept, so a query with parameters can run. `which` varies it. */
static const char *sample(const char *type, int which) {
    if (!strcmp(type, "int2") || !strcmp(type, "int4") || !strcmp(type, "int8") || !strcmp(type, "numeric") || !strcmp(type, "float4") || !strcmp(type, "float8") || !strcmp(type, "oid"))
        return which == 0 ? "1" : "2";
    if (!strcmp(type, "text") || !strcmp(type, "varchar") || !strcmp(type, "bpchar") || !strcmp(type, "name")) return which == 0 ? "a" : "b";
    if (!strcmp(type, "bool")) return which == 0 ? "t" : "f";
    if (!strcmp(type, "uuid")) return "00000000-0000-0000-0000-000000000001";
    if (!strcmp(type, "timestamp") || !strcmp(type, "timestamptz")) return "2026-01-01 00:00:00";
    if (!strcmp(type, "date")) return "2026-01-01";
    if (!strcmp(type, "time") || !strcmp(type, "timetz")) return "12:00:00";
    if (!strcmp(type, "interval")) return "1 day";
    if (!strcmp(type, "json") || !strcmp(type, "jsonb")) return "{\"a\":1}";
    if (!strcmp(type, "bytea")) return "\\x00";
    if (!strcmp(type, "inet") || !strcmp(type, "cidr")) return "127.0.0.1";
    if (type[0] == '_') {
        const char *e = type + 1;
        if (!strcmp(e, "int2") || !strcmp(e, "int4") || !strcmp(e, "int8") || !strcmp(e, "numeric") || !strcmp(e, "float8")) return "{1,2}";
        if (!strcmp(e, "text") || !strcmp(e, "varchar")) return "{a,b}";
        if (!strcmp(e, "bool")) return "{t}";
        return "{}";
    }
    return NULL;
}

/* Runs the prepared statement with parameters, and adds to what's been seen. */
static void run(PGconn *conn, int nparams, const char **values, int ncols, int *saw_null, long *max_rows, long *min_rows, int *ran, char *error, size_t error_size) {
    PQclear(PQexec(conn, "SAVEPOINT oracle"));
    PGresult *res = PQexecPrepared(conn, "q", nparams, values, NULL, NULL, 0);
    ExecStatusType status = PQresultStatus(res);
    if (status == PGRES_TUPLES_OK) {
        long rows = PQntuples(res);
        for (long r = 0; r < rows; r++)
            for (int c = 0; c < ncols && c < PQnfields(res); c++)
                if (PQgetisnull(res, r, c)) saw_null[c] = 1;
        if (!*ran || rows > *max_rows) *max_rows = rows;
        if (!*ran || rows < *min_rows) *min_rows = rows;
        *ran = 1;
    } else if (status == PGRES_COMMAND_OK) {
        *ran = 1;
    } else if (!error[0]) {
        snprintf(error, error_size, "%s", PQresultErrorField(res, PG_DIAG_SQLSTATE) ? PQresultErrorField(res, PG_DIAG_SQLSTATE) : "?");
    }
    PQclear(res);
    PQclear(PQexec(conn, "ROLLBACK TO SAVEPOINT oracle"));
}

int main(int argc, char **argv) {
    PGconn *conn = PQconnectdb(argv[1]);
    if (PQstatus(conn) != CONNECTION_OK) { fprintf(stderr, "%s", PQerrorMessage(conn)); return 2; }
    PQclear(PQexec(conn, "SET statement_timeout = 3000"));
    PQclear(PQexec(conn, "SET client_min_messages = error"));

    PGresult *types = PQexec(conn, "select t.oid, coalesce(b.typname, t.typname) from pg_type t left join pg_type b on b.oid = t.typbasetype");
    for (int i = 0; i < PQntuples(types); i++) {
        long oid = atol(PQgetvalue(types, i, 0));
        if (oid < MAX_OIDS) base_names[oid] = strdup(PQgetvalue(types, i, 1));
    }
    PQclear(types);

    size_t cap = 1 << 20, len = 0;
    char *input = malloc(cap);
    for (size_t n; (n = fread(input + len, 1, cap - len - 1, stdin)) > 0;) {
        len += n;
        if (len + 1 >= cap) input = realloc(input, cap *= 2);
    }
    input[len] = 0;

    for (char *query = input; query < input + len; query += strlen(query) + 1) {
        PQclear(PQexec(conn, "BEGIN"));
        PGresult *prep = PQprepare(conn, "q", query, 0, NULL);
        if (PQresultStatus(prep) != PGRES_COMMAND_OK) {
            const char *state = PQresultErrorField(prep, PG_DIAG_SQLSTATE);
            printf("{\"error\":");
            json_string(PQresultErrorMessage(prep));
            printf(",\"sqlstate\":");
            json_string(state ? state : "");
            printf("}\n");
            PQclear(prep);
            PQclear(PQexec(conn, "ROLLBACK"));
            continue;
        }
        PQclear(prep);
        PGresult *desc = PQdescribePrepared(conn, "q");
        int ncols = PQnfields(desc), nparams = PQnparams(desc);
        printf("{\"columns\":[");
        for (int c = 0; c < ncols; c++) {
            if (c) putchar(',');
            printf("{\"name\":");
            json_string(PQfname(desc, c));
            printf(",\"type\":");
            json_string(type_name(PQftype(desc, c)));
            putchar('}');
        }
        printf("],\"params\":[");
        for (int p = 0; p < nparams; p++) {
            if (p) putchar(',');
            json_string(type_name(PQparamtype(desc, p)));
        }
        printf("]");

        int *saw_null = calloc(ncols + 1, sizeof(int));
        long max_rows = 0, min_rows = 0;
        int ran = 0, runnable = 1;
        char error[32] = "";
        const char **values = calloc(nparams + 1, sizeof(char *));
        for (int which = 0; which < 2 && runnable; which++) {
            for (int p = 0; p < nparams; p++) {
                values[p] = sample(type_name(PQparamtype(desc, p)), which);
                if (!values[p]) runnable = 0;
            }
            if (runnable) run(conn, nparams, values, ncols, saw_null, &max_rows, &min_rows, &ran, error, sizeof error);
            if (nparams == 0) break;
        }
        printf(",\"ran\":%s,\"max_rows\":%ld,\"min_rows\":%ld,\"run_error\":", ran ? "true" : "false", max_rows, min_rows);
        json_string(error);
        printf(",\"saw_null\":[");
        for (int c = 0; c < ncols; c++) printf("%s%s", c ? "," : "", saw_null[c] ? "true" : "false");
        printf("]}\n");
        free(saw_null);
        free(values);
        PQclear(desc);
        PQclear(PQexec(conn, "ROLLBACK"));
        PQclear(PQexec(conn, "DEALLOCATE ALL")); /* prepared statements outlive a rollback */
    }
    PQfinish(conn);
    return 0;
}
