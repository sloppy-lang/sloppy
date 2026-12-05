/* Ways to insert many rows into SQLite, in a file, timed against each other in C. insert_sqlite.slop times what a Sloppy program does.

     candidates_sqlite PATH [RUNS] [ONLY-ROWS]

   Each line is a table, a row count, a case, a way, and the median and fastest of RUNS runs in milliseconds. */
#include <sqlite3.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static sqlite3 *db;
static int runs = 7;

static double now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static void exec(const char *sql) {
    char *error = NULL;
    if (sqlite3_exec(db, sql, NULL, NULL, &error) != SQLITE_OK) {
        fprintf(stderr, "%s: %s\n", sql, error);
        exit(1);
    }
}

static sqlite3_stmt *prepare(const char *sql) {
    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v3(db, sql, -1, SQLITE_PREPARE_PERSISTENT, &stmt, NULL) != SQLITE_OK) {
        fprintf(stderr, "%s: %s\n", sql, sqlite3_errmsg(db));
        exit(1);
    }
    return stmt;
}

typedef struct {
    char *data;
    size_t used, room;
} Buf;

static void put(Buf *b, const char *s, size_t n) {
    if (b->used + n + 1 > b->room) {
        b->room = (b->used + n + 1) * 2 + 256;
        b->data = realloc(b->data, b->room);
    }
    memcpy(b->data + b->used, s, n);
    b->used += n;
    b->data[b->used] = 0;
}
static void puts_(Buf *b, const char *s) { put(b, s, strlen(s)); }

enum { NARROW, WIDE };
#define MAX_COLS 6
static const char *col_names[2] = {"a, b", "sku, qty, note, price, active, at"};
static const int widths[2] = {2, 6};
static const char *table_names[2] = {"narrow", "wide"};

typedef struct {
    int64_t a, b, qty;
    char sku[24], note[24], at[40];
    int has_note, active;
    double price;
} Row;

static Row *rows;

static void make_rows(int n) {
    for (int k = 0; k < n; k++) {
        Row *r = &rows[k];
        r->a = k;
        r->b = (int64_t)k * 7;
        snprintf(r->sku, sizeof r->sku, "sku-%d", k);
        r->has_note = k % 3 != 0;
        snprintf(r->note, sizeof r->note, "note %d", k);
        r->qty = k;
        r->price = k * 0.5 + 0.25;
        r->active = k % 2;
        int64_t micros = 1795514400000000LL + (int64_t)k * 1000001;
        time_t secs = (time_t)(micros / 1000000);
        struct tm tm;
        gmtime_r(&secs, &tm);
        snprintf(r->at, sizeof r->at, "%04d-%02d-%02dT%02d:%02d:%02d.%06lldZ", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, (long long)(micros % 1000000));
    }
}

typedef enum { PLAIN, RETURNING, CONFLICT } Case;
static const char *case_names[] = {"plain", "returning", "on conflict"};

static const char *tail(Case k) {
    if (k == RETURNING) return " returning id";
    if (k == CONFLICT) return " on conflict (sku) do update set qty = excluded.qty returning id";
    return "";
}

/* What comes back is read, as a program would. */
static int64_t sink;
static int step_all(sqlite3_stmt *stmt) {
    int rc;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) sink += sqlite3_column_int64(stmt, 0);
    return rc;
}

static void bind_row(sqlite3_stmt *stmt, int t, int i, int first) {
    Row *r = &rows[i];
    if (t == NARROW) {
        sqlite3_bind_int64(stmt, first, r->a);
        sqlite3_bind_int64(stmt, first + 1, r->b);
        return;
    }
    sqlite3_bind_text(stmt, first, r->sku, -1, SQLITE_STATIC);
    sqlite3_bind_int64(stmt, first + 1, r->qty);
    if (r->has_note)
        sqlite3_bind_text(stmt, first + 2, r->note, -1, SQLITE_STATIC);
    else
        sqlite3_bind_null(stmt, first + 2);
    sqlite3_bind_double(stmt, first + 3, r->price);
    sqlite3_bind_int(stmt, first + 4, r->active);
    sqlite3_bind_text(stmt, first + 5, r->at, -1, SQLITE_STATIC);
}

static void reset(int t, Case k, int n) {
    char sql[256];
    snprintf(sql, sizeof sql, "delete from %s", table_names[t]);
    exec(sql);
    if (k == CONFLICT) {
        exec("begin");
        sqlite3_stmt *stmt = prepare("insert into wide (sku, qty, note, price, active, at) values (?, ?, ?, ?, ?, ?)");
        for (int i = 0; i < n; i += 2) {
            bind_row(stmt, WIDE, i, 1);
            sqlite3_step(stmt);
            sqlite3_reset(stmt);
        }
        sqlite3_finalize(stmt);
        exec("commit");
    }
}

/* Today's way: one JSON parameter, read by `json_each`. */
static sqlite3_stmt *json_stmt[2][3];
static void json_way(int t, Case k, int n) {
    if (!json_stmt[t][k]) {
        char sql[512];
        int m = snprintf(sql, sizeof sql, "insert into %s (%s) select ", table_names[t], col_names[t]);
        for (int c = 0; c < widths[t]; c++) m += snprintf(sql + m, sizeof sql - m, "%svalue ->> %d as column%d", c ? ", " : "", c, c + 1);
        snprintf(sql + m, sizeof sql - m, " from json_each(?1) where true%s", tail(k));
        json_stmt[t][k] = prepare(sql);
    }
    Buf b = {0};
    char tmp[64];
    puts_(&b, "[");
    for (int i = 0; i < n; i++) {
        Row *r = &rows[i];
        if (i) puts_(&b, ",");
        if (t == NARROW) {
            snprintf(tmp, sizeof tmp, "[%lld,%lld]", (long long)r->a, (long long)r->b);
            puts_(&b, tmp);
            continue;
        }
        puts_(&b, "[\"");
        puts_(&b, r->sku);
        snprintf(tmp, sizeof tmp, "\",%lld,", (long long)r->qty);
        puts_(&b, tmp);
        if (r->has_note) {
            puts_(&b, "\"");
            puts_(&b, r->note);
            puts_(&b, "\"");
        } else {
            puts_(&b, "null");
        }
        snprintf(tmp, sizeof tmp, ",%.17g,%s,\"", r->price, r->active ? "true" : "false");
        puts_(&b, tmp);
        puts_(&b, r->at);
        puts_(&b, "\"]");
    }
    puts_(&b, "]");
    sqlite3_stmt *stmt = json_stmt[t][k];
    sqlite3_bind_text(stmt, 1, b.data, (int)b.used, SQLITE_STATIC);
    if (step_all(stmt) != SQLITE_DONE) {
        fprintf(stderr, "json: %s\n", sqlite3_errmsg(db));
        exit(1);
    }
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
    free(b.data);
}

/* One prepared single-row insert, stepped once per row in a savepoint, bound straight from the rows. */
static sqlite3_stmt *row_stmt[2][3];
static void row_way(int t, Case k, int n) {
    if (!row_stmt[t][k]) {
        char sql[512];
        int m = snprintf(sql, sizeof sql, "insert into %s (%s) values (", table_names[t], col_names[t]);
        for (int c = 0; c < widths[t]; c++) m += snprintf(sql + m, sizeof sql - m, "%s?%d", c ? ", " : "", c + 1);
        snprintf(sql + m, sizeof sql - m, ")%s", tail(k));
        row_stmt[t][k] = prepare(sql);
    }
    sqlite3_stmt *stmt = row_stmt[t][k];
    exec("savepoint many");
    for (int i = 0; i < n; i++) {
        bind_row(stmt, t, i, 1);
        if (step_all(stmt) != SQLITE_DONE) {
            fprintf(stderr, "row: %s\n", sqlite3_errmsg(db));
            exit(1);
        }
        sqlite3_reset(stmt);
    }
    sqlite3_clear_bindings(stmt);
    exec("release many");
}

/* Multi-row VALUES, `chunk` rows a statement, each size prepared once, in a savepoint. */
static sqlite3_stmt *chunk_stmt(int t, Case k, int count) {
    static sqlite3_stmt *cache[2][3][2];
    static int sizes[2][3][2];
    int slot = sizes[t][k][0] == count ? 0 : sizes[t][k][1] == count ? 1 : !sizes[t][k][0] ? 0 : 1;
    if (sizes[t][k][slot] == count) return cache[t][k][slot];
    if (cache[t][k][slot]) sqlite3_finalize(cache[t][k][slot]);
    Buf sql = {0};
    char tmp[64];
    snprintf(tmp, sizeof tmp, "insert into %s (", table_names[t]);
    puts_(&sql, tmp);
    puts_(&sql, col_names[t]);
    puts_(&sql, ") values ");
    for (int r = 0; r < count; r++) {
        puts_(&sql, r ? ", (" : "(");
        for (int c = 0; c < widths[t]; c++) puts_(&sql, c ? ", ?" : "?");
        puts_(&sql, ")");
    }
    puts_(&sql, tail(k));
    cache[t][k][slot] = prepare(sql.data);
    sizes[t][k][slot] = count;
    free(sql.data);
    return cache[t][k][slot];
}

static void chunk_way(int t, Case k, int n, int chunk) {
    exec("savepoint many");
    for (int from = 0; from < n; from += chunk) {
        int count = n - from < chunk ? n - from : chunk;
        sqlite3_stmt *stmt = chunk_stmt(t, k, count);
        for (int i = 0; i < count; i++) bind_row(stmt, t, from + i, i * widths[t] + 1);
        if (step_all(stmt) != SQLITE_DONE) {
            fprintf(stderr, "chunk: %s\n", sqlite3_errmsg(db));
            exit(1);
        }
        sqlite3_reset(stmt);
    }
    exec("release many");
}

static int cmp(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

typedef enum { W_JSON, W_ROW, W_CHUNK } Way;

static void time_way(int t, int n, Case k, Way w, int chunk) {
    double times[64];
    for (int r = 0; r < runs + 1; r++) {
        reset(t, k, n);
        double start = now_ms();
        switch (w) {
        case W_JSON: json_way(t, k, n); break;
        case W_ROW: row_way(t, k, n); break;
        case W_CHUNK: chunk_way(t, k, n, chunk); break;
        }
        double took = now_ms() - start;
        if (r > 0) times[r - 1] = took;
    }
    qsort(times, (size_t)runs, sizeof(double), cmp);
    char label[64];
    if (w == W_CHUNK)
        snprintf(label, sizeof label, "values chunks of %d", chunk);
    else
        snprintf(label, sizeof label, "%s", w == W_JSON ? "json_each" : "one row a step");
    printf("%s\t%d\t%s\t%s\t%.1f\t%.1f\n", table_names[t], n, case_names[k], label, times[runs / 2], times[0]);
    fflush(stdout);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: candidates_sqlite PATH [RUNS] [ONLY-ROWS]\n");
        return 2;
    }
    if (argc > 2) runs = atoi(argv[2]);
    int only_rows = argc > 3 ? atoi(argv[3]) : 0;
    unlink(argv[1]);
    if (sqlite3_open(argv[1], &db) != SQLITE_OK) return 1;
    exec("create table narrow (id integer primary key, a integer not null, b integer not null)");
    exec("create table wide (id integer primary key, sku text not null unique, qty integer not null, note text, price real not null, active boolean not null, at timestamp not null)");
    rows = calloc(100000, sizeof(Row));
    make_rows(100000);
    const int counts[] = {10000, 100000};
    for (int t = 0; t < 2; t++) {
        for (int ci = 0; ci < 2; ci++) {
            int n = counts[ci];
            if (only_rows && n != only_rows) continue;
            for (Case k = PLAIN; k <= (t == WIDE ? CONFLICT : RETURNING); k++) {
                time_way(t, n, k, W_JSON, 0);
                time_way(t, n, k, W_ROW, 0);
                time_way(t, n, k, W_CHUNK, 100);
                time_way(t, n, k, W_CHUNK, 500);
            }
        }
    }
    sqlite3_close_v2(db);
    unlink(argv[1]);
    return 0;
}
