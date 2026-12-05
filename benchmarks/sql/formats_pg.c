/* Reading rows in PostgreSQL's text form, which is all generated code asks for today, against its binary form, for one column of each common type.
   formats.slop times what a Sloppy program does with the text. run.sh builds and runs both.

     formats_pg URL [RUNS] [ROWS]

   For each type and form, a line says how many bytes of rows came over the wire, then the median of RUNS runs, after one that isn't counted, of how long the
   query took to arrive, with the server's work and libpq's, and of how long decoding every value took here. Decoding makes what a program would hold: a number
   from a number, nanoseconds since 1970 from a time, 16 bytes from a uuid, and a copy of the text of a numeric, text or jsonb, since that's what Sloppy holds of
   those. So a numeric's binary form is turned back into text. */
#include <libpq-fe.h>
#include <endian.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static PGconn *conn;
static int runs = 7;
static int rows = 100000;

static double now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static int by_value(const void *a, const void *b) {
    const double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

static double median(double *times) {
    qsort(times, (size_t)runs, sizeof *times, by_value);
    return times[runs / 2];
}

/* Where decoded values go, so none of the decoding is optimised away. */
static int64_t *ints;
static double *floats;
static unsigned char (*uuids)[16];
static char **texts;
static int64_t sink;

static uint64_t be64(const char *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return be64toh(v);
}
static uint32_t be32(const char *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return be32toh(v);
}
static uint16_t be16(const char *p) {
    uint16_t v;
    memcpy(&v, p, 2);
    return be16toh(v);
}

static char *copy(const char *text, int length) {
    char *out = malloc((size_t)length + 1);
    memcpy(out, text, (size_t)length);
    out[length] = 0;
    return out;
}

/* Days since 1970 of a date in the proleptic Gregorian calendar, after Howard Hinnant. */
static int64_t days_from_civil(int64_t y, int m, int d) {
    y -= m <= 2;
    const int64_t era = (y >= 0 ? y : y - 399) / 400;
    const int64_t yoe = y - era * 400;
    const int64_t doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    const int64_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

static int digits(const char **at, int n) {
    int v = 0;
    for (int i = 0; i < n; i++) v = v * 10 + (*(*at)++ - '0');
    return v;
}

/* `2020-01-01 00:00:01.234567+00`, with the fraction and the offset's minutes optional, as nanoseconds since 1970. */
static int64_t parse_timestamptz(const char *at) {
    const int y = digits(&at, 4);
    at++;
    const int mo = digits(&at, 2);
    at++;
    const int d = digits(&at, 2);
    at++;
    const int h = digits(&at, 2);
    at++;
    const int mi = digits(&at, 2);
    at++;
    const int s = digits(&at, 2);
    int64_t nanos = 0;
    if (*at == '.') {
        at++;
        int64_t scale = 100000000;
        while (*at >= '0' && *at <= '9') {
            nanos += (*at++ - '0') * scale;
            scale /= 10;
        }
    }
    int offset = 0;
    if (*at == '+' || *at == '-') {
        const int sign = *at++ == '-' ? -1 : 1;
        offset = digits(&at, 2) * 3600;
        if (*at == ':') {
            at++;
            offset += digits(&at, 2) * 60;
        }
        offset *= sign;
    }
    return ((days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s) - offset) * 1000000000 + nanos;
}

static int hex(char c) { return c <= '9' ? c - '0' : (c | 32) - 'a' + 10; }

static void parse_uuid(const char *at, unsigned char out[16]) {
    for (int i = 0; i < 16; i++) {
        if (*at == '-') at++;
        out[i] = (unsigned char)(hex(at[0]) << 4 | hex(at[1]));
        at += 2;
    }
}

/* A numeric's binary form, as the text PostgreSQL would have sent: base-10000 digits with a weight, a sign and a display scale. */
static char *numeric_text(const char *p) {
    const int ndigits = (int16_t)be16(p), weight = (int16_t)be16(p + 2), sign = be16(p + 4), dscale = be16(p + 6);
    if (sign == 0xC000) return copy("NaN", 3);
    char *out = malloc((size_t)(ndigits + weight + 2) * 4 + (size_t)dscale + 4), *o = out;
    if (sign == 0x4000) *o++ = '-';
    if (weight < 0) {
        *o++ = '0';
    } else {
        for (int d = 0; d <= weight; d++) {
            const int dig = d < ndigits ? be16(p + 8 + d * 2) : 0;
            /* The first group has no leading zeros. */
            if (d == 0) {
                o += sprintf(o, "%d", dig);
            } else {
                *o++ = (char)('0' + dig / 1000);
                *o++ = (char)('0' + dig / 100 % 10);
                *o++ = (char)('0' + dig / 10 % 10);
                *o++ = (char)('0' + dig % 10);
            }
        }
    }
    if (dscale > 0) {
        *o++ = '.';
        int written = 0;
        for (int d = weight + 1; written < dscale; d++) {
            const int dig = d >= 0 && d < ndigits ? be16(p + 8 + d * 2) : 0;
            const char four[4] = {(char)('0' + dig / 1000), (char)('0' + dig / 100 % 10), (char)('0' + dig / 10 % 10), (char)('0' + dig % 10)};
            for (int k = 0; k < 4 && written < dscale; k++, written++) *o++ = four[k];
        }
    }
    *o = 0;
    return out;
}

typedef struct {
    const char *name;
    const char *select; /* one column, from generate_series(1, $rows) g */
    char kind;          /* i int8, 4 int4, f float8, b bool, z timestamptz, u uuid, n numeric, s text or jsonb, j jsonb */
} Type;

static const Type TYPES[] = {
    {"int8", "g::int8 * 1000003", 'i'},
    {"int4", "g::int4", '4'},
    {"float8", "g / 7.0::float8", 'f'},
    {"bool", "g % 2 = 0", 'b'},
    {"timestamptz", "timestamptz '2020-01-01 00:00:00+00' + g * interval '1.234567 second'", 'z'},
    {"uuid", "md5(g::text)::uuid", 'u'},
    {"numeric", "(g * 1.37)::numeric(12, 2)", 'n'},
    {"short text", "'item ' || g", 's'},
    {"jsonb", "jsonb_build_object('id', g, 'name', 'item ' || g, 'ok', g % 2 = 0)", 'j'},
};

static void decode(PGresult *res, char kind, int binary) {
    const int n = PQntuples(res);
    for (int r = 0; r < n; r++) {
        const char *v = PQgetvalue(res, r, 0);
        const int length = PQgetlength(res, r, 0);
        switch (kind) {
        case 'i': ints[r] = binary ? (int64_t)be64(v) : strtoll(v, NULL, 10); break;
        case '4': ints[r] = binary ? (int32_t)be32(v) : strtol(v, NULL, 10); break;
        case 'f': {
            if (binary) {
                const uint64_t bits = be64(v);
                memcpy(&floats[r], &bits, 8);
            } else {
                floats[r] = strtod(v, NULL);
            }
            break;
        }
        case 'b': ints[r] = binary ? v[0] : v[0] == 't'; break;
        case 'z': ints[r] = binary ? ((int64_t)be64(v) + 946684800000000) * 1000 : parse_timestamptz(v); break;
        case 'u':
            if (binary) {
                memcpy(uuids[r], v, 16);
            } else {
                parse_uuid(v, uuids[r]);
            }
            break;
        case 'n': texts[r] = binary ? numeric_text(v) : copy(v, length); break;
        /* jsonb's binary form is a version byte and then the same text. */
        case 'j': texts[r] = binary ? copy(v + 1, length - 1) : copy(v, length); break;
        default: texts[r] = copy(v, length); break;
        }
    }
    for (int r = 0; r < n; r++) {
        if (kind == 'n' || kind == 's' || kind == 'j') {
            sink += texts[r][0];
            free(texts[r]);
        } else if (kind == 'u') {
            sink += uuids[r][15];
        } else if (kind == 'f') {
            sink += (int64_t)floats[r];
        } else {
            sink += ints[r];
        }
    }
}

/* Both forms decode to the same values, or the timings mean nothing. */
static void check(const char *sql, const Type *type) {
    PGresult *as_text = PQexecParams(conn, sql, 0, NULL, NULL, NULL, NULL, 0), *as_binary = PQexecParams(conn, sql, 0, NULL, NULL, NULL, NULL, 1);
    for (int r = 0; r < PQntuples(as_text); r++) {
        const char *t = PQgetvalue(as_text, r, 0), *b = PQgetvalue(as_binary, r, 0);
        bool same = true;
        switch (type->kind) {
        case 'i': same = strtoll(t, NULL, 10) == (int64_t)be64(b); break;
        case '4': same = strtol(t, NULL, 10) == (int32_t)be32(b); break;
        case 'f': {
            const uint64_t bits = be64(b);
            double v;
            memcpy(&v, &bits, 8);
            same = strtod(t, NULL) == v;
            break;
        }
        case 'b': same = (t[0] == 't') == (b[0] == 1); break;
        case 'z': same = parse_timestamptz(t) == ((int64_t)be64(b) + 946684800000000) * 1000; break;
        case 'u': {
            unsigned char u[16];
            parse_uuid(t, u);
            same = memcmp(u, b, 16) == 0;
            break;
        }
        case 'n': {
            char *n = numeric_text(b);
            same = strcmp(n, t) == 0;
            free(n);
            break;
        }
        case 'j': same = b[0] == 1 && strncmp(t, b + 1, (size_t)PQgetlength(as_binary, r, 0) - 1) == 0; break;
        default: same = strcmp(t, b) == 0; break;
        }
        if (!same) {
            fprintf(stderr, "%s: row %d is %s as text, and decodes differently from its binary form\n", type->name, r, t);
            exit(1);
        }
    }
    PQclear(as_text);
    PQclear(as_binary);
}

/* What the rows took on the wire: each DataRow is a byte for its type, four for its length and two for its count of columns, and each value four for its length and
   then itself. The rest of a result is the same in either form. */
static int64_t wire_bytes(PGresult *res) {
    int64_t total = 0;
    for (int r = 0; r < PQntuples(res); r++) total += 7 + 4 + PQgetlength(res, r, 0);
    return total;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "formats_pg URL [RUNS] [ROWS]\n");
        return 2;
    }
    if (argc > 2) runs = atoi(argv[2]);
    if (argc > 3) rows = atoi(argv[3]);
    conn = PQconnectdb(argv[1]);
    if (PQstatus(conn) != CONNECTION_OK) {
        fprintf(stderr, "%s", PQerrorMessage(conn));
        return 1;
    }
    ints = malloc(sizeof *ints * (size_t)rows);
    floats = malloc(sizeof *floats * (size_t)rows);
    uuids = malloc(sizeof *uuids * (size_t)rows);
    texts = malloc(sizeof *texts * (size_t)rows);
    double *query = malloc(sizeof(double) * (size_t)runs), *decoding = malloc(sizeof(double) * (size_t)runs);
    printf("# type, form, rows, bytes of rows, median ms to arrive, median ms to decode\n");
    for (size_t t = 0; t < sizeof TYPES / sizeof *TYPES; t++) {
        char sql[512];
        snprintf(sql, sizeof sql, "select %s as v from generate_series(1, %d) g", TYPES[t].select, rows);
        check(sql, &TYPES[t]);
        for (int binary = 0; binary <= 1; binary++) {
            int64_t bytes = 0;
            for (int run = -1; run < runs; run++) {
                const double began = now_ms();
                PGresult *res = PQexecParams(conn, sql, 0, NULL, NULL, NULL, NULL, binary);
                const double arrived = now_ms();
                if (PQresultStatus(res) != PGRES_TUPLES_OK) {
                    fprintf(stderr, "%s: %s", TYPES[t].name, PQresultErrorMessage(res));
                    return 1;
                }
                decode(res, TYPES[t].kind, binary);
                const double decoded = now_ms();
                bytes = wire_bytes(res);
                PQclear(res);
                if (run < 0) continue;
                query[run] = arrived - began;
                decoding[run] = decoded - arrived;
            }
            printf("%s, %s, %d, %lld, %.2f, %.2f\n", TYPES[t].name, binary ? "binary" : "text", rows, (long long)bytes, median(query), median(decoding));
        }
    }
    fprintf(stderr, "(%lld)\n", (long long)sink);
    PQfinish(conn);
    return 0;
}
