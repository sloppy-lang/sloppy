/*
 * What the runtime and `http` look through byte by byte, 16 bytes at a time where the CPU can: SSE2 on x86-64 and NEON on ARM64, which every CPU of each kind has,
 * so nothing has to be asked. UTF-8 is checked with SSSE3's byte shuffle too, on an x86-64 that has it, as Keiser and Lemire's "Validating UTF-8 In Less Than One
 * Instruction Per Byte" has it, and that's asked of the CPU once. Elsewhere, as on WebAssembly, it's a byte at a time.
 *
 * The plain C for each, with `_plain` in its name, is the reference: tests/vector runs both on the same input and checks they agree. A vector reads only whole
 * 16 bytes that are inside what it's given, and the bytes after the last of those go to the plain C, so nothing is read past the end.
 */
#ifndef SLOPPY_VECTOR_H
#define SLOPPY_VECTOR_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__x86_64__)
#include <cpuid.h>
#include <tmmintrin.h> /* Through SSSE3. Avoid parsing all the later extensions on every cold build. */
#define SL_VECTOR_SSE2 1
#elif defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#define SL_VECTOR_NEON 1
#endif

/* Each lane all ones where it matched, and where in `p` the first one is, if any. */
#if defined(SL_VECTOR_SSE2)
#define SL_VECTOR_FIRST(matches, p)                                                                                                                                   \
    do {                                                                                                                                                              \
        const int sl_bits = _mm_movemask_epi8(matches);                                                                                                               \
        if (sl_bits) return (p) + __builtin_ctz((unsigned)sl_bits);                                                                                                  \
    } while (0)
#elif defined(SL_VECTOR_NEON)
/* NEON has no movemask: narrowing each 16-bit lane by 4 bits leaves 4 bits for each byte, in order. */
#define SL_VECTOR_FIRST(matches, p)                                                                                                                                   \
    do {                                                                                                                                                              \
        const uint64_t sl_bits = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(matches), 4)), 0);                                              \
        if (sl_bits) return (p) + (__builtin_ctzll(sl_bits) >> 2);                                                                                                   \
    } while (0)
#endif

/* What a JSON string has to escape: `"`, `\` and the control characters. */
static inline bool sl_json_special(unsigned char c) { return c < 0x20 || c == '"' || c == '\\'; }

static inline const unsigned char *sl_json_plain_end_plain(const unsigned char *p, const unsigned char *end) {
    while (p < end && !sl_json_special(*p)) p++;
    return p;
}

/* The first byte from `p` that a JSON string has to escape, or `end`. */
static inline const unsigned char *sl_json_plain_end(const unsigned char *p, const unsigned char *end) {
#if defined(SL_VECTOR_SSE2)
    const __m128i quote = _mm_set1_epi8('"'), backslash = _mm_set1_epi8('\\'), control = _mm_set1_epi8(0x1F);
    for (; end - p >= 16; p += 16) {
        const __m128i v = _mm_loadu_si128((const __m128i *)p);
        const __m128i low = _mm_cmpeq_epi8(_mm_min_epu8(v, control), v); /* at most 0x1F, unsigned */
        SL_VECTOR_FIRST(_mm_or_si128(low, _mm_or_si128(_mm_cmpeq_epi8(v, quote), _mm_cmpeq_epi8(v, backslash))), p);
    }
#elif defined(SL_VECTOR_NEON)
    const uint8x16_t quote = vdupq_n_u8('"'), backslash = vdupq_n_u8('\\'), space = vdupq_n_u8(0x20);
    for (; end - p >= 16; p += 16) {
        const uint8x16_t v = vld1q_u8(p);
        SL_VECTOR_FIRST(vorrq_u8(vcltq_u8(v, space), vorrq_u8(vceqq_u8(v, quote), vceqq_u8(v, backslash))), p);
    }
#endif
    return sl_json_plain_end_plain(p, end);
}

/* What can't be in an HTTP field's value: a control character other than a tab, or DEL. */
static inline bool sl_field_unsafe(unsigned char c) { return (c < 0x20 && c != '\t') || c == 0x7F; }

static inline const unsigned char *sl_field_unsafe_at_plain(const unsigned char *p, const unsigned char *end) {
    while (p < end && !sl_field_unsafe(*p)) p++;
    return p;
}

/* The first byte from `p` that can't be in a field's value, or `end`. */
static inline const unsigned char *sl_field_unsafe_at(const unsigned char *p, const unsigned char *end) {
#if defined(SL_VECTOR_SSE2)
    const __m128i control = _mm_set1_epi8(0x1F), tab = _mm_set1_epi8('\t'), del = _mm_set1_epi8(0x7F);
    for (; end - p >= 16; p += 16) {
        const __m128i v = _mm_loadu_si128((const __m128i *)p);
        const __m128i low = _mm_andnot_si128(_mm_cmpeq_epi8(v, tab), _mm_cmpeq_epi8(_mm_min_epu8(v, control), v));
        SL_VECTOR_FIRST(_mm_or_si128(low, _mm_cmpeq_epi8(v, del)), p);
    }
#elif defined(SL_VECTOR_NEON)
    const uint8x16_t space = vdupq_n_u8(0x20), tab = vdupq_n_u8('\t'), del = vdupq_n_u8(0x7F);
    for (; end - p >= 16; p += 16) {
        const uint8x16_t v = vld1q_u8(p);
        SL_VECTOR_FIRST(vorrq_u8(vbicq_u8(vcltq_u8(v, space), vceqq_u8(v, tab)), vceqq_u8(v, del)), p);
    }
#endif
    return sl_field_unsafe_at_plain(p, end);
}

/* How many bytes the UTF-8 character here takes, or 0 if it isn't one: as the standard has it, with no overlong forms, no surrogates and nothing past U+10FFFF. */
static inline int64_t sl_utf8_step(const unsigned char *s, int64_t left) {
    unsigned char a = s[0];
    if (a < 0x80) return 1;
    if (a < 0xC2 || a > 0xF4 || left < 2) return 0;
    unsigned char b = s[1];
    if (a < 0xE0) return (b & 0xC0) == 0x80 ? 2 : 0;
    if (left < 3 || (s[2] & 0xC0) != 0x80) return 0;
    if (a < 0xF0) return b >= (a == 0xE0 ? 0xA0 : 0x80) && b <= (a == 0xED ? 0x9F : 0xBF) ? 3 : 0;
    if (left < 4 || (s[3] & 0xC0) != 0x80) return 0;
    return b >= (a == 0xF0 ? 0x90 : 0x80) && b <= (a == 0xF4 ? 0x8F : 0xBF) ? 4 : 0;
}

/* A character at a time, with ASCII skipped 8 bytes at a time, which is most of what comes in. */
static inline bool sl_utf8_valid_plain(const unsigned char *s, int64_t len) {
    for (int64_t i = 0, n; i < len; i += n) {
        uint64_t word;
        if (len - i >= 8 && (memcpy(&word, s + i, 8), (word & 0x8080808080808080ull) == 0)) {
            n = 8;
            continue;
        }
        n = sl_utf8_step(s + i, len - i);
        if (!n) return false;
    }
    return true;
}

/* The same, with ASCII skipped 16 bytes at a time. */
static inline bool sl_utf8_valid_ascii16(const unsigned char *s, int64_t len) {
    for (int64_t i = 0, n; i < len; i += n) {
#if defined(SL_VECTOR_SSE2)
        if (len - i >= 16 && _mm_movemask_epi8(_mm_loadu_si128((const __m128i *)(s + i))) == 0) {
            n = 16;
            continue;
        }
#elif defined(SL_VECTOR_NEON)
        if (len - i >= 16 && vmaxvq_u8(vld1q_u8(s + i)) < 0x80) {
            n = 16;
            continue;
        }
#endif
        n = sl_utf8_step(s + i, len - i);
        if (!n) return false;
    }
    return true;
}

#if defined(SL_VECTOR_SSE2)
/* Each byte and the one before it say which errors they could be part of, by a bit for each, looked up by their halves: an error is a bit all three lookups have.
 * A third or fourth byte of a character has to be a continuation byte, which the lookups can't see, so that's checked apart. */
enum {
    SL_U8_TOO_SHORT = 1 << 0,  /* a lead byte or ASCII after a lead byte */
    SL_U8_TOO_LONG = 1 << 1,   /* a continuation byte after ASCII */
    SL_U8_OVERLONG_3 = 1 << 2, /* E0 then 80 to 9F */
    SL_U8_TOO_LARGE = 1 << 3,  /* past U+10FFFF */
    SL_U8_SURROGATE = 1 << 4,  /* ED then A0 to BF */
    SL_U8_OVERLONG_2 = 1 << 5, /* C0 or C1 */
    SL_U8_TOO_LARGE_1000 = 1 << 6,
    SL_U8_OVERLONG_4 = 1 << 6, /* F0 then 80 to 8F */
    SL_U8_TWO_CONTS = 1 << 7,  /* a continuation byte after one, which is right only where a lead byte needs it */
    SL_U8_CARRY = SL_U8_TOO_SHORT | SL_U8_TOO_LONG | SL_U8_TWO_CONTS,
};

__attribute__((target("ssse3"))) static inline bool sl_utf8_valid_ssse3(const unsigned char *s, int64_t len) {
    const __m128i first_high = _mm_setr_epi8(SL_U8_TOO_LONG, SL_U8_TOO_LONG, SL_U8_TOO_LONG, SL_U8_TOO_LONG, SL_U8_TOO_LONG, SL_U8_TOO_LONG, SL_U8_TOO_LONG,
                                             SL_U8_TOO_LONG, (char)SL_U8_TWO_CONTS, (char)SL_U8_TWO_CONTS, (char)SL_U8_TWO_CONTS, (char)SL_U8_TWO_CONTS,
                                             SL_U8_TOO_SHORT | SL_U8_OVERLONG_2, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT | SL_U8_OVERLONG_3 | SL_U8_SURROGATE,
                                             SL_U8_TOO_SHORT | SL_U8_TOO_LARGE | SL_U8_TOO_LARGE_1000 | SL_U8_OVERLONG_4);
    const char large = (char)(SL_U8_CARRY | SL_U8_TOO_LARGE | SL_U8_TOO_LARGE_1000);
    const __m128i first_low = _mm_setr_epi8((char)(SL_U8_CARRY | SL_U8_OVERLONG_3 | SL_U8_OVERLONG_2 | SL_U8_OVERLONG_4), (char)(SL_U8_CARRY | SL_U8_OVERLONG_2),
                                            (char)SL_U8_CARRY, (char)SL_U8_CARRY, (char)(SL_U8_CARRY | SL_U8_TOO_LARGE), large, large, large, large, large, large, large,
                                            large, (char)(SL_U8_CARRY | SL_U8_TOO_LARGE | SL_U8_TOO_LARGE_1000 | SL_U8_SURROGATE), large, large);
    const char conts = (char)(SL_U8_TOO_LONG | SL_U8_OVERLONG_2 | SL_U8_TWO_CONTS);
    const __m128i second_high = _mm_setr_epi8(SL_U8_TOO_SHORT, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT,
                                              SL_U8_TOO_SHORT, (char)(conts | SL_U8_OVERLONG_3 | SL_U8_TOO_LARGE_1000 | SL_U8_OVERLONG_4),
                                              (char)(conts | SL_U8_OVERLONG_3 | SL_U8_TOO_LARGE), (char)(conts | SL_U8_SURROGATE | SL_U8_TOO_LARGE),
                                              (char)(conts | SL_U8_SURROGATE | SL_U8_TOO_LARGE), SL_U8_TOO_SHORT, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT, SL_U8_TOO_SHORT);
    const __m128i nibble = _mm_set1_epi8(0x0F);
    /* A block whose last bytes start a character that needs more than the block has left: 2 bytes or more from the 15th byte on, 3 from the 14th, 4 from the 13th. */
    const __m128i incomplete_above = _mm_setr_epi8(-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, (char)(0xF0 - 1), (char)(0xE0 - 1), (char)(0xC0 - 1));
    __m128i before = _mm_setzero_si128(), error = _mm_setzero_si128(), incomplete = _mm_setzero_si128();
    int64_t i = 0;
    for (; len - i >= 16; i += 16) {
        const __m128i in = _mm_loadu_si128((const __m128i *)(s + i));
        if (_mm_movemask_epi8(in) == 0) {
            error = _mm_or_si128(error, incomplete);
        } else {
            const __m128i prev1 = _mm_alignr_epi8(in, before, 15), prev2 = _mm_alignr_epi8(in, before, 14), prev3 = _mm_alignr_epi8(in, before, 13);
            const __m128i special = _mm_and_si128(_mm_and_si128(_mm_shuffle_epi8(first_high, _mm_and_si128(_mm_srli_epi16(prev1, 4), nibble)),
                                                                _mm_shuffle_epi8(first_low, _mm_and_si128(prev1, nibble))),
                                                  _mm_shuffle_epi8(second_high, _mm_and_si128(_mm_srli_epi16(in, 4), nibble)));
            /* Only 111_____ two before, or 1111____ three before, comes out at 0x80 or more. */
            const __m128i needs_continuation = _mm_or_si128(_mm_subs_epu8(prev2, _mm_set1_epi8((char)(0xE0 - 0x80))), _mm_subs_epu8(prev3, _mm_set1_epi8((char)(0xF0 - 0x80))));
            error = _mm_or_si128(error, _mm_xor_si128(_mm_and_si128(needs_continuation, _mm_set1_epi8((char)0x80)), special));
        }
        incomplete = _mm_subs_epu8(in, incomplete_above);
        before = in;
    }
    if (_mm_movemask_epi8(_mm_cmpeq_epi8(error, _mm_setzero_si128())) != 0xFFFF) return false;
    /* The character the blocks end in may go on past them, so the rest starts at the last lead byte or ASCII in their last three bytes. If all three are
     * continuation bytes, a character ended at the end, or the blocks were wrong already. */
    int64_t from = i;
    for (int64_t k = i - 1; k >= 0 && k >= i - 3; k--) {
        if ((s[k] & 0xC0) != 0x80) {
            from = k;
            break;
        }
    }
    return sl_utf8_valid_plain(s + from, len - from);
}

/* Whether this CPU has SSSE3: asked once, as 0 or 1, with -1 for not yet. */
static int sl_vector_ssse3 = -1;

static inline bool sl_has_ssse3(void) {
    int has = __atomic_load_n(&sl_vector_ssse3, __ATOMIC_RELAXED);
    if (has < 0) {
        unsigned a, b, c, d;
        has = __get_cpuid(1, &a, &b, &c, &d) && (c & 1u << 9);
        __atomic_store_n(&sl_vector_ssse3, has, __ATOMIC_RELAXED);
    }
    return has;
}
#endif

/* Whether these bytes are valid UTF-8. */
static inline bool sl_utf8_valid_bytes(const unsigned char *s, int64_t len) {
#if defined(SL_VECTOR_SSE2)
    if (len >= 16 && sl_has_ssse3()) return sl_utf8_valid_ssse3(s, len);
#endif
#if defined(SL_VECTOR_SSE2) || defined(SL_VECTOR_NEON)
    return sl_utf8_valid_ascii16(s, len);
#else
    return sl_utf8_valid_plain(s, len);
#endif
}

#endif
