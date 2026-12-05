/* Ways to insert many rows into PostgreSQL, timed against each other in C on libpq, so each is only what it sends and what the server does.
   insert.slop times what a Sloppy program does. run.sh builds and runs both.

     candidates_pg URL [RUNS]

   Each line is a table, a row count, a case, a way, and the median and fastest of RUNS runs in milliseconds. */
#include <libpq-fe.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <arpa/inet.h>
#include <poll.h>

static PGconn *conn;
static int runs = 7;

static double now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static void must(PGresult *res, const char *what) {
    ExecStatusType s = PQresultStatus(res);
    if (s != PGRES_COMMAND_OK && s != PGRES_TUPLES_OK) {
        fprintf(stderr, "%s: %s", what, PQresultErrorMessage(res));
        exit(1);
    }
    PQclear(res);
}

static void exec(const char *sql) { must(PQexec(conn, sql), sql); }

/* A growing buffer. */
typedef struct {
    char *data;
    size_t used, room;
} Buf;

static void put(Buf *b, const void *data, size_t n) {
    if (b->used + n > b->room) {
        b->room = (b->used + n) * 2 + 256;
        b->data = realloc(b->data, b->room);
    }
    memcpy(b->data + b->used, data, n);
    b->used += n;
}
static void puts_(Buf *b, const char *s) { put(b, s, strlen(s)); }
static void put32(Buf *b, int32_t v) {
    uint32_t n = htonl((uint32_t)v);
    put(b, &n, 4);
}
static void put_byte(Buf *b, char c) { put(b, &c, 1); }

/* The rows: a narrow table of two numbers, and a wide one with text, a number, text that can be NULL, a float, a bool and a time. */
enum { NARROW, WIDE };
#define MAX_COLS 6
static const char *col_names[2] = {"a, b", "sku, qty, note, price, active, at"};
static const char *col_types[2][MAX_COLS] = {{"int8", "int8"}, {"text", "int8", "text", "float8", "bool", "timestamptz"}};
static const Oid col_oids[2][MAX_COLS] = {{20, 20}, {25, 20, 25, 701, 16, 1184}};
static const int widths[2] = {2, 6};
static const char *table_names[2] = {"narrow", "wide"};

/* 2026-11-18T10:00:00Z, in microseconds since 2000-01-01, PostgreSQL's epoch. */
#define BASE_MICROS 848311200000000LL

typedef struct {
    int64_t a, b;
    char sku[24], note[24];
    int has_note;
    int64_t qty;
    double price;
    int active;
    int64_t at; /* microseconds since 2000 */
} Row;

static Row *rows;

static void make_rows(int n, int offset) {
    for (int i = 0; i < n; i++) {
        Row *r = &rows[i];
        int k = i + offset;
        r->a = k;
        r->b = (int64_t)k * 7;
        snprintf(r->sku, sizeof r->sku, "sku-%d", k);
        r->has_note = k % 3 != 0;
        snprintf(r->note, sizeof r->note, "note %d", k);
        r->qty = k;
        r->price = k * 0.5 + 0.25;
        r->active = k % 2;
        r->at = BASE_MICROS + (int64_t)k * 1000001;
    }
}

/* A value's text form, as today's Sloppy code makes it. */
static void time_text(int64_t micros, char *out, size_t size) {
    time_t secs = (time_t)(micros / 1000000 + 946684800LL);
    struct tm tm;
    gmtime_r(&secs, &tm);
    snprintf(out, size, "%04d-%02d-%02dT%02d:%02d:%02d.%06lldZ", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, (long long)(micros % 1000000));
}

/* The text of row `i`'s column `c`, or NULL. */
static const char *cell_text(int t, int i, int c, char *tmp, size_t size) {
    Row *r = &rows[i];
    if (t == NARROW) {
        snprintf(tmp, size, "%lld", (long long)(c == 0 ? r->a : r->b));
        return tmp;
    }
    switch (c) {
    case 0: return r->sku;
    case 1: snprintf(tmp, size, "%lld", (long long)r->qty); return tmp;
    case 2: return r->has_note ? r->note : NULL;
    case 3: snprintf(tmp, size, "%.17g", r->price); return tmp;
    case 4: return r->active ? "true" : "false";
    default: time_text(r->at, tmp, size); return tmp;
    }
}

/* Row `i`'s column `c` in binary, with its length; -1 is NULL. */
static int cell_binary(int t, int i, int c, char *out) {
    Row *r = &rows[i];
    uint64_t v;
    if (t == NARROW) {
        v = (uint64_t)(c == 0 ? r->a : r->b);
    } else {
        switch (c) {
        case 0: memcpy(out, r->sku, strlen(r->sku)); return (int)strlen(r->sku); /* fits: callers only use it to copy */
        case 1: v = (uint64_t)r->qty; break;
        case 2:
            if (!r->has_note) return -1;
            memcpy(out, r->note, strlen(r->note));
            return (int)strlen(r->note);
        case 3: memcpy(&v, &r->price, 8); break;
        case 4: out[0] = (char)r->active; return 1;
        default: v = (uint64_t)r->at; break;
        }
    }
    uint32_t hi = htonl((uint32_t)(v >> 32)), lo = htonl((uint32_t)v);
    memcpy(out, &hi, 4);
    memcpy(out + 4, &lo, 4);
    return 8;
}

/* One column as an array, in text: what `__pgColumn` makes. */
static void array_text(Buf *b, int t, int c, int from, int n) {
    char tmp[64];
    put_byte(b, '{');
    for (int i = from; i < from + n; i++) {
        if (i > from) put_byte(b, ',');
        const char *text = cell_text(t, i, c, tmp, sizeof tmp);
        if (!text) {
            puts_(b, "NULL");
            continue;
        }
        put_byte(b, '"');
        for (const char *at = text; *at; at++) {
            if (*at == '"' || *at == '\\') put_byte(b, '\\');
            put_byte(b, *at);
        }
        put_byte(b, '"');
    }
    put_byte(b, '}');
    put_byte(b, 0);
}

/* One column as an array, in binary: dimensions, whether any is NULL, the element's type, then each element after its length. */
static void array_binary(Buf *b, int t, int c, int from, int n) {
    char cell[64];
    int has_null = 0;
    if (t == WIDE && c == 2)
        for (int i = from; i < from + n; i++) has_null |= !rows[i].has_note;
    if (n == 0) {
        put32(b, 0);
        put32(b, 0);
        put32(b, (int32_t)col_oids[t][c]);
        return;
    }
    put32(b, 1);
    put32(b, has_null);
    put32(b, (int32_t)col_oids[t][c]);
    put32(b, n);
    put32(b, 1);
    for (int i = from; i < from + n; i++) {
        int len = cell_binary(t, i, c, cell);
        put32(b, len);
        if (len > 0) put(b, cell, (size_t)len);
    }
}

typedef enum { PLAIN, RETURNING, CONFLICT } Case;
static const char *case_names[] = {"plain", "returning", "on conflict"};

static const char *tail(int t, Case k) {
    if (k == RETURNING) return " returning id";
    if (k == CONFLICT) return t == WIDE ? " on conflict (sku) do update set qty = excluded.qty returning id" : " on conflict (a) do update set b = excluded.b returning id";
    return "";
}

/* What the statement gives back is read, as a program would, so a way with `returning` pays for its rows. */
static int64_t take(PGresult *res) {
    int64_t sum = 0;
    for (int i = 0; i < PQntuples(res); i++) sum += atoll(PQgetvalue(res, i, 0));
    return sum;
}

static void reset(int t, Case k, int n) {
    char sql[256];
    snprintf(sql, sizeof sql, "truncate %s restart identity", table_names[t]);
    exec(sql);
    /* Half the rows are there already, so half conflict. */
    if (k == CONFLICT) {
        snprintf(sql, sizeof sql, "insert into %s (%s) select %s from %s_seed where k %% 2 = 0 and k < %d", table_names[t], col_names[t], col_names[t], table_names[t], n);
        exec(sql);
    }
    exec("checkpoint");
}

/* Each name is prepared once on the connection. */
static char *prepared_names[256];
static int prepared_count;

static void prepare(const char *name, const char *sql) {
    for (int i = 0; i < prepared_count; i++)
        if (strcmp(prepared_names[i], name) == 0) return;
    prepared_names[prepared_count++] = strdup(name);
    PGresult *res = PQprepare(conn, name, sql, 0, NULL);
    must(res, "prepare");
}

/* Today's way and its binary twin: one statement over a list per column. */
static void unnest_way(int t, Case k, int n, int binary) {
    static char name[64];
    snprintf(name, sizeof name, "unnest_%d_%d_%d", t, k, binary);
    Buf arrays[MAX_COLS] = {0};
    const char *values[MAX_COLS];
    int lengths[MAX_COLS], formats[MAX_COLS];
    for (int c = 0; c < widths[t]; c++) {
        if (binary)
            array_binary(&arrays[c], t, c, 0, n);
        else
            array_text(&arrays[c], t, c, 0, n);
        values[c] = arrays[c].data;
        lengths[c] = (int)arrays[c].used;
        formats[c] = binary;
    }
    PGresult *res = PQexecPrepared(conn, name, widths[t], values, lengths, formats, 0);
    take(res);
    must(res, "unnest");
    for (int c = 0; c < widths[t]; c++) free(arrays[c].data);
}

static void prepare_unnest(int t, Case k, int binary) {
    char name[64], sql[1024];
    snprintf(name, sizeof name, "unnest_%d_%d_%d", t, k, binary);
    int n = snprintf(sql, sizeof sql, "insert into %s (%s) select * from unnest(", table_names[t], col_names[t]);
    for (int c = 0; c < widths[t]; c++) n += snprintf(sql + n, sizeof sql - n, "%s$%d::%s[]", c ? ", " : "", c + 1, col_types[t][c]);
    snprintf(sql + n, sizeof sql - n, ")%s", tail(t, k));
    prepare(name, sql);
}

/* Multi-row VALUES of `chunk` rows a statement, each size prepared once, sent in a pipeline that's one implicit transaction. */
static void values_name(char *name, size_t size, int t, Case k, int rows_in, int binary) { snprintf(name, size, "values_%d_%d_%d_%d", t, k, rows_in, binary); }

static void prepare_values(int t, Case k, int rows_in, int binary) {
    char name[64];
    values_name(name, sizeof name, t, k, rows_in, binary);
    Buf sql = {0};
    char tmp[64];
    snprintf(tmp, sizeof tmp, "insert into %s (", table_names[t]);
    puts_(&sql, tmp);
    puts_(&sql, col_names[t]);
    puts_(&sql, ") values ");
    int p = 1;
    for (int r = 0; r < rows_in; r++) {
        puts_(&sql, r ? ", (" : "(");
        for (int c = 0; c < widths[t]; c++) {
            snprintf(tmp, sizeof tmp, "%s$%d::%s", c ? ", " : "", p++, col_types[t][c]);
            puts_(&sql, tmp);
        }
        put_byte(&sql, ')');
    }
    puts_(&sql, tail(t, k));
    put_byte(&sql, 0);
    prepare(name, sql.data);
    free(sql.data);
}

/* Reads the results of the statements sent so far, all of them if `block`, or only what's there already. */
static void read_ready(int sent, int *got, int block) {
    while (*got < sent) {
        if (!block) {
            if (!PQconsumeInput(conn)) {
                fprintf(stderr, "read: %s", PQerrorMessage(conn));
                exit(1);
            }
            if (PQisBusy(conn)) return;
        }
        PGresult *res = PQgetResult(conn);
        if (!res) {
            (*got)++;
            continue;
        }
        take(res);
        must(res, "values chunk");
    }
}

static void wait_socket(void) {
    struct pollfd p = {.fd = PQsocket(conn), .events = POLLIN | POLLOUT};
    poll(&p, 1, 100);
}

static void values_way(int t, Case k, int n, int chunk, int binary) {
    const int w = widths[t];
    const char **values = malloc(sizeof(char *) * (size_t)chunk * w);
    int *lengths = malloc(sizeof(int) * (size_t)chunk * w), *formats = malloc(sizeof(int) * (size_t)chunk * w);
    /* Each chunk's cells go into one buffer, and the pointers into it are made once it's done, as it may move. */
    Buf *bufs = calloc((size_t)(n + chunk - 1) / chunk + 1, sizeof(Buf));
    size_t *offsets = malloc(sizeof(size_t) * (size_t)chunk * w);
    PQenterPipelineMode(conn);
    PQsetnonblocking(conn, 1);
    int sent = 0, got = 0, chunks = 0;
    for (int from = 0; from < n; from += chunk) {
        int count = n - from < chunk ? n - from : chunk;
        Buf *b = &bufs[chunks++];
        char tmp[64];
        for (int i = from; i < from + count; i++) {
            for (int c = 0; c < w; c++) {
                int at = (i - from) * w + c;
                formats[at] = binary;
                if (binary) {
                    int len = cell_binary(t, i, c, tmp);
                    offsets[at] = len < 0 ? (size_t)-1 : b->used;
                    lengths[at] = len < 0 ? 0 : len;
                    if (len > 0) put(b, tmp, (size_t)len);
                } else {
                    const char *text = cell_text(t, i, c, tmp, sizeof tmp);
                    offsets[at] = text ? b->used : (size_t)-1;
                    lengths[at] = 0;
                    if (text) put(b, text, strlen(text) + 1);
                }
            }
        }
        for (int at = 0; at < count * w; at++) values[at] = offsets[at] == (size_t)-1 ? NULL : b->data + offsets[at];
        char name[64];
        values_name(name, sizeof name, t, k, count, binary);
        if (!PQsendQueryPrepared(conn, name, count * w, values, lengths, formats, 0)) {
            fprintf(stderr, "send: %s", PQerrorMessage(conn));
            exit(1);
        }
        sent++;
        /* What's come back is read as it comes, or the server could wait to send it while this waits to send more. */
        read_ready(sent, &got, 0);
    }
    PQpipelineSync(conn);
    while (PQflush(conn) > 0) {
        read_ready(sent, &got, 0);
        wait_socket();
    }
    read_ready(sent, &got, 1);
    PQsetnonblocking(conn, 0);
    PGresult *sync = PQgetResult(conn);
    if (PQresultStatus(sync) != PGRES_PIPELINE_SYNC) {
        fprintf(stderr, "expected a sync\n");
        exit(1);
    }
    PQclear(sync);
    PQexitPipelineMode(conn);
    for (int c = 0; c < chunks; c++) free(bufs[c].data);
    free(bufs);
    free(values);
    free(lengths);
    free(formats);
    free(offsets);
}

/* COPY, for when nothing comes back and nothing can conflict. */
static void copy_way(int t, int n, int binary) {
    char sql[256];
    snprintf(sql, sizeof sql, "copy %s (%s) from stdin%s", table_names[t], col_names[t], binary ? " (format binary)" : "");
    PGresult *res = PQexec(conn, sql);
    if (PQresultStatus(res) != PGRES_COPY_IN) must(res, sql);
    PQclear(res);
    Buf b = {0};
    if (binary) {
        put(&b, "PGCOPY\n\377\r\n\0", 11);
        put32(&b, 0);
        put32(&b, 0);
    }
    char tmp[64];
    for (int i = 0; i < n; i++) {
        if (binary) {
            uint16_t count = htons((uint16_t)widths[t]);
            put(&b, &count, 2);
            for (int c = 0; c < widths[t]; c++) {
                int len = cell_binary(t, i, c, tmp);
                put32(&b, len);
                if (len > 0) put(&b, tmp, (size_t)len);
            }
        } else {
            for (int c = 0; c < widths[t]; c++) {
                if (c) put_byte(&b, '\t');
                const char *text = cell_text(t, i, c, tmp, sizeof tmp);
                if (!text) {
                    puts_(&b, "\\N");
                    continue;
                }
                for (const char *at = text; *at; at++) {
                    if (*at == '\\' || *at == '\t' || *at == '\n' || *at == '\r') put_byte(&b, '\\');
                    put_byte(&b, *at);
                }
            }
            put_byte(&b, '\n');
        }
        /* Sent a piece at a time, as one would with many rows. */
        if (b.used > 1 << 16) {
            PQputCopyData(conn, b.data, (int)b.used);
            b.used = 0;
        }
    }
    if (binary) {
        uint16_t end = 0xffff;
        put(&b, &end, 2);
    }
    if (b.used) PQputCopyData(conn, b.data, (int)b.used);
    PQputCopyEnd(conn, NULL);
    must(PQgetResult(conn), "copy");
    while ((res = PQgetResult(conn))) PQclear(res);
    free(b.data);
}

/* A loop of single inserts in a transaction, prepared once, one round trip each. */
static void loop_way(int t, Case k, int n) {
    char name[64];
    values_name(name, sizeof name, t, k, 1, 0);
    exec("begin");
    char tmp[MAX_COLS][64];
    const char *values[MAX_COLS];
    for (int i = 0; i < n; i++) {
        for (int c = 0; c < widths[t]; c++) values[c] = cell_text(t, i, c, tmp[c], sizeof tmp[c]);
        PGresult *res = PQexecPrepared(conn, name, widths[t], values, NULL, NULL, 0);
        take(res);
        must(res, "loop");
    }
    exec("commit");
}

/* Where today's time goes: the server reading the arrays and nothing else, and the insert of rows already in the server. */
static void parse_only(int t, int n, int binary) {
    char name[64], sql[512];
    snprintf(name, sizeof name, "parse_%d_%d", t, binary);
    Buf arrays[MAX_COLS] = {0};
    const char *values[MAX_COLS];
    int lengths[MAX_COLS], formats[MAX_COLS];
    for (int c = 0; c < widths[t]; c++) {
        if (binary)
            array_binary(&arrays[c], t, c, 0, n);
        else
            array_text(&arrays[c], t, c, 0, n);
        values[c] = arrays[c].data;
        lengths[c] = (int)arrays[c].used;
        formats[c] = binary;
    }
    (void)sql;
    PGresult *res = PQexecPrepared(conn, name, widths[t], values, lengths, formats, 0);
    must(res, "parse only");
    for (int c = 0; c < widths[t]; c++) free(arrays[c].data);
}

static void prepare_parse(int t, int binary) {
    char name[64], sql[512];
    snprintf(name, sizeof name, "parse_%d_%d", t, binary);
    /* Each array's own length, so all of them are read and nothing else is done. */
    int n = snprintf(sql, sizeof sql, "select ");
    for (int c = 0; c < widths[t]; c++) n += snprintf(sql + n, sizeof sql - n, "%scardinality($%d::%s[])", c ? " + " : "", c + 1, col_types[t][c]);
    prepare(name, sql);
}

static void staged(int t, Case k, int n) {
    char sql[512];
    snprintf(sql, sizeof sql, "insert into %s (%s) select %s from %s_seed where k < %d%s", table_names[t], col_names[t], col_names[t], table_names[t], n, tail(t, k));
    PGresult *res = PQexec(conn, sql);
    take(res);
    must(res, "staged");
}

/* Building the arrays alone, on this side, so it can be told apart from what the server does. */
static void build_only(int t, int n, int binary) {
    Buf arrays[MAX_COLS] = {0};
    for (int c = 0; c < widths[t]; c++) {
        if (binary)
            array_binary(&arrays[c], t, c, 0, n);
        else
            array_text(&arrays[c], t, c, 0, n);
        free(arrays[c].data);
    }
}

typedef enum { W_UNNEST_TEXT, W_UNNEST_BINARY, W_VALUES_TEXT, W_VALUES_BINARY, W_COPY_TEXT, W_COPY_BINARY, W_LOOP, W_PIPELINED_SINGLE, W_PARSE_TEXT, W_PARSE_BINARY, W_STAGED, W_BUILD_TEXT, W_BUILD_BINARY } Way;
static const char *way_names[] = {"unnest text", "unnest binary", "values chunks text", "values chunks binary", "copy text", "copy binary", "loop of single inserts", "pipelined single inserts", "server reads text arrays only", "server reads binary arrays only", "insert from a table already there", "client builds text arrays only", "client builds binary arrays only"};

static int chunk_for(int t) {
    /* Drizzle's rule of thumb: as many rows as keep a statement's parameters near a few thousand. */
    return t == NARROW ? 1000 : 500;
}

static int cmp(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

static const char *url;

/* Each case has a connection of its own, with only what it runs prepared on it, as insert.slop does. A server process's memory remembers what it has
   done: on a server built on musl, as the Alpine images are, `on conflict` ran twice as fast on a connection that had run the narrow table's cases
   first, as each row's check of the unique index takes memory that musl gives back to the system and has to take again. */
static void connect_for(int t, Case k, Way w, int n, int chunk) {
    if (conn) PQfinish(conn);
    conn = PQconnectdb(url);
    if (PQstatus(conn) != CONNECTION_OK) {
        fprintf(stderr, "%s", PQerrorMessage(conn));
        exit(1);
    }
    for (int i = 0; i < prepared_count; i++) free(prepared_names[i]);
    prepared_count = 0;
    exec("set client_min_messages = warning");
    switch (w) {
    case W_UNNEST_TEXT: prepare_unnest(t, k, 0); break;
    case W_UNNEST_BINARY: prepare_unnest(t, k, 1); break;
    case W_VALUES_TEXT:
    case W_VALUES_BINARY:
        prepare_values(t, k, chunk, w == W_VALUES_BINARY);
        if (n % chunk) prepare_values(t, k, n % chunk, w == W_VALUES_BINARY);
        break;
    case W_LOOP:
    case W_PIPELINED_SINGLE: prepare_values(t, k, 1, 0); break;
    case W_PARSE_TEXT: prepare_parse(t, 0); break;
    case W_PARSE_BINARY: prepare_parse(t, 1); break;
    default: break;
    }
}

static void time_way(int t, int n, Case k, Way w, int chunk) {
    double times[64];
    connect_for(t, k, w, n, chunk);
    for (int r = 0; r < runs + 1; r++) {
        int touches = w != W_PARSE_TEXT && w != W_PARSE_BINARY && w != W_BUILD_TEXT && w != W_BUILD_BINARY;
        if (touches) reset(t, k, n);
        double start = now_ms();
        switch (w) {
        case W_UNNEST_TEXT: unnest_way(t, k, n, 0); break;
        case W_UNNEST_BINARY: unnest_way(t, k, n, 1); break;
        case W_VALUES_TEXT: values_way(t, k, n, chunk, 0); break;
        case W_VALUES_BINARY: values_way(t, k, n, chunk, 1); break;
        case W_COPY_TEXT: copy_way(t, n, 0); break;
        case W_COPY_BINARY: copy_way(t, n, 1); break;
        case W_LOOP: loop_way(t, k, n); break;
        case W_PIPELINED_SINGLE: values_way(t, k, n, 1, 0); break;
        case W_PARSE_TEXT: parse_only(t, n, 0); break;
        case W_PARSE_BINARY: parse_only(t, n, 1); break;
        case W_STAGED: staged(t, k, n); break;
        case W_BUILD_TEXT: build_only(t, n, 0); break;
        case W_BUILD_BINARY: build_only(t, n, 1); break;
        }
        double took = now_ms() - start;
        /* The first is a warm-up. */
        if (r > 0) times[r - 1] = took;
    }
    qsort(times, (size_t)runs, sizeof(double), cmp);
    char label[64];
    snprintf(label, sizeof label, "%s%s", way_names[w], "");
    if (w == W_VALUES_TEXT || w == W_VALUES_BINARY) snprintf(label, sizeof label, "%s of %d", way_names[w], chunk);
    printf("%s\t%d\t%s\t%s\t%.1f\t%.1f\n", table_names[t], n, case_names[k], label, times[runs / 2], times[0]);
    fflush(stdout);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: candidates_pg URL [RUNS] [ONLY-ROWS]\n");
        return 2;
    }
    if (argc > 2) runs = atoi(argv[2]);
    int only_rows = argc > 3 ? atoi(argv[3]) : 0;
    url = argv[1];
    conn = PQconnectdb(url);
    if (PQstatus(conn) != CONNECTION_OK) {
        fprintf(stderr, "%s", PQerrorMessage(conn));
        return 1;
    }
    exec("set client_min_messages = warning");
    exec("drop table if exists narrow, wide, narrow_seed, wide_seed");
    exec("create table narrow (id bigint generated always as identity primary key, a int8 not null, b int8 not null)");
    exec("create table wide (id bigint generated always as identity primary key, sku text not null unique, qty int8 not null, note text, price float8 not null, active bool not null, at timestamptz not null)");
    rows = calloc(100000, sizeof(Row));
    make_rows(100000, 0);
    /* The same rows, already in the server, for the conflicting half and for timing the insert alone. */
    exec("create table narrow_seed as select k, k::int8 as a, (k * 7)::int8 as b from generate_series(0, 99999) k");
    exec("create table wide_seed as select k, 'sku-' || k as sku, k::int8 as qty, case when k % 3 = 0 then null else 'note ' || k end as note, k * 0.5 + 0.25 as price, k % 2 = 1 as active, "
         "'2026-11-18T10:00:00Z'::timestamptz + make_interval(secs => k * 1.000001) as at from generate_series(0, 99999) k");
    exec("analyze narrow_seed");
    exec("analyze wide_seed");
    const int counts[] = {10000, 100000};
    for (int t = 0; t < 2; t++) {
        for (int ci = 0; ci < 2; ci++) {
            int n = counts[ci];
            if (only_rows && n != only_rows) continue;
            int chunk = chunk_for(t);
            /* Only the wide table has a key to conflict on. */
            for (Case k = PLAIN; k <= (t == WIDE ? CONFLICT : RETURNING); k++) {
                time_way(t, n, k, W_UNNEST_TEXT, 0);
                time_way(t, n, k, W_UNNEST_BINARY, 0);
                time_way(t, n, k, W_VALUES_TEXT, chunk);
                time_way(t, n, k, W_VALUES_BINARY, chunk);
                if (k == PLAIN) {
                    time_way(t, n, k, W_COPY_TEXT, 0);
                    time_way(t, n, k, W_COPY_BINARY, 0);
                }
                if (n == 10000 && k != CONFLICT) {
                    time_way(t, n, k, W_LOOP, 0);
                    time_way(t, n, k, W_PIPELINED_SINGLE, 0);
                }
                time_way(t, n, k, W_STAGED, 0);
            }
            time_way(t, n, PLAIN, W_PARSE_TEXT, 0);
            time_way(t, n, PLAIN, W_PARSE_BINARY, 0);
            time_way(t, n, PLAIN, W_BUILD_TEXT, 0);
            time_way(t, n, PLAIN, W_BUILD_BINARY, 0);
        }
    }
    exec("drop table narrow, wide, narrow_seed, wide_seed");
    PQfinish(conn);
    return 0;
}
