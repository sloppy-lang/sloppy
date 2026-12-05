/* Unicode text: case mapping and folding, White_Space, Char's questions, normalization and grapheme clusters, from the tables in sl_unicode.h.
 *
 * It's built and linked only into a program that reaches one of these (see `needs_unicode` in codegen.odin), and each function reaches only the tables it needs,
 * so a release build, which drops what nothing reaches, has `lower`'s tables without normalization's. Text is always valid UTF-8, so decoding checks nothing.
 * Text that's all ASCII goes the way it went before any of this: the bytes are looked at first, and only a string with a byte past 0x7F gets the tables. */
#include "sloppy.h"
#include "sl_unicode.h"

#include <stdlib.h>
#include <string.h>

static uint32_t decode(const unsigned char *p, int64_t *at) {
    uint32_t b = p[*at];
    if (b < 0x80) {
        *at += 1;
        return b;
    }
    if (b < 0xE0) {
        *at += 2;
        return ((b & 0x1F) << 6) | (p[*at - 1] & 0x3F);
    }
    if (b < 0xF0) {
        *at += 3;
        return ((b & 0x0F) << 12) | ((p[*at - 2] & 0x3F) << 6) | (p[*at - 1] & 0x3F);
    }
    *at += 4;
    return ((b & 0x07) << 18) | ((p[*at - 3] & 0x3F) << 12) | ((p[*at - 2] & 0x3F) << 6) | (p[*at - 1] & 0x3F);
}

/* The character that ends just before `at`, and where it starts. */
static uint32_t decode_before(const unsigned char *p, int64_t *at) {
    int64_t start = *at - 1;
    while ((p[start] & 0xC0) == 0x80) start--;
    int64_t next = start;
    *at = start;
    return decode(p, &next);
}

/* Where the first byte past 0x7F is, or `n`. A block at a time with no branch inside, which clang does 32 bytes at a time, and then the byte. */
static int64_t first_non_ascii(const unsigned char *p, int64_t n) {
    int64_t at = 0;
    for (; at + 64 <= n; at += 64) {
        unsigned char any = 0;
        for (int i = 0; i < 64; i++) any |= p[at + i];
        if (any & 0x80) break;
    }
    while (at < n && p[at] < 0x80) at++;
    return at;
}

/* Text being made: malloc's, so the string can take it as it is. */
typedef struct {
    char *bytes;
    int64_t len, cap;
} Out;

static void out_room(Out *o, int64_t more) {
    if (o->len + more + 1 <= o->cap) return;
    int64_t cap = o->cap * 2 > o->len + more + 1 ? o->cap * 2 : o->len + more + 1 + 16;
    o->bytes = realloc(o->bytes, (size_t)cap);
    if (!o->bytes) abort();
    o->cap = cap;
}

static void out_char(Out *o, uint32_t c) {
    out_room(o, 4);
    unsigned char *p = (unsigned char *)o->bytes + o->len;
    if (c < 0x80) {
        p[0] = (unsigned char)c;
        o->len += 1;
    } else if (c < 0x800) {
        p[0] = (unsigned char)(0xC0 | (c >> 6));
        p[1] = (unsigned char)(0x80 | (c & 0x3F));
        o->len += 2;
    } else if (c < 0x10000) {
        p[0] = (unsigned char)(0xE0 | (c >> 12));
        p[1] = (unsigned char)(0x80 | ((c >> 6) & 0x3F));
        p[2] = (unsigned char)(0x80 | (c & 0x3F));
        o->len += 3;
    } else {
        p[0] = (unsigned char)(0xF0 | (c >> 18));
        p[1] = (unsigned char)(0x80 | ((c >> 12) & 0x3F));
        p[2] = (unsigned char)(0x80 | ((c >> 6) & 0x3F));
        p[3] = (unsigned char)(0x80 | (c & 0x3F));
        o->len += 4;
    }
}

static SlString *out_finish(Out *o) {
    out_room(o, 0);
    o->bytes[o->len] = 0;
    return sl_string_take(o->bytes, o->len);
}

/* Case. */

enum { LOWER, UPPER, FOLD };

/* Whether the capital sigma at `at` ends a word, as Unicode's Final_Sigma has it: a cased letter before it and none after, skipping what case ignores. */
static bool final_sigma(const unsigned char *p, int64_t n, int64_t at, int64_t after) {
    bool cased_before = false;
    for (int64_t i = at; i > 0;) {
        uint32_t c = decode_before(p, &i);
        if (sl_uc_case_ignorable_has(c)) continue;
        cased_before = sl_uc_cased_has(c);
        break;
    }
    if (!cased_before) return false;
    for (int64_t i = after; i < n;) {
        uint32_t c = decode(p, &i);
        if (sl_uc_case_ignorable_has(c)) continue;
        return !sl_uc_cased_has(c);
    }
    return true;
}

static void map_case(Out *o, const unsigned char *p, int64_t n, int64_t from, int which) {
    for (int64_t at = from; at < n;) {
        unsigned char b = p[at];
        if (b < 0x80) {
            out_room(o, 1);
            o->bytes[o->len++] = (char)(b ^ (((unsigned char)(b - (which == UPPER ? 'a' : 'A')) < 26) << 5));
            at++;
            continue;
        }
        int64_t start = at;
        uint32_t c = decode(p, &at);
        const SlCaseRecord *r = &sl_uc_case_records[sl_uc_case(c)];
        uint16_t full = which == LOWER ? r->full_lower : which == UPPER ? r->full_upper : r->full_fold;
        if (full) {
            for (uint16_t i = 1; i <= sl_uc_case_pool[full]; i++) out_char(o, sl_uc_case_pool[full + i]);
        } else if (which == LOWER && c == 0x3A3 && final_sigma(p, n, start, at)) {
            out_char(o, 0x3C2);
        } else {
            out_char(o, (uint32_t)((int32_t)c + (which == LOWER ? r->lower : which == UPPER ? r->upper : r->fold)));
        }
    }
}

/* ASCII's case change, as the runtime's `sl_change_case` makes it, with every byte or'd together on the way, so one pass both changes ASCII text and says
 * whether that's all it is, with no branch. `out` can be `in`. On x86 it's written out 16 bytes at a time: a letter is found with one signed compare,
 * where clang's own vectorizing of the plain loop takes three operations, which pays for the or, so ASCII text is no slower than before. */
#if defined(__SSE2__)
#include <emmintrin.h>
#endif
static inline __attribute__((always_inline)) unsigned char ascii_case(unsigned char *out, const unsigned char *in, int64_t n, unsigned char from) {
    int64_t i = 0;
    unsigned char any = 0;
#if defined(__SSE2__)
    const __m128i shift = _mm_set1_epi8((char)(128 - from)), limit = _mm_set1_epi8(-128 + 26), bit = _mm_set1_epi8(32);
    __m128i seen = _mm_setzero_si128();
    for (; i + 16 <= n; i += 16) {
        __m128i v = _mm_loadu_si128((const __m128i *)(in + i));
        seen = _mm_or_si128(seen, v);
        __m128i letter = _mm_cmplt_epi8(_mm_add_epi8(v, shift), limit);
        _mm_storeu_si128((__m128i *)(out + i), _mm_xor_si128(v, _mm_and_si128(letter, bit)));
    }
    any = _mm_movemask_epi8(seen) ? 0x80 : 0;
#endif
    /* In place with one pointer, as the runtime's `sl_change_case_in_place` is: with two that are the same, the compiler's check that they don't overlap fails,
       and it goes a byte at a time, which is all of it on ARM64 and WebAssembly. */
    if (out == in) {
        for (; i < n; i++) {
            any |= out[i];
            out[i] = (unsigned char)(out[i] ^ (((unsigned char)(out[i] - from) < 26) << 5));
        }
        return any;
    }
    for (; i < n; i++) {
        any |= in[i];
        out[i] = (unsigned char)(in[i] ^ (((unsigned char)(in[i] - from) < 26) << 5));
    }
    return any;
}

/* Takes the text, and reuses it if nothing else holds it and it's all ASCII. ASCII letters change the same either way, so text that isn't all ASCII is
 * mapped again from what the first pass made. */
static inline __attribute__((always_inline)) SlString *change_case(SlString *s, int which) {
    const int64_t n = s->len;
    const unsigned char from = which == UPPER ? 'a' : 'A';
    SlString *ascii;
    unsigned char any;
    if (sl_is_unique(s)) {
        any = ascii_case((unsigned char *)s->bytes, (const unsigned char *)s->bytes, n, from);
        ascii = s;
    } else {
        unsigned char *const out = malloc((size_t)n + 1);
        if (!out) abort();
        any = ascii_case(out, (const unsigned char *)s->bytes, n, from);
        out[n] = 0;
        ascii = sl_string_take((char *)out, n);
        sl_release(s);
    }
    if (!(any & 0x80)) return ascii;
    const unsigned char *p = (const unsigned char *)ascii->bytes;
    int64_t first = first_non_ascii(p, n);
    Out o = {0};
    out_room(&o, n + n / 4 + 8);
    memcpy(o.bytes, p, (size_t)first);
    o.len = first;
    map_case(&o, p, n, first, which);
    sl_release(ascii);
    return out_finish(&o);
}

SlString *sl_unicode_lower(SlString *s) { return change_case(s, LOWER); }
SlString *sl_unicode_upper(SlString *s) { return change_case(s, UPPER); }
SlString *sl_unicode_fold(SlString *s) { return change_case(s, FOLD); }

static unsigned char ascii_lower(unsigned char b) { return b ^ (((unsigned char)(b - 'A') < 26) << 5); }

bool sl_unicode_equal_folded(const SlString *a, const SlString *b) {
    const unsigned char *p = (const unsigned char *)a->bytes, *q = (const unsigned char *)b->bytes;
    if (first_non_ascii(p, a->len) == a->len && first_non_ascii(q, b->len) == b->len) {
        if (a->len != b->len) return false;
        for (int64_t i = 0; i < a->len; i++) {
            if (ascii_lower(p[i]) != ascii_lower(q[i])) return false;
        }
        return true;
    }
    Out x = {0}, y = {0};
    map_case(&x, p, a->len, 0, FOLD);
    map_case(&y, q, b->len, 0, FOLD);
    bool same = x.len == y.len && (x.len == 0 || memcmp(x.bytes, y.bytes, (size_t)x.len) == 0);
    free(x.bytes);
    free(y.bytes);
    return same;
}

uint32_t sl_unicode_char_case(uint32_t c, bool upper) {
    const SlCaseRecord *r = &sl_uc_case_records[sl_uc_case(c)];
    return (uint32_t)((int32_t)c + (upper ? r->upper : r->lower));
}

/* White_Space and Char's questions. */

static bool white(const unsigned char *p, int64_t at, int64_t *next) {
    unsigned char b = p[at];
    if (b < 0x80) {
        *next = at + 1;
        return b == ' ' || (b >= '\t' && b <= '\r');
    }
    *next = at;
    return sl_uc_white(decode(p, next));
}

/* Lends: the text itself comes back, held again, when there's nothing to take off. */
SlString *sl_unicode_trim(const SlString *s, bool start, bool end) {
    const unsigned char *p = (const unsigned char *)s->bytes;
    int64_t from = 0, to = s->len, next;
    while (start && from < to && white(p, from, &next)) from = next;
    while (end && to > from) {
        int64_t at = to;
        if (p[to - 1] < 0x80) {
            unsigned char b = p[to - 1];
            if (!(b == ' ' || (b >= '\t' && b <= '\r'))) break;
            to--;
            continue;
        }
        if (!sl_uc_white(decode_before(p, &at))) break;
        to = at;
    }
    if (from == 0 && to == s->len) {
        sl_retain((void *)s);
        return (SlString *)s;
    }
    return sl_string_copy(s->bytes + from, to - from);
}

bool sl_unicode_white(uint32_t c) { return sl_uc_white(c); }
int64_t sl_unicode_props(uint32_t c) { return sl_uc_props(c); }

/* Normalization, as UAX #15 has it: decompose, put marks in canonical order, and for NFC and NFKC compose again. */

enum { HANGUL_S = 0xAC00, HANGUL_L = 0x1100, HANGUL_V = 0x1161, HANGUL_T = 0x11A7, HANGUL_V_COUNT = 21, HANGUL_T_COUNT = 28, HANGUL_COUNT = 11172 };

typedef struct {
    uint32_t *cps;
    int64_t len, cap;
} Cps;

static void cps_push(Cps *c, uint32_t cp) {
    if (c->len == c->cap) {
        c->cap = c->cap ? c->cap * 2 : 64;
        c->cps = realloc(c->cps, (size_t)c->cap * sizeof *c->cps);
        if (!c->cps) abort();
    }
    c->cps[c->len++] = cp;
}

static void push_hangul_or(Cps *out, uint32_t c) {
    uint32_t s = c - HANGUL_S;
    if (s >= HANGUL_COUNT) {
        cps_push(out, c);
        return;
    }
    cps_push(out, HANGUL_L + s / (HANGUL_V_COUNT * HANGUL_T_COUNT));
    cps_push(out, HANGUL_V + s % (HANGUL_V_COUNT * HANGUL_T_COUNT) / HANGUL_T_COUNT);
    if (s % HANGUL_T_COUNT) cps_push(out, HANGUL_T + s % HANGUL_T_COUNT);
}

static void decompose(Cps *out, uint32_t c, bool compat) {
    uint16_t at = sl_uc_decomp(c);
    if (!at) {
        push_hangul_or(out, c);
        return;
    }
    uint16_t head = sl_uc_decomp_pool[at], canon = head & 31, other = (head >> 5) & 31;
    const uint16_t *units = sl_uc_decomp_pool + at + 1;
    int len = canon;
    if (compat && !(head & 1024)) {
        units += canon;
        len = other;
    }
    if (len == 0) { /* only a compatibility decomposition, and this is canonical */
        cps_push(out, c);
        return;
    }
    for (int i = 0; i < len; i++) {
        uint32_t u = units[i];
        if (u >= 0xD800 && u < 0xDC00) u = 0x10000 + ((u - 0xD800) << 10) + (units[++i] - 0xDC00);
        push_hangul_or(out, u);
    }
}

static uint32_t compose(uint32_t a, uint32_t b) {
    if (a - HANGUL_L < 19 && b - HANGUL_V < HANGUL_V_COUNT) return HANGUL_S + ((a - HANGUL_L) * HANGUL_V_COUNT + (b - HANGUL_V)) * HANGUL_T_COUNT;
    if (a - HANGUL_S < HANGUL_COUNT && (a - HANGUL_S) % HANGUL_T_COUNT == 0 && b - HANGUL_T - 1 < HANGUL_T_COUNT - 1) return a + (b - HANGUL_T);
    int lo = 0, hi = sizeof sl_uc_compose_seconds / sizeof *sl_uc_compose_seconds;
    while (lo < hi) {
        int mid = (lo + hi) / 2;
        if (sl_uc_compose_seconds[mid] < b) lo = mid + 1;
        else hi = mid;
    }
    if (lo == sizeof sl_uc_compose_seconds / sizeof *sl_uc_compose_seconds || sl_uc_compose_seconds[lo] != b || a >= 1u << 24) return 0;
    uint32_t key = (a << 8) | (uint32_t)lo;
    lo = 0, hi = sizeof sl_uc_compose_keys / sizeof *sl_uc_compose_keys;
    while (lo < hi) {
        int mid = (lo + hi) / 2;
        if (sl_uc_compose_keys[mid] < key) lo = mid + 1;
        else hi = mid;
    }
    return lo < (int)(sizeof sl_uc_compose_keys / sizeof *sl_uc_compose_keys) && sl_uc_compose_keys[lo] == key ? sl_uc_compose_values[lo] : 0;
}

/* Sorts a run of marks by class, keeping the order of equal ones. A short run, as real text has, is sorted in place. A long one, which only made-up
 * text has, is counted into place, so outside text can't make this take time that grows with the square of its length. */
static void sort_marks(uint32_t *marks, int64_t len) {
    if (len <= 32) {
        for (int64_t i = 1; i < len; i++) {
            uint32_t c = marks[i];
            uint8_t cc = sl_uc_ccc(c);
            int64_t j = i;
            while (j > 0 && sl_uc_ccc(marks[j - 1]) > cc) {
                marks[j] = marks[j - 1];
                j--;
            }
            marks[j] = c;
        }
        return;
    }
    int64_t start[257] = {0}; /* then where each class goes next */
    for (int64_t i = 0; i < len; i++) start[sl_uc_ccc(marks[i]) + 1]++;
    for (int c = 1; c <= 256; c++) start[c] += start[c - 1];
    uint32_t *sorted = malloc((size_t)len * sizeof *sorted);
    if (!sorted) abort();
    for (int64_t i = 0; i < len; i++) sorted[start[sl_uc_ccc(marks[i])]++] = marks[i];
    memcpy(marks, sorted, (size_t)len * sizeof *sorted);
    free(sorted);
}

/* `form` is 0 for NFC, 1 for NFD, 2 for NFKC and 3 for NFKD. Lends the text, which comes back held again when it's all ASCII. */
SlString *sl_unicode_normalize(const SlString *s, int64_t form) {
    const unsigned char *p = (const unsigned char *)s->bytes;
    int64_t n = s->len;
    if (first_non_ascii(p, n) == n) {
        sl_retain((void *)s);
        return (SlString *)s;
    }
    bool compat = form >= 2, composed = form % 2 == 0;
    Cps cps = {0};
    for (int64_t at = 0; at < n;) decompose(&cps, decode(p, &at), compat);
    /* Canonical order: each run of marks sorted by class, keeping the order of equal ones. */
    for (int64_t i = 0; i < cps.len;) {
        if (sl_uc_ccc(cps.cps[i]) == 0) {
            i++;
            continue;
        }
        int64_t end = i + 1;
        while (end < cps.len && sl_uc_ccc(cps.cps[end]) != 0) end++;
        sort_marks(cps.cps + i, end - i);
        i = end;
    }
    if (composed && cps.len > 0) {
        int64_t starter = 0, kept = 1;
        int last = sl_uc_ccc(cps.cps[0]) ? 256 : 0;
        for (int64_t i = 1; i < cps.len; i++) {
            uint32_t c = cps.cps[i];
            int cc = sl_uc_ccc(c);
            uint32_t made = compose(cps.cps[starter], c);
            if (made && (last < cc || last == 0)) {
                cps.cps[starter] = made;
                continue;
            }
            if (cc == 0) starter = kept;
            last = cc;
            cps.cps[kept++] = c;
        }
        cps.len = kept;
    }
    Out o = {0};
    out_room(&o, n + 8);
    for (int64_t i = 0; i < cps.len; i++) out_char(&o, cps.cps[i]);
    free(cps.cps);
    return out_finish(&o);
}

/* Grapheme clusters, as UAX #29 has extended ones. */

static int grapheme_kind(uint32_t c, uint8_t v) {
    int kind = v & 15;
    if (kind == SL_GB_LV && (c - HANGUL_S) % HANGUL_T_COUNT != 0) kind = SL_GB_LVT;
    return kind;
}

/* Where the cluster that starts at `at` ends. */
int64_t sl_grapheme_end(const SlString *s, int64_t at) {
    const unsigned char *p = (const unsigned char *)s->bytes;
    int64_t n = s->len;
    /* Two ASCII characters always have a break between them, apart from CR LF. */
    if (p[at] < 0x80 && (at + 1 == n || (p[at + 1] < 0x80 && !(p[at] == '\r' && p[at + 1] == '\n')))) return at + 1;
    int64_t next = at;
    uint32_t c = decode(p, &next);
    uint8_t v = sl_uc_grapheme(c);
    int prev = grapheme_kind(c, v);
    /* What came before, for the rules that look further back: how many regional indicators in a row; a pictograph and then Extend, and then a ZWJ; a
     * consonant and then Extend or Linker, with a Linker among them. */
    int regional = prev == SL_GB_REGIONAL_INDICATOR, emoji = (v & SL_GB_PICTOGRAPHIC) ? 1 : 0, conjunct = (v >> 5) == SL_INCB_CONSONANT ? 1 : 0;
    while (next < n) {
        int64_t after = next;
        uint32_t d = decode(p, &after);
        uint8_t w = sl_uc_grapheme(d);
        int kind = grapheme_kind(d, w), incb = w >> 5;
        bool join;
        if (prev == SL_GB_CR && kind == SL_GB_LF) join = true;
        else if (prev == SL_GB_CONTROL || prev == SL_GB_CR || prev == SL_GB_LF) join = false;
        else if (kind == SL_GB_CONTROL || kind == SL_GB_CR || kind == SL_GB_LF) join = false;
        else if (prev == SL_GB_L && (kind == SL_GB_L || kind == SL_GB_V || kind == SL_GB_LV || kind == SL_GB_LVT)) join = true;
        else if ((prev == SL_GB_LV || prev == SL_GB_V) && (kind == SL_GB_V || kind == SL_GB_T)) join = true;
        else if ((prev == SL_GB_LVT || prev == SL_GB_T) && kind == SL_GB_T) join = true;
        else if (kind == SL_GB_EXTEND || kind == SL_GB_ZWJ || kind == SL_GB_SPACINGMARK || prev == SL_GB_PREPEND) join = true;
        else if (incb == SL_INCB_CONSONANT && conjunct == 2) join = true;
        else if (prev == SL_GB_ZWJ && (w & SL_GB_PICTOGRAPHIC) && emoji == 2) join = true;
        else join = prev == SL_GB_REGIONAL_INDICATOR && kind == SL_GB_REGIONAL_INDICATOR && regional % 2 == 1;
        if (!join) break;
        regional = kind == SL_GB_REGIONAL_INDICATOR ? regional + 1 : 0;
        if (w & SL_GB_PICTOGRAPHIC) emoji = 1;
        else if (emoji == 1 && kind == SL_GB_EXTEND) emoji = 1;
        else if (emoji == 1 && kind == SL_GB_ZWJ) emoji = 2;
        else emoji = 0;
        if (incb == SL_INCB_CONSONANT) conjunct = 1;
        else if (incb == SL_INCB_LINKER && conjunct) conjunct = 2;
        else if (incb != SL_INCB_EXTEND) conjunct = 0;
        prev = kind;
        next = after;
    }
    return next;
}

SlString *sl_grapheme_at(const SlString *s, int64_t at, int64_t *next) {
    *next = sl_grapheme_end(s, at);
    return sl_string_copy(s->bytes + at, *next - at);
}
