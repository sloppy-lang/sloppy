/* runtime/sloppy_vector.h and lib/sl_crc32.h against their own plain C, which is the reference: every length up to a few hundred at every alignment, a match at
 * every place, every kind of broken UTF-8 around the edges of a vector, pieces of a stream, and input that ends just before a page that can't be read. Under ASan
 * and UBSan, a vector that read past the end would be caught; at the page, it would crash with or without them. */
#include "../../lib/sl_crc32.h"
#include "../../runtime/sloppy_vector.h"

#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

static int failures;
static int64_t checked;

#define CHECK(what, cond)                                                                                                                                             \
    do {                                                                                                                                                              \
        if (cond) printf("ok      %s\n", what);                                                                                                                       \
        else {                                                                                                                                                        \
            printf("FAILED  %s (%s, line %d)\n", what, #cond, __LINE__);                                                                                              \
            failures++;                                                                                                                                               \
        }                                                                                                                                                             \
    } while (0)

/* One failure of each kind is said, with what it was given; counting the rest is enough. */
static int said;
#define AGREE(what, cond, ...)                                                                                                                                        \
    do {                                                                                                                                                              \
        checked++;                                                                                                                                                    \
        if (!(cond)) {                                                                                                                                                \
            failures++;                                                                                                                                               \
            if (said++ < 20) {                                                                                                                                        \
                printf("FAILED  %s: ", what);                                                                                                                         \
                printf(__VA_ARGS__);                                                                                                                                  \
                printf("\n");                                                                                                                                         \
            }                                                                                                                                                         \
        }                                                                                                                                                             \
    } while (0)

static uint64_t seed = 0x9E3779B97F4A7C15ull;
static uint32_t next_random(void) {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return (uint32_t)(seed >> 11);
}

/* A buffer that ends where a page that can't be read starts, so a read past the end is a crash. */
static unsigned char *guarded;
static size_t page;
static unsigned char *ending_at_page(size_t len) { return guarded + page - len; }

static void make_guarded(void) {
    page = (size_t)sysconf(_SC_PAGESIZE);
    guarded = mmap(NULL, 2 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (guarded == MAP_FAILED || mprotect(guarded + page, page, PROT_NONE) != 0) {
        perror("mmap");
        exit(2);
    }
}

static void crc(void) {
    const unsigned char *nine = (const unsigned char *)"123456789";
    CHECK("CRC-32 of 123456789 is CBF43926", sl_crc32(0, 0, nine, 9) == 0xCBF43926u);
    CHECK("CRC-32C of 123456789 is E3069283", sl_crc32(1, 0, nine, 9) == 0xE3069283u);
    CHECK("the plain CRC-32 agrees", ~sl_crc_plain(0, ~0u, nine, 9) == 0xCBF43926u);
    CHECK("the plain CRC-32C agrees", ~sl_crc_plain(1, ~0u, nine, 9) == 0xE3069283u);
    /* RFC 3720's: 32 bytes of zeros, of ones, counting up and counting down. */
    unsigned char rfc[32];
    memset(rfc, 0, 32);
    CHECK("CRC-32C of 32 zeros is 8A9136AA", sl_crc32(1, 0, rfc, 32) == 0x8A9136AAu);
    memset(rfc, 0xFF, 32);
    CHECK("CRC-32C of 32 0xFF is 62A8AB43", sl_crc32(1, 0, rfc, 32) == 0x62A8AB43u);
    for (int i = 0; i < 32; i++) rfc[i] = (unsigned char)i;
    CHECK("CRC-32C of 0 to 31 is 46DD794E", sl_crc32(1, 0, rfc, 32) == 0x46DD794Eu);
    for (int i = 0; i < 32; i++) rfc[i] = (unsigned char)(31 - i);
    CHECK("CRC-32C of 31 to 0 is 113FDB5C", sl_crc32(1, 0, rfc, 32) == 0x113FDB5Cu);
    static unsigned char zeros[1 << 16];
    CHECK("CRC-32 of 64 KiB of zeros is D7978EEB", sl_crc32(0, 0, zeros, sizeof zeros) == 0xD7978EEBu);

    enum { MOST = 1100 };
    static unsigned char data[MOST + 64];
    for (size_t i = 0; i < sizeof data; i++) data[i] = (unsigned char)next_random();
    const int64_t before = checked;
    for (int which = 0; which < 2; which++) {
        for (size_t len = 0; len <= MOST; len++) {
            for (size_t at = 0; at < 64; at += len < 300 ? 1 : 7) {
                const uint32_t want = ~sl_crc_plain(which, ~0u, data + at, len);
                AGREE("crc", sl_crc32(which, 0, data + at, len) == want, "which %d, len %zu, at %zu", which, len, at);
#if defined(SL_CRC_X86)
                if (which == 0 && sl_crc_fast[0] && len >= 64 && len % 16 == 0)
                    AGREE("crc folded", ~sl_crc32_folded(~0u, data + at, len) == want, "len %zu, at %zu", len, at);
                if (which == 1 && sl_crc_fast[1]) AGREE("crc32c instruction", ~sl_crc32c_instruction(~0u, data + at, len) == want, "len %zu, at %zu", len, at);
#endif
            }
            /* As a stream: cut in two anywhere, the second part continues from the first's. */
            const size_t cut = len ? next_random() % (len + 1) : 0;
            AGREE("crc in two pieces", sl_crc32(which, sl_crc32(which, 0, data, cut), data + cut, len - cut) == sl_crc32(which, 0, data, len), "which %d, len %zu, cut %zu", which, len, cut);
            memcpy(ending_at_page(len), data, len);
            AGREE("crc at the page's end", sl_crc32(which, 0, ending_at_page(len), len) == ~sl_crc_plain(which, ~0u, data, len), "which %d, len %zu", which, len);
        }
    }
    printf("ok      CRC-32 and CRC-32C agree with the tables on %lld inputs%s\n", (long long)(checked - before),
           sl_crc_fast[0] || sl_crc_fast[1] ? "" : " (this CPU has neither instruction, so only the tables were run)");
#if defined(SL_CRC_X86)
    /* So that a CPU without them can't be what made this pass. */
    unsigned a = 0, b = 0, c = 0, d = 0;
    __get_cpuid(1, &a, &b, &c, &d);
    CHECK("PCLMULQDQ is used where the CPU has it", sl_crc_fast[0] == ((c & 1u << 1) && (c & 1u << 19)));
    CHECK("SSE4.2 is used where the CPU has it", sl_crc_fast[1] == ((c & 1u << 20) != 0));
#endif
}

typedef const unsigned char *(*Scan)(const unsigned char *, const unsigned char *);

/* `fast` against `plain`, on bytes none of which `special` matches but for one at each place in turn, or none. */
static void scans(const char *what, Scan fast, Scan plain, bool (*special)(unsigned char)) {
    unsigned char ordinary[256], matching[256];
    int ordinaries = 0, matches = 0;
    for (int c = 0; c < 256; c++) {
        if (special((unsigned char)c)) matching[matches++] = (unsigned char)c;
        else ordinary[ordinaries++] = (unsigned char)c;
    }
    static unsigned char buffer[400 + 64];
    const int64_t before = checked;
    for (size_t len = 0; len <= 400; len++) {
        for (size_t at = 0; at < 32; at += len < 100 ? 1 : 5) {
            unsigned char *p = buffer + at;
            for (size_t i = 0; i < len; i++) p[i] = ordinary[next_random() % (unsigned)ordinaries];
            AGREE(what, fast(p, p + len) == p + len, "len %zu, at %zu, with nothing to find", len, at);
            for (size_t m = 0; m < len; m++) {
                const unsigned char was = p[m];
                p[m] = matching[next_random() % (unsigned)matches];
                AGREE(what, fast(p, p + len) == plain(p, p + len) && plain(p, p + len) == p + m, "len %zu, at %zu, byte %02x at %zu", len, at, p[m], m);
                /* And a second one after it, which mustn't be what's found. */
                if (m + 1 < len) {
                    const unsigned char next = p[m + 1];
                    p[m + 1] = matching[next_random() % (unsigned)matches];
                    AGREE(what, fast(p, p + len) == p + m, "len %zu, two in a row at %zu", len, m);
                    p[m + 1] = next;
                }
                p[m] = was;
            }
            /* What's past the end is never looked at, even when it would match. */
            p[len] = matching[0];
            AGREE(what, fast(p, p + len) == p + len, "len %zu, at %zu, with one just past the end", len, at);
        }
        unsigned char *g = ending_at_page(len);
        for (size_t i = 0; i < len; i++) g[i] = ordinary[next_random() % (unsigned)ordinaries];
        AGREE(what, fast(g, g + len) == g + len, "len %zu at the page's end", len);
        if (len) {
            g[len - 1] = matching[next_random() % (unsigned)matches];
            AGREE(what, fast(g, g + len) == g + len - 1, "len %zu at the page's end, found last", len);
        }
    }
    char line[160];
    snprintf(line, sizeof line, "%s agrees with the plain C on %lld inputs", what, (long long)(checked - before));
    CHECK(line, true);
}

static bool json_special(unsigned char c) { return sl_json_special(c); }
static bool field_unsafe(unsigned char c) { return sl_field_unsafe(c); }

/* Every way of checking, against the plain one. */
static bool valid(const unsigned char *s, int64_t len) {
    const bool want = sl_utf8_valid_plain(s, len);
    bool same = sl_utf8_valid_bytes(s, len) == want && sl_utf8_valid_ascii16(s, len) == want;
#if defined(SL_VECTOR_SSE2)
    if (sl_has_ssse3()) same = same && sl_utf8_valid_ssse3(s, len) == want;
#endif
    AGREE("utf-8", same, "len %lld: plain says %d", (long long)len, want);
    return want;
}

/* A character from a code point, as UTF-8, written straight from the standard so as not to share anything with what's tested. */
static int encode(uint32_t cp, unsigned char *out) {
    if (cp < 0x80) return out[0] = (unsigned char)cp, 1;
    if (cp < 0x800) return out[0] = (unsigned char)(0xC0 | cp >> 6), out[1] = (unsigned char)(0x80 | (cp & 63)), 2;
    if (cp < 0x10000) return out[0] = (unsigned char)(0xE0 | cp >> 12), out[1] = (unsigned char)(0x80 | (cp >> 6 & 63)), out[2] = (unsigned char)(0x80 | (cp & 63)), 3;
    out[0] = (unsigned char)(0xF0 | cp >> 18), out[1] = (unsigned char)(0x80 | (cp >> 12 & 63)), out[2] = (unsigned char)(0x80 | (cp >> 6 & 63));
    out[3] = (unsigned char)(0x80 | (cp & 63));
    return 4;
}

/* Mostly ASCII, sometimes a character of each length, never a surrogate. */
static uint32_t random_point(void) {
    switch (next_random() % 6) {
    case 0: return 0x80 + next_random() % (0x800 - 0x80);
    case 1: {
        uint32_t cp = 0x800 + next_random() % (0x10000 - 0x800);
        return cp >= 0xD800 && cp <= 0xDFFF ? cp - 0x1000 : cp;
    }
    case 2: return 0x10000 + next_random() % (0x110000 - 0x10000);
    default: return next_random() % 0x80;
    }
}

static int64_t random_text(unsigned char *out, int64_t most) {
    int64_t n = 0;
    while (n + 4 <= most && next_random() % 64) n += encode(random_point(), out + n);
    return n;
}

static void utf8(void) {
    static const unsigned char edges[] = {0x00, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xE1, 0xEC, 0xED, 0xEE, 0xEF, 0xF0, 0xF1, 0xF3, 0xF4, 0xF5, 0xF7, 0xF8, 0xFF};
    const int edge_count = (int)sizeof edges;
    const int64_t before = checked;

    /* Every one-, two- and three-byte sequence, and four-byte ones from the bytes around each limit, at each place around the 16-byte edges of 48 bytes of ASCII,
     * and with valid characters of other lengths around them. */
    unsigned char text[64];
    int64_t invalid = 0;
    for (int a = 0; a < 256; a++) {
        for (int b = 0; b < 256; b++) {
            for (int at = 12; at <= 34; at += (at == 17 ? 12 : 1)) {
                memset(text, 'a', 48);
                text[at] = (unsigned char)a;
                text[at + 1] = (unsigned char)b;
                invalid += !valid(text, 48);
                invalid += !valid(text, at + 2); /* ending there */
                invalid += !valid(text, at + 1); /* ending after its first */
            }
            if (a < 0xE0) continue;
            for (int c = 0; c < 256; c++) {
                for (int at = 13; at <= 16; at++) {
                    memset(text, 'a', 48);
                    text[at] = (unsigned char)a;
                    text[at + 1] = (unsigned char)b;
                    text[at + 2] = (unsigned char)c;
                    invalid += !valid(text, 48);
                }
                if (a < 0xF0 || (b & 0xC0) != 0x80 || (c & 0xC0) != 0x80) continue;
                for (int e = 0; e < edge_count; e++) {
                    for (int at = 12; at <= 16; at++) {
                        memset(text, 'a', 48);
                        text[at] = (unsigned char)a;
                        text[at + 1] = (unsigned char)b;
                        text[at + 2] = (unsigned char)c;
                        text[at + 3] = edges[e];
                        invalid += !valid(text, 48);
                        invalid += !valid(text, at + 4);
                    }
                }
            }
        }
    }
    char line[200];
    snprintf(line, sizeof line, "every sequence of up to three bytes, and four around the limits, around the edges of a vector: %lld checked, %lld invalid",
             (long long)(checked - before), (long long)invalid);
    CHECK(line, invalid > 0);

    /* Random text in every script, then broken every way there is: each byte in turn made one of the bytes at a limit, cut short at every place, and with
     * a byte taken out. */
    static unsigned char made[600], broken[600];
    const int64_t random_before = checked;
    int64_t random_invalid = 0;
    for (int round = 0; round < 3000; round++) {
        const int64_t n = random_text(made, round < 1000 ? 80 : 520);
        if (!valid(made, n)) AGREE("random text is valid", false, "round %d", round);
        for (int64_t i = 0; i < n; i++) {
            memcpy(broken, made, (size_t)n);
            broken[i] = edges[next_random() % (unsigned)edge_count];
            random_invalid += !valid(broken, n);
            random_invalid += !valid(made, i); /* cut short */
            memcpy(broken, made, (size_t)i);
            memcpy(broken + i, made + i + 1, (size_t)(n - i - 1));
            random_invalid += !valid(broken, n - 1);
        }
        /* At every alignment, and ending just before a page that can't be read. */
        const int shift = round % 32;
        memmove(broken + shift, made, (size_t)n);
        if (!valid(broken + shift, n)) AGREE("random text moved is valid", false, "round %d, shift %d", round, shift);
        memcpy(ending_at_page((size_t)n), made, (size_t)n);
        if (!valid(ending_at_page((size_t)n), n)) AGREE("random text at the page's end is valid", false, "round %d", round);
        if (n) {
            ending_at_page((size_t)n)[n - 1] = 0xE2; /* a character that the page cuts short */
            random_invalid += !valid(ending_at_page((size_t)n), n);
        }
    }
    snprintf(line, sizeof line, "random text in every script, broken every way: %lld checked, %lld invalid", (long long)(checked - random_before), (long long)random_invalid);
    CHECK(line, random_invalid > 0);

    /* Every length, all ASCII, and with a character of each length last, at every alignment. */
    static const unsigned char *const last[] = {(const unsigned char *)"\xC3\xA9", (const unsigned char *)"\xE2\x82\xAC", (const unsigned char *)"\xF0\x9F\x8E\x89"};
    for (int64_t len = 0; len <= 300; len++) {
        for (int shift = 0; shift < 32; shift++) {
            memset(broken + shift, 'x', (size_t)len);
            valid(broken + shift, len);
            for (int k = 0; k < 3 && len >= k + 2; k++) {
                memcpy(broken + shift + len - k - 2, last[k], (size_t)k + 2);
                valid(broken + shift, len);
                valid(broken + shift, len - 1); /* cut short */
                memset(broken + shift + len - k - 2, 'x', (size_t)k + 2);
            }
        }
    }
    CHECK("every length to 300, at every alignment, ending in a character of each length or one cut short", true);
#if defined(SL_VECTOR_SSE2)
    unsigned a = 0, b = 0, c = 0, d = 0;
    __get_cpuid(1, &a, &b, &c, &d);
    CHECK("SSSE3 is used where the CPU has it", sl_has_ssse3() == ((c & 1u << 9) != 0));
#endif
}

int main(void) {
    make_guarded();
#if defined(SL_VECTOR_SSE2)
    printf("x86-64, with%s SSSE3\n", sl_has_ssse3() ? "" : "out");
#elif defined(SL_VECTOR_NEON)
    printf("ARM64, with NEON\n");
#else
    printf("no vectors here: only the plain C is run\n");
#endif
    crc();
    scans("finding what a JSON string escapes", sl_json_plain_end, sl_json_plain_end_plain, json_special);
    scans("finding what a header's value can't hold", sl_field_unsafe_at, sl_field_unsafe_at_plain, field_unsafe);
    utf8();
    printf("%lld comparisons\n", (long long)checked);
    printf("%s\n", failures ? "FAILED" : "all passed");
    return failures ? 1 : 0;
}
