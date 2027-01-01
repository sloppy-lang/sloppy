/*
 * Changed, cut and spliced brotli straight into lib/sl_brotli.c, under ASan and UBSan, each in an allocation of exactly its size, so that reading one byte past
 * the end hits a redzone. A piece at a time, what comes out has to be the same however the input is cut, and the same as all at once when both work. An error
 * has to be the same error, after the start of the same output. The seeds are `.br` files the `brotli` tool made.
 *
 *   fuzz ROUNDS SEED.br...
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sl_brotli.h"

/* What test.sh compiles `sl_blocking` as. It's made right here: there's no pool, and nothing else waiting. */
void call_here(void (*fn)(void *), void *arg) { fn(arg); }

static uint64_t state = 0x853c49e6748fea9bull;
static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}
static size_t below(size_t n) { return n ? (size_t)(next() % n) : 0; }

typedef struct Buf {
    unsigned char *p;
    size_t n;
} Buf;

static Buf seeds[32];
static int seed_count;

static Buf read_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "can't read %s\n", path);
        exit(2);
    }
    Buf b = {NULL, 0};
    size_t room = 0;
    for (;;) {
        if (b.n == room) {
            room = room ? room * 2 : 65536;
            b.p = realloc(b.p, room);
        }
        const size_t got = fread(b.p + b.n, 1, room - b.n, f);
        if (!got) break;
        b.n += got;
    }
    fclose(f);
    return b;
}

static Buf mutant(void) {
    const Buf *a = &seeds[below((size_t)seed_count)];
    const size_t room = a->n * 2 + 64;
    Buf m = {malloc(room), a->n};
    memcpy(m.p, a->p, a->n);
    const int changes = 1 + (int)below(4);
    for (int i = 0; i < changes && m.n > 0; i++) {
        switch (below(6)) {
        case 0: m.p[below(m.n)] ^= (unsigned char)(1u << below(8)); break; /* a bit */
        case 1: m.p[below(m.n)] = (unsigned char)next(); break;          /* a byte */
        case 2: m.n = below(m.n + 1); break;                              /* cut short */
        case 3: {                                                         /* another seed after it, or in place of its end */
            const Buf *b = &seeds[below((size_t)seed_count)];
            size_t at = below(m.n + 1), more = b->n < room - at ? b->n : room - at;
            memcpy(m.p + at, b->p, more);
            m.n = at + more;
            break;
        }
        case 4: { /* a stretch of it again */
            size_t from = below(m.n), len = below(m.n - from + 1);
            if (len > room - m.n) len = room - m.n;
            memmove(m.p + from + len, m.p + from, m.n - from);
            m.n += len;
            break;
        }
        default: m.p[below(m.n < 20 ? m.n : 20)] = (unsigned char)next(); break; /* near the start, where the window and the first meta-block are */
        }
    }
    /* In an allocation of exactly its size. */
    unsigned char *exact = malloc(m.n ? m.n : 1);
    memcpy(exact, m.p, m.n);
    free(m.p);
    m.p = exact;
    return m;
}

typedef struct Out {
    unsigned char *p;
    size_t n;
    bool failed;
    char why[200];
} Out;

static SlString lent(const unsigned char *p, size_t n) {
    SlString s;
    memset(&s, 0, sizeof s);
    s.len = (int64_t)n;
    s.bytes = (const char *)p;
    return s;
}

static Out streamed(const Buf *m, size_t step, int64_t window) {
    Out out = {malloc(1 << 20), 0, false, ""};
    SlUnbrotli *b = sl_unbrotli_new(window);
    size_t at = 0;
    for (bool last = false; !last;) {
        if (at < m->n) {
            const size_t n = m->n - at < step ? m->n - at : step;
            unsigned char *piece = malloc(n);
            memcpy(piece, m->p + at, n);
            SlString s = lent(piece, n);
            sl_unbrotli_feed(b, &s);
            free(piece);
            at += n;
        } else {
            last = true;
        }
        for (;;) {
            SlString *got = sl_unbrotli_next(b, last);
            if (!got) {
                SlString *why = sl_brotli_error();
                out.failed = true;
                snprintf(out.why, sizeof out.why, "%.*s", (int)why->len, why->bytes);
                sl_release(why);
                sl_unbrotli_free(b);
                return out;
            }
            const size_t n = (size_t)got->len;
            if (n > 65536) { fprintf(stderr, "a piece of %zu bytes\n", n); abort(); }
            if (out.n + n > (1 << 20)) { /* past what these hold, which is where both ways of cutting stop */
                memcpy(out.p + out.n, got->bytes, (1 << 20) - out.n);
                out.n = 1 << 20;
                sl_release(got);
                out.failed = true;
                snprintf(out.why, sizeof out.why, "past 1 MiB");
                sl_unbrotli_free(b);
                return out;
            }
            memcpy(out.p + out.n, got->bytes, n);
            out.n += n;
            sl_release(got);
            if (n == 0) break;
        }
    }
    if (!sl_unbrotli_done(b)) { fprintf(stderr, "it gave everything without an error and isn't done\n"); abort(); }
    sl_unbrotli_free(b);
    return out;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "fuzz ROUNDS SEED.br...\n");
        return 2;
    }
    const long rounds = atol(argv[1]);
    for (int i = 2; i < argc && seed_count < 32; i++) seeds[seed_count++] = read_file(argv[i]);
    long worked = 0, agreed = 0;
    for (long round = 0; round < rounds; round++) {
        Buf m = mutant();
        SlString s = lent(m.p, m.n);
        SlString *whole = sl_brotli_decompress(&s, 1 << 20);
        if (!whole) sl_release(sl_brotli_error());
        Out a = streamed(&m, 1 + below(5000), 16 << 20);
        Out b = streamed(&m, 1 + below(3), 16 << 20);
        /* Before an error, what's given depends on how much was decoded in the call that found it, but it's always the start of the same thing. */
        const size_t shorter = a.n < b.n ? a.n : b.n;
        if (a.failed != b.failed || (!a.failed && a.n != b.n) || memcmp(a.p, b.p, shorter) != 0 || strcmp(a.why, b.why) != 0) {
            fprintf(stderr, "round %ld: cut two ways, it gave %s%s (%zu bytes) and %s%s (%zu bytes)\n", round, a.failed ? "an error: " : "", a.why, a.n, b.failed ? "an error: " : "", b.why, b.n);
            return 1;
        }
        if (whole && !a.failed) {
            if ((size_t)whole->len != a.n || memcmp(whole->bytes, a.p, a.n) != 0) {
                fprintf(stderr, "round %ld: all at once gave %lld bytes, a piece at a time %zu, and they differ\n", round, (long long)whole->len, a.n);
                return 1;
            }
            agreed++;
        }
        if (whole) {
            worked++;
            sl_release(whole);
        }
        free(a.p);
        free(b.p);
        free(m.p);
    }
    printf("%ld changed streams: %ld read all at once, %ld of those the same a piece at a time, and every one the same however it was cut\n", rounds, worked, agreed);
    return 0;
}
