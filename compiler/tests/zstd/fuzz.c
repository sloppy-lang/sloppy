/*
 * Changed, cut and spliced zstd straight into lib/sl_zstd.c, under ASan and UBSan, each in an allocation of exactly its size, so that reading one byte past the end
 * hits a redzone. A piece at a time, what comes out has to be the same however the input is cut, and the same as all at once when both work. An error has to be
 * the same error, after the start of the same output.
 *
 *   fuzz ROUNDS
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sl_zstd.h"
#define ZSTD_STATIC_LINKING_ONLY
#include "zstd/zstd.h"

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

static Buf seeds[16];
static int seed_count;

static void seed(const void *data, size_t n) {
    seeds[seed_count].p = malloc(n ? n : 1);
    memcpy(seeds[seed_count].p, data, n);
    seeds[seed_count].n = n;
    seed_count++;
}

static unsigned char sample[300000];

static void make_seeds(void) {
    for (size_t i = 0; i < sizeof sample; i++) sample[i] = i < 100000 ? (unsigned char)"the quick brown fox "[(i * 7 + i / 991) % 20] : i < 200000 ? (unsigned char)(next() % 7) : 0;
    unsigned char out[400000];
    for (int level = 1; level <= 19; level += 9) {
        ZSTD_CCtx *c = ZSTD_createCCtx();
        ZSTD_CCtx_setParameter(c, ZSTD_c_compressionLevel, level);
        ZSTD_CCtx_setParameter(c, ZSTD_c_checksumFlag, level != 10);
        seed(out, ZSTD_compress2(c, out, sizeof out, sample, sizeof sample));
        seed(out, ZSTD_compress2(c, out, sizeof out, sample, 3000));
        /* No size in the frame, as a stream makes it, with a small window. */
        ZSTD_CCtx_reset(c, ZSTD_reset_session_and_parameters);
        ZSTD_CCtx_setParameter(c, ZSTD_c_compressionLevel, level);
        ZSTD_CCtx_setParameter(c, ZSTD_c_windowLog, 16);
        ZSTD_inBuffer in = {sample, sizeof sample, 0};
        ZSTD_outBuffer o = {out, sizeof out, 0};
        while (ZSTD_compressStream2(c, &o, &in, ZSTD_e_end) != 0) {}
        seed(out, o.pos);
        ZSTD_freeCCtx(c);
    }
    static const unsigned char skippable[] = {0x50, 0x2A, 0x4D, 0x18, 0x03, 0x00, 0x00, 0x00, 1, 2, 3};
    static const unsigned char raw[] = {0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x05, 0x29, 0x00, 0x00, 0x68, 0x65, 0x6C, 0x6C, 0x6F};
    static const unsigned char rle[] = {0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00, 0x23, 0x00, 0x01, 0x7A};
    seed(skippable, sizeof skippable);
    seed(raw, sizeof raw);
    seed(rle, sizeof rle);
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
        default: m.p[below(m.n < 20 ? m.n : 20)] = (unsigned char)next(); break; /* in a header */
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
    SlUnzstd *z = sl_unzstd_new(window);
    size_t at = 0;
    for (bool last = false; !last;) {
        if (at < m->n) {
            const size_t n = m->n - at < step ? m->n - at : step;
            unsigned char *piece = malloc(n);
            memcpy(piece, m->p + at, n);
            SlString s = lent(piece, n);
            sl_unzstd_feed(z, &s);
            free(piece);
            at += n;
        } else {
            last = true;
        }
        for (;;) {
            SlString *got = sl_unzstd_next(z, last);
            if (!got) {
                SlString *why = sl_zstd_error();
                out.failed = true;
                snprintf(out.why, sizeof out.why, "%.*s", (int)why->len, why->bytes);
                sl_release(why);
                sl_unzstd_free(z);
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
                sl_unzstd_free(z);
                return out;
            }
            memcpy(out.p + out.n, got->bytes, n);
            out.n += n;
            sl_release(got);
            if (n == 0) break;
        }
    }
    sl_unzstd_free(z);
    return out;
}

int main(int argc, char **argv) {
    const long rounds = argc > 1 ? atol(argv[1]) : 20000;
    make_seeds();
    long worked = 0, agreed = 0;
    for (long round = 0; round < rounds; round++) {
        Buf m = mutant();
        SlString s = lent(m.p, m.n);
        SlString *whole = sl_zstd_decompress(&s, 1 << 20);
        if (!whole) sl_release(sl_zstd_error());
        Out a = streamed(&m, 1 + below(5000), 1 << 20);
        Out b = streamed(&m, 1 + below(3), 1 << 20);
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
    printf("%ld changed frames: %ld read all at once, %ld of those the same a piece at a time, and every one the same however it was cut\n", rounds, worked, agreed);
    return 0;
}
