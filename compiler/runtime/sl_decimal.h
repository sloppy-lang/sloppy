/* `Decimal`, included only by a program that uses one, so the rest pay nothing. See sloppy-dev's plans/decimal-plan.md.
 *
 * 16 bytes: a 113-bit coefficient, which holds every number of up to 34 digits, a 14-bit scale and a sign. The value is the coefficient over 10 to
 * the scale. A zero is never negative, so equal values with the same scale are equal word for word.
 *
 * A scale of all ones is the heap form: `lo` points to a counted, immutable `SlDecHeap` with the scale and the coefficient's digits in base 10^9,
 * and `hi` keeps only the sign. A value is on the heap exactly when it has more than 34 digits or 16383 places, so each value and scale has one
 * form, and whatever fits comes back inline. Up to PostgreSQL's limits: 131072 digits before the point and 16383 after.
 *
 * What can fail returns why, or NULL, and the SL_DEC_ macros panic where the program called it, as SL_ADD does. Two inline values that line up go
 * through `static inline` code; the rest goes through the cold functions after them, which only a program that reaches them links. */
#ifndef SL_DECIMAL_H
#define SL_DECIMAL_H

#include "sloppy.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint64_t lo, hi; } SlDecimal; /* hi: bit 63 the sign, bits 49..62 the scale, bits 0..48 the coefficient's top */
typedef unsigned __int128 SlU128;

/* The heap form: `len` limbs of base 10^9, least significant first, with no zero at the top. Never changed once made. */
typedef struct SlDecHeap {
    SlObj h;
    int32_t scale;
    int32_t len;
    uint32_t limb[];
} SlDecHeap;

#define SL_DEC_SIGN 0x8000000000000000ULL
#define SL_DEC_TOP 0x0001FFFFFFFFFFFFULL
#define SL_DEC_SCALE_BITS 0x7FFE000000000000ULL /* all ones in the scale: the heap form */
#define SL_DEC_HEAP_SCALE 16383
#define SL_DEC_MAX_SCALE 16382 /* inline */
#define SL_DEC_LIMIT_SCALE 16383 /* PostgreSQL's */
#define SL_DEC_LIMIT_WHOLE 131072 /* PostgreSQL's, before the point */
#define SL_DEC_LIMIT ((SlU128)10000000000000000000ULL * 1000000000000000ULL) /* 10^34 */
#define SL_DEC_BASE 1000000000U
#define SL_DEC_COLD __attribute__((cold, noinline, unused))

#define SL_DEC_TOO_LONG "a `Decimal` can have at most 131072 digits before the point"
#define SL_DEC_TOO_FINE "a `Decimal` can have at most 16383 digits after the point"
#define SL_DEC_BY_ZERO "division by zero"
#define SL_DEC_REM_ZERO "remainder by zero"
#define SL_DEC_NEGATIVE_SCALE "a `Decimal`'s scale can't be negative"
#define SL_DEC_UNFIT "the value doesn't fit in the type it was converted to"

/* Which way to round, by `RoundingMode`'s tags, in the order the prelude declares them. */
enum { SL_ROUND_HALF_EXPAND, SL_ROUND_FLOOR, SL_ROUND_CEIL, SL_ROUND_TRUNC, SL_ROUND_EXPAND, SL_ROUND_HALF_CEIL, SL_ROUND_HALF_FLOOR, SL_ROUND_HALF_TRUNC, SL_ROUND_HALF_EVEN };

/* `own` says which operands the operation lets go of once it's done, `a` 1 and `b` 2: a temporary used once needs no release of its own. Only
 * the cold paths can be given a heap form, so the fast paths never have anything to let go. They give the value back in registers, and only a
 * cold path, which takes `where`, can panic. */
#define SL_DEC_ADD(a, b, own, where) sl_dec_add(a, b, own, where)
#define SL_DEC_SUB(a, b, own, where) sl_dec_sub(a, b, own, where)
#define SL_DEC_MUL(a, b, own, where) sl_dec_mul(a, b, own, where)
#define SL_DEC_REM(a, b, own, where) sl_dec_rem(a, b, own, where)
#define SL_DEC_TO_INT(a, where) ({ int64_t sl_dr SL_QUIET = 0; const char *sl_de SL_QUIET = sl_dec_to_int(&sl_dr, a); if (SL_UNLIKELY(sl_de != NULL)) sl_panic(where, sl_de); sl_dr; })

static inline bool sl_dec_is_heap(SlDecimal d) { return (d.hi & SL_DEC_SCALE_BITS) == SL_DEC_SCALE_BITS; }
/* The scale's top bit: the heap form has it, and so does an inline value of 8192 places or more. One instruction tells the fast paths and the
 * counting that a value is neither, and what has it goes the slow way, which looks again. */
#define SL_DEC_WIDE_BIT 0x4000000000000000ULL
/* Whether two values aren't at one scale, or are wide: the fast paths take the rest, which are inline. */
static inline bool sl_dec_apart(SlDecimal a, SlDecimal b) { return (((a.hi ^ b.hi) & SL_DEC_SCALE_BITS) | (a.hi & SL_DEC_WIDE_BIT)) != 0; }
static inline SlDecHeap *sl_dec_heap(SlDecimal d) { return (SlDecHeap *)(uintptr_t)d.lo; }
static inline SlU128 sl_dec_coef(SlDecimal d) { return (SlU128)(d.hi & SL_DEC_TOP) << 64 | d.lo; }
static inline int sl_dec_scale(SlDecimal d) { return (int)(d.hi >> 49 & 0x3FFF); }
static inline bool sl_dec_negative(SlDecimal d) { return d.hi >> 63; }

/* A copy that's kept, and one let go: only the heap form counts, and the test inline is the wide bit's. */
static void sl_dec_retain_wide(SlDecimal d) __attribute__((cold, noinline, unused));
static void sl_dec_retain_wide(SlDecimal d) {
    if (sl_dec_is_heap(d)) sl_retain(sl_dec_heap(d));
}
static void sl_dec_release_wide(SlDecimal d) __attribute__((cold, noinline, unused));
static void sl_dec_release_wide(SlDecimal d) {
    if (sl_dec_is_heap(d)) sl_release(sl_dec_heap(d));
}
static inline void sl_dec_retain(SlDecimal d) {
    if (SL_UNLIKELY(d.hi & SL_DEC_WIDE_BIT)) sl_dec_retain_wide(d);
}
static inline void sl_dec_release(SlDecimal d) {
    if (SL_UNLIKELY(d.hi & SL_DEC_WIDE_BIT)) sl_dec_release_wide(d);
}
static inline SlDecimal sl_dec_kept(SlDecimal d) {
    sl_dec_retain(d);
    return d;
}
/* Marks the heap form as going to another core. It holds nothing counted. */
static inline void sl_dec_share(SlDecimal d) {
    if (sl_dec_is_heap(d)) sl_share_add(&sl_dec_heap(d)->h);
}

static inline bool sl_dec_is_zero(SlDecimal d) {
    if (SL_UNLIKELY(sl_dec_is_heap(d))) return sl_dec_heap(d)->len == 0;
    return (d.lo | (d.hi & SL_DEC_TOP)) == 0;
}
static inline int64_t sl_dec_scale_of(SlDecimal d) { return sl_dec_is_heap(d) ? sl_dec_heap(d)->scale : sl_dec_scale(d); }
static inline int64_t sl_dec_sign_of(SlDecimal d) { return sl_dec_is_zero(d) ? 0 : sl_dec_negative(d) ? -1 : 1; }

/* For a literal, whose parts the compiler has checked. One past 34 digits points to an immortal `SlDecHeap` the compiler wrote out. */
#define SL_DEC_LIT(lo, hi) ((SlDecimal){(lo), (hi)})

static inline SlDecimal sl_dec_raw(bool negative, int scale, SlU128 c) {
    return (SlDecimal){(uint64_t)c, (uint64_t)(c >> 64) | (uint64_t)scale << 49 | (c != 0 && negative ? SL_DEC_SIGN : 0)};
}

static const char *sl_dec_pack_wide(SlDecimal *out, bool negative, int64_t scale, SlU128 c) SL_DEC_COLD;

static inline const char *sl_dec_pack(SlDecimal *out, bool negative, int scale, SlU128 c) {
    if (SL_UNLIKELY(c >= SL_DEC_LIMIT || scale > SL_DEC_MAX_SCALE)) return sl_dec_pack_wide(out, negative, scale, c);
    *out = sl_dec_raw(negative, scale, c);
    return NULL;
}

/* 10^n, for n from 0 to 38. */
static inline SlU128 sl_dec_ten(int n) {
    static const uint64_t small[20] = {1ULL, 10ULL, 100ULL, 1000ULL, 10000ULL, 100000ULL, 1000000ULL, 10000000ULL, 100000000ULL, 1000000000ULL, 10000000000ULL, 100000000000ULL, 1000000000000ULL,
        10000000000000ULL, 100000000000000ULL, 1000000000000000ULL, 10000000000000000ULL, 100000000000000000ULL, 1000000000000000000ULL, 10000000000000000000ULL};
    return n < 20 ? (SlU128)small[n] : (SlU128)small[19] * small[n - 19];
}

/* `c` times 10^n, or false if that doesn't fit in 128 bits. Under 2^64 and by 10^19 or less, it's one multiply that can't overflow. */
static inline bool sl_dec_scale_up(SlU128 *c, int64_t n) {
    if (*c == 0 || n == 0) return true;
    if (n > 38) return false;
    if ((uint64_t)(*c >> 64) == 0 && n < 20) {
        *c = (SlU128)(uint64_t)*c * (uint64_t)sl_dec_ten((int)n);
        return true;
    }
    return !__builtin_mul_overflow(*c, sl_dec_ten((int)n), c);
}

/* c / d, and c % d in `r`. clang makes each 128-bit `/` and `%` a call, so two that fit 64 bits, as nearly all do, take one division. */
static inline SlU128 sl_dec_divmod(SlU128 c, SlU128 d, SlU128 *r) {
    if (((uint64_t)(c >> 64) | (uint64_t)(d >> 64)) == 0) {
        uint64_t q = (uint64_t)c / (uint64_t)d;
        *r = (uint64_t)c - q * (uint64_t)d;
        return q;
    }
    SlU128 q = c / d;
    *r = c - q * d;
    return q;
}

/* c % 10, with no call: 2^64 is 6 more than a multiple of 10. */
static inline unsigned sl_dec_mod10(SlU128 c) {
    return (unsigned)(((uint64_t)(c >> 64) % 10 * 6 + (uint64_t)c % 10) % 10);
}

static const char *sl_dec_add_unaligned(SlDecimal *out, SlDecimal a, SlDecimal b, int own) SL_DEC_COLD;
static int sl_dec_cmp_unaligned(SlDecimal a, SlDecimal b) __attribute__((noinline, unused)); /* not cold: a price and a rate of 3 places are common */
static const char *sl_dec_rem_unaligned(SlDecimal *out, SlDecimal a, SlDecimal b, int own) SL_DEC_COLD;
static const char *sl_dec_mul_big(SlDecimal *out, SlDecimal a, SlDecimal b, int own) SL_DEC_COLD;
static SlDecimal sl_dec_normalized_big(SlDecimal d) SL_DEC_COLD;
static uint64_t sl_dec_hash_big(SlDecimal d, uint64_t (*leaf)(uint64_t)) SL_DEC_COLD;
static const char *sl_dec_to_int_big(int64_t *out, SlDecimal d) SL_DEC_COLD;
static double sl_dec_to_double_big(SlDecimal d) SL_DEC_COLD;
static void sl_b_dec_big(SlBuilder *b, SlDecimal d) SL_DEC_COLD;
static const char *sl_dec_round_big(SlDecimal *out, SlDecimal d, int64_t scale, int64_t mode) SL_DEC_COLD;
static const char *sl_dec_move_point_big(SlDecimal *out, SlDecimal d, int64_t n) SL_DEC_COLD;
static const char *sl_dec_divide_big(SlDecimal *out, SlDecimal a, SlDecimal b, int64_t scale, int64_t mode) SL_DEC_COLD;

/* An operation's cold path: its answer, or a panic at `where`. This header comes before a program with tasks makes `sl_panic` the one that
 * returns, for the code after it to unwind, so it asks for that one as `sl_check_failed` in sloppy.c does. */
extern void (*sl_panic_soft_hook)(const char *where, const char *why);
typedef const char *(*SlDecOp)(SlDecimal *out, SlDecimal a, SlDecimal b, int own);
static SlDecimal sl_dec_slow(SlDecOp op, SlDecimal a, SlDecimal b, int own, const char *where) SL_DEC_COLD;
static SlDecimal sl_dec_slow(SlDecOp op, SlDecimal a, SlDecimal b, int own, const char *where) {
    SlDecimal out = {0, 0};
    const char *why = op(&out, a, b, own);
    if (why) {
        if (sl_panic_soft_hook) sl_panic_soft_hook(where, why);
        else sl_panic(where, why);
    }
    return out;
}

/* An inline value's coefficient that's grown past 34 digits, at a scale that's inline: on the heap, which it fits. */
static SlDecimal sl_dec_spill(bool negative, int scale, SlU128 c) SL_DEC_COLD;
static SlDecimal sl_dec_spill(bool negative, int scale, SlU128 c) {
    SlDecimal out = {0, 0};
    sl_dec_pack_wide(&out, negative, scale, c);
    return out;
}

/* Two values at different scales, or one that's wide. Two inline ones that still fit once lined up, as a price and a rate of 3 places do, are
 * added here; the rest go the slow way. It isn't cold, as that mix is common, and an inline value has nothing to let go. */
static SlDecimal sl_dec_add_apart(SlDecimal a, SlDecimal b, int own, const char *where) __attribute__((noinline, unused));
static SlDecimal sl_dec_add_apart(SlDecimal a, SlDecimal b, int own, const char *where) {
    if (!((a.hi | b.hi) & SL_DEC_WIDE_BIT)) {
        int sa = sl_dec_scale(a), sb = sl_dec_scale(b), scale = sa > sb ? sa : sb;
        SlU128 ca = sl_dec_coef(a), cb = sl_dec_coef(b), c;
        if (sl_dec_scale_up(&ca, scale - sa) && sl_dec_scale_up(&cb, scale - sb) && ca < SL_DEC_LIMIT && cb < SL_DEC_LIMIT) {
            bool negative = sl_dec_negative(a);
            if (negative == sl_dec_negative(b)) {
                c = ca + cb;
            } else if (ca >= cb) {
                c = ca - cb;
            } else {
                c = cb - ca;
                negative = !negative;
            }
            if (c < SL_DEC_LIMIT) return sl_dec_raw(negative, scale, c);
        }
    }
    return sl_dec_slow(sl_dec_add_unaligned, a, b, own, where);
}

/* Two inline values at the same scale take the fast path. Neither coefficient is past 10^34 there, so the sum fits 128 bits. */
static inline SlDecimal sl_dec_add(SlDecimal a, SlDecimal b, int own, const char *where) {
    if (SL_UNLIKELY(sl_dec_apart(a, b))) return sl_dec_add_apart(a, b, own, where);
    int scale = sl_dec_scale(a);
    bool negative = sl_dec_negative(a);
    SlU128 ca = sl_dec_coef(a), cb = sl_dec_coef(b), c;
    if (negative == sl_dec_negative(b)) {
        c = ca + cb;
        if (SL_UNLIKELY(c >= SL_DEC_LIMIT)) return sl_dec_spill(negative, scale, c);
    } else if (ca >= cb) {
        c = ca - cb;
    } else {
        c = cb - ca;
        negative = !negative;
    }
    return sl_dec_raw(negative, scale, c);
}

/* An owned value, as the heap form is shared rather than copied. */
static inline SlDecimal sl_dec_neg(SlDecimal a) {
    if (!sl_dec_is_zero(a)) a.hi ^= SL_DEC_SIGN;
    return sl_dec_kept(a);
}

static inline SlDecimal sl_dec_abs(SlDecimal a) {
    a.hi &= ~SL_DEC_SIGN;
    return sl_dec_kept(a);
}

/* A zero with its sign flipped is only ever an operand here: whatever's made from it is made by `sl_dec_raw` or `sl_dec_make`, which never
 * give a zero a sign. */
static inline SlDecimal sl_dec_sub(SlDecimal a, SlDecimal b, int own, const char *where) {
    b.hi ^= SL_DEC_SIGN;
    return sl_dec_add(a, b, own, where);
}

static inline SlDecimal sl_dec_mul(SlDecimal a, SlDecimal b, int own, const char *where) {
    SlU128 c;
    int scale = sl_dec_scale(a) + sl_dec_scale(b);
    /* A heap operand has the scale 16383 here, and so does a product that needs the heap form for its places. Two coefficients under 2^64, as
     * most are, are one multiply that can't overflow. Past 128 bits is past 34 digits. */
    if (SL_UNLIKELY(scale >= SL_DEC_HEAP_SCALE)) return sl_dec_slow(sl_dec_mul_big, a, b, own, where);
    if (__builtin_expect(((a.hi | b.hi) & SL_DEC_TOP) == 0, 1)) c = (SlU128)a.lo * b.lo;
    else if (__builtin_mul_overflow(sl_dec_coef(a), sl_dec_coef(b), &c)) return sl_dec_slow(sl_dec_mul_big, a, b, own, where);
    bool negative = sl_dec_negative(a) != sl_dec_negative(b);
    if (SL_UNLIKELY(c >= SL_DEC_LIMIT)) return sl_dec_spill(negative, scale, c);
    return sl_dec_raw(negative, scale, c);
}

/* With the sign of `a`, as `int`'s `%` has. Inline at one scale, the remainder is less than `b`, so it's inline too. */
static inline SlDecimal sl_dec_rem(SlDecimal a, SlDecimal b, int own, const char *where) {
    if (SL_UNLIKELY(sl_dec_apart(a, b) || sl_dec_coef(b) == 0)) return sl_dec_slow(sl_dec_rem_unaligned, a, b, own, where);
    SlU128 r;
    sl_dec_divmod(sl_dec_coef(a), sl_dec_coef(b), &r);
    return sl_dec_raw(sl_dec_negative(a), sl_dec_scale(a), r);
}

/* -1, 0 or 1, by value: 2.0 and 2.00 are equal. */
static inline int sl_dec_cmp(SlDecimal a, SlDecimal b) {
    bool na = sl_dec_negative(a), nb = sl_dec_negative(b);
    if (na != nb) return na ? -1 : 1;
    if (SL_UNLIKELY(sl_dec_apart(a, b))) return sl_dec_cmp_unaligned(a, b);
    SlU128 ca = sl_dec_coef(a), cb = sl_dec_coef(b);
    int m = ca < cb ? -1 : ca > cb;
    return na ? -m : m;
}

/* Each value and scale has one form, so two inline values at one scale are equal only word for word. */
static inline bool sl_dec_eq(SlDecimal a, SlDecimal b) {
    if (a.lo == b.lo && a.hi == b.hi) return true;
    int sa = sl_dec_scale(a);
    if (sa == sl_dec_scale(b) && sa != SL_DEC_HEAP_SCALE) return false;
    return sl_dec_cmp_unaligned(a, b) == 0;
}

/* Without trailing zeros, so equal values are the same words: 2.50 is 2.5, and any zero is 0. Owned. */
static inline SlDecimal sl_dec_normalized(SlDecimal d) {
    int scale = sl_dec_scale(d);
    if (scale == 0) return d;
    if (SL_UNLIKELY(scale == SL_DEC_HEAP_SCALE)) return sl_dec_normalized_big(d);
    SlU128 c = sl_dec_coef(d), r;
    if (c == 0) return (SlDecimal){0, 0};
    if (sl_dec_mod10(c) != 0) return d;
    while (scale > 0) {
        SlU128 q = sl_dec_divmod(c, 10, &r);
        if (r != 0) break;
        c = q;
        scale--;
    }
    return sl_dec_raw(sl_dec_negative(d), scale, c);
}

static inline uint64_t sl_dec_hash(SlDecimal d) {
    if (SL_UNLIKELY(sl_dec_is_heap(d))) return sl_dec_hash_big(d, sl_hash_int);
    SlDecimal n = sl_dec_normalized(d);
    return sl_hash_combine(sl_hash_int(n.lo), sl_hash_int(n.hi));
}

/* A map's: the same, from `sl_map_hash_int`'s, so it has the map's key in it. */
static inline uint64_t sl_dec_map_hash(SlDecimal d) {
    if (SL_UNLIKELY(sl_dec_is_heap(d))) return sl_dec_hash_big(d, sl_map_hash_int);
    SlDecimal n = sl_dec_normalized(d);
    return sl_hash_combine(sl_map_hash_int(n.lo), sl_map_hash_int(n.hi));
}

static inline SlDecimal sl_dec_from_int(int64_t n) { return sl_dec_raw(n < 0, 0, n < 0 ? 0 - (uint64_t)n : (uint64_t)n); }
static inline SlDecimal sl_dec_from_uint(uint64_t n) { return sl_dec_raw(false, 0, n); }

/* The whole number from the magnitude `c`, if it fits an `int64_t`. */
static inline const char *sl_dec_int_of(int64_t *out, bool negative, SlU128 c) {
    if (c > (negative ? (SlU128)1 << 63 : ((SlU128)1 << 63) - 1)) return SL_DEC_UNFIT;
    *out = negative ? (int64_t)(0 - (uint64_t)c) : (int64_t)c;
    return NULL;
}

/* Drops the fraction, as `int(2.7)` does. */
static inline const char *sl_dec_to_int(int64_t *out, SlDecimal d) {
    if (SL_UNLIKELY(sl_dec_is_heap(d))) return sl_dec_to_int_big(out, d);
    int scale = sl_dec_scale(d);
    SlU128 c = sl_dec_coef(d), r;
    if (scale > 38) c = 0;
    else if (scale > 0) c = sl_dec_divmod(c, sl_dec_ten(scale), &r);
    return sl_dec_int_of(out, sl_dec_negative(d), c);
}

/* 00 to 99, for writing two digits at a time. */
static const char sl_dec_pairs[200] __attribute__((unused)) = "0001020304050607080910111213141516171819202122232425262728293031323334353637383940414243444546474849"
                                                              "5051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899";

/* The digits of `c`, most significant first, into `out`, which has room for 40. Returns how many. */
static inline int sl_dec_digits(char *out, SlU128 c) {
    char tmp[40];
    int n = 0;
    do {
        uint64_t part = (uint64_t)(c % 10000000000000000000ULL);
        c /= 10000000000000000000ULL;
        for (int i = 0; i < 19 && (part != 0 || c != 0); i++) {
            tmp[n++] = (char)('0' + part % 10);
            part /= 10;
        }
    } while (c != 0);
    if (n == 0) tmp[n++] = '0';
    for (int i = 0; i < n; i++) out[i] = tmp[n - 1 - i];
    return n;
}

/* The nearest `float`: the digits as text, read by `strtod`, which rounds correctly. */
static inline double sl_dec_to_double(SlDecimal d) {
    if (SL_UNLIKELY(sl_dec_is_heap(d))) return sl_dec_to_double_big(d);
    char text[64];
    int n = 0;
    if (sl_dec_negative(d)) text[n++] = '-';
    n += sl_dec_digits(text + n, sl_dec_coef(d));
    snprintf(text + n, sizeof text - (size_t)n, "e-%d", sl_dec_scale(d));
    return strtod(text, NULL);
}

/* The `n` digits of a coefficient, most significant first, written with `scale` of them after the point. */
static inline void sl_b_dec_digits(SlBuilder *b, bool negative, int64_t scale, const char *digits, int64_t n) {
    static const char zeros[] = "0000000000000000000000000000000000000000000000000000000000000000";
    if (negative) sl_b_bytes(b, "-", 1);
    if (n <= scale) {
        sl_b_bytes(b, "0.", 2);
        for (int64_t left = scale - n; left > 0; left -= 64) sl_b_bytes(b, zeros, left < 64 ? left : 64);
        sl_b_bytes(b, digits, n);
        return;
    }
    sl_b_bytes(b, digits, n - scale);
    if (scale == 0) return;
    sl_b_bytes(b, ".", 1);
    sl_b_bytes(b, digits + n - scale, scale);
}

/* As `toString` writes it: the scale kept, and never an exponent. */
static inline void sl_b_dec(SlBuilder *b, SlDecimal d) {
    if (SL_UNLIKELY(sl_dec_is_heap(d))) {
        sl_b_dec_big(b, d);
        return;
    }
    SlU128 c = sl_dec_coef(d);
    int scale = sl_dec_scale(d);
    if (SL_UNLIKELY((uint64_t)(c >> 64) != 0 || scale > 40)) {
        char digits[40];
        int n = sl_dec_digits(digits, c);
        sl_b_dec_digits(b, sl_dec_negative(d), scale, digits, n);
        return;
    }
    /* From the last digit back, two at a time: the places, which the coefficient's zeros fill out, the point, and the rest, or 0. Then one write
     * to the builder, as each is a call. */
    char text[64];
    char *p = text + sizeof text;
    uint64_t x = (uint64_t)c;
    int k = scale;
    for (; k >= 2; k -= 2, x /= 100) memcpy(p -= 2, sl_dec_pairs + x % 100 * 2, 2);
    if (k > 0) {
        *--p = (char)('0' + x % 10);
        x /= 10;
    }
    if (scale > 0) *--p = '.';
    for (; x >= 100; x /= 100) memcpy(p -= 2, sl_dec_pairs + x % 100 * 2, 2);
    if (x >= 10) memcpy(p -= 2, sl_dec_pairs + x * 2, 2);
    else *--p = (char)('0' + x);
    if (sl_dec_negative(d)) *--p = '-';
    sl_b_bytes(b, p, text + sizeof text - p);
}

/* Whether the magnitude truncated to `q` goes up by one, given how what was cut compares with half a unit (-1, 0 or 1), whether anything was cut
 * at all, and whether `q` is odd. Each mode is Temporal's, by the value's sign. */
static inline bool sl_dec_rounds_up(int64_t mode, bool negative, bool odd, int half, bool cut) {
    if (!cut) return false;
    switch (mode) {
    case SL_ROUND_FLOOR: return negative;
    case SL_ROUND_CEIL: return !negative;
    case SL_ROUND_TRUNC: return false;
    case SL_ROUND_EXPAND: return true;
    default: break;
    }
    if (half != 0) return half > 0;
    switch (mode) {
    case SL_ROUND_HALF_CEIL: return !negative;
    case SL_ROUND_HALF_FLOOR: return negative;
    case SL_ROUND_HALF_TRUNC: return false;
    case SL_ROUND_HALF_EVEN: return odd;
    default: return true;
    }
}

/* To exactly `scale` places: zeros are added, or digits rounded off by `mode`. */
static inline const char *sl_dec_round(SlDecimal *out, SlDecimal d, int64_t scale, int64_t mode) {
    if (scale < 0) return SL_DEC_NEGATIVE_SCALE;
    if (scale > SL_DEC_LIMIT_SCALE) return SL_DEC_TOO_FINE;
    if (SL_UNLIKELY(sl_dec_is_heap(d))) return sl_dec_round_big(out, d, scale, mode);
    int from = sl_dec_scale(d);
    SlU128 c = sl_dec_coef(d);
    bool negative = sl_dec_negative(d);
    if (scale >= from) {
        if (!sl_dec_scale_up(&c, scale - from)) return sl_dec_round_big(out, d, scale, mode);
        return sl_dec_pack(out, negative, (int)scale, c);
    }
    int cut = from - (int)scale;
    SlU128 q = 0, r = c;
    int half = -1; /* a coefficient under 10^34 is less than half of 10^39 */
    if (cut <= 38) {
        SlU128 unit = sl_dec_ten(cut);
        q = sl_dec_divmod(c, unit, &r);
        half = r > unit - r ? 1 : r == unit - r ? 0 : -1;
    }
    if (sl_dec_rounds_up(mode, negative, q & 1, half, r != 0)) q++;
    return sl_dec_pack(out, negative, (int)scale, q);
}

/* `d` times 10^n, exactly: `movePoint(2)` of 12.50 is 1250. */
static inline const char *sl_dec_move_point(SlDecimal *out, SlDecimal d, int64_t n) {
    /* Far either way goes to the cold path, so nothing here can overflow. */
    if (SL_UNLIKELY(sl_dec_is_heap(d) || n < -SL_DEC_LIMIT_SCALE || n > SL_DEC_LIMIT_WHOLE)) return sl_dec_move_point_big(out, d, n);
    int64_t scale = (int64_t)sl_dec_scale(d) - n;
    SlU128 c = sl_dec_coef(d);
    if (scale < 0) {
        if (!sl_dec_scale_up(&c, -scale)) return sl_dec_move_point_big(out, d, n);
        scale = 0;
    }
    if (scale > SL_DEC_LIMIT_SCALE) return SL_DEC_TOO_FINE;
    return sl_dec_pack(out, sl_dec_negative(d), (int)scale, c);
}

/* `a / b` to `scale` places, rounded once by `mode`. */
static inline const char *sl_dec_divide(SlDecimal *out, SlDecimal a, SlDecimal b, int64_t scale, int64_t mode) {
    if (sl_dec_is_zero(b)) return SL_DEC_BY_ZERO;
    if (scale < 0) return SL_DEC_NEGATIVE_SCALE;
    if (scale > SL_DEC_LIMIT_SCALE) return SL_DEC_TOO_FINE;
    if (SL_UNLIKELY(sl_dec_is_heap(a) || sl_dec_is_heap(b))) return sl_dec_divide_big(out, a, b, scale, mode);
    bool negative = sl_dec_negative(a) != sl_dec_negative(b);
    SlU128 n = sl_dec_coef(a), d = sl_dec_coef(b);
    /* The quotient at `scale` places is a * 10^scale / b, with both coefficients' own scales taken out. */
    int64_t k = scale + sl_dec_scale(b) - sl_dec_scale(a);
    if (k < 0 || !sl_dec_scale_up(&n, k)) return sl_dec_divide_big(out, a, b, scale, mode);
    SlU128 r, q = sl_dec_divmod(n, d, &r);
    int half = r > d - r ? 1 : r == d - r ? 0 : -1;
    if (sl_dec_rounds_up(mode, negative, q & 1, half, r != 0)) q++;
    return sl_dec_pack(out, negative, (int)scale, q);
}

/*
 * The cold half: what lines up two scales, and everything past 34 digits. Coefficients there are magnitudes: arrays of base-10^9 limbs, least
 * significant first, with a length that leaves out zeros at the top. Working space comes from malloc and is freed before returning, so a panic,
 * which the caller makes of what's returned, leaves nothing behind.
 */

static const uint32_t sl_dec_pow10[10] __attribute__((unused)) ={1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, 1000000000};

/* Working space for a magnitude that's on the stack up to `SL_DEC_ROOM` limbs, which is 432 digits. `d` can point into it, so it isn't copied. */
#define SL_DEC_ROOM 48
typedef struct {
    uint32_t *d;
    uint32_t small[SL_DEC_ROOM];
} SlDecRoom;

static uint32_t *sl_mag_alloc(int64_t n) __attribute__((unused));
static uint32_t *sl_mag_alloc(int64_t n) {
    uint32_t *p = malloc((size_t)(n > 0 ? n : 1) * sizeof(uint32_t));
    if (!p) abort();
    return p;
}

static inline int32_t sl_mag_trim(const uint32_t *d, int32_t n) {
    while (n > 0 && d[n - 1] == 0) n--;
    return n;
}

/* 128-bit division is a call, so it's only used to get under 64 bits, and takes two limbs at a time. */
static inline int32_t sl_mag_of_u128(uint32_t *out, SlU128 c) {
    int32_t n = 0;
    while (c >> 64 != 0) {
        SlU128 q = c / ((uint64_t)SL_DEC_BASE * SL_DEC_BASE);
        uint64_t two = (uint64_t)(c - q * ((uint64_t)SL_DEC_BASE * SL_DEC_BASE));
        out[n++] = (uint32_t)(two % SL_DEC_BASE);
        out[n++] = (uint32_t)(two / SL_DEC_BASE);
        c = q;
    }
    for (uint64_t small = (uint64_t)c; small != 0; small /= SL_DEC_BASE) out[n++] = (uint32_t)(small % SL_DEC_BASE);
    return n;
}

/* For a magnitude of at most 34 digits. */
static inline SlU128 sl_mag_to_u128(const uint32_t *d, int32_t n) {
    SlU128 c = 0;
    for (int32_t i = n - 1; i >= 0; i--) c = c * SL_DEC_BASE + d[i];
    return c;
}

static inline int64_t sl_mag_digits(const uint32_t *d, int32_t n) {
    if (n == 0) return 0;
    int k = 1;
    while (k < 9 && d[n - 1] >= sl_dec_pow10[k]) k++;
    return (int64_t)(n - 1) * 9 + k;
}

static inline int sl_mag_cmp(const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) {
    if (an != bn) return an < bn ? -1 : 1;
    for (int32_t i = an - 1; i >= 0; i--) {
        if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
    }
    return 0;
}

/* r = a + b, where r has room for one more limb than the longer has. */
static int32_t sl_mag_add(uint32_t *r, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) __attribute__((unused));
static int32_t sl_mag_add(uint32_t *r, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) {
    if (an < bn) {
        const uint32_t *t = a;
        a = b;
        b = t;
        int32_t tn = an;
        an = bn;
        bn = tn;
    }
    uint32_t carry = 0;
    for (int32_t i = 0; i < an; i++) {
        uint32_t s = a[i] + (i < bn ? b[i] : 0) + carry;
        carry = s >= SL_DEC_BASE;
        r[i] = carry ? s - SL_DEC_BASE : s;
    }
    r[an] = carry;
    return sl_mag_trim(r, an + 1);
}

/* r = a - b, where a >= b. */
static int32_t sl_mag_sub(uint32_t *r, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) __attribute__((unused));
static int32_t sl_mag_sub(uint32_t *r, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) {
    int64_t borrow = 0;
    for (int32_t i = 0; i < an; i++) {
        int64_t t = (int64_t)a[i] - (i < bn ? b[i] : 0) - borrow;
        borrow = t < 0;
        r[i] = (uint32_t)(borrow ? t + SL_DEC_BASE : t);
    }
    return sl_mag_trim(r, an);
}

/* q = q + 1, where q has room for one more limb. */
static int32_t sl_mag_inc(uint32_t *q, int32_t n) __attribute__((unused));
static int32_t sl_mag_inc(uint32_t *q, int32_t n) {
    for (int32_t i = 0; i < n; i++) {
        if (++q[i] < SL_DEC_BASE) return n;
        q[i] = 0;
    }
    q[n] = 1;
    return n + 1;
}

/* r = a * 10^k, where r has room for an + k / 9 + 1 limbs. */
static int32_t sl_mag_scaled(uint32_t *r, const uint32_t *a, int32_t an, int64_t k) __attribute__((unused));
static int32_t sl_mag_scaled(uint32_t *r, const uint32_t *a, int32_t an, int64_t k) {
    if (an == 0) return 0;
    int64_t whole = k / 9;
    uint64_t m = sl_dec_pow10[k % 9], carry = 0;
    memset(r, 0, (size_t)whole * sizeof(uint32_t));
    for (int32_t i = 0; i < an; i++) {
        uint64_t p = (uint64_t)a[i] * m + carry;
        r[whole + i] = (uint32_t)(p % SL_DEC_BASE);
        carry = p / SL_DEC_BASE;
    }
    r[whole + an] = (uint32_t)carry;
    return sl_mag_trim(r, (int32_t)(whole + an + 1));
}

static inline uint32_t *sl_room(SlDecRoom *room, int64_t n) {
    room->d = n <= SL_DEC_ROOM ? room->small : sl_mag_alloc(n);
    return room->d;
}

static inline void sl_room_free(SlDecRoom *room) {
    if (room->d != room->small) free(room->d);
}

/* `a` lined up to `k` more places in `room`, or `a` itself if there are none to add. */
static inline const uint32_t *sl_mag_lined_up(SlDecRoom *room, const uint32_t *a, int32_t an, int64_t k, int32_t *n) {
    room->d = room->small;
    *n = an;
    if (k == 0) return a;
    uint32_t *r = sl_room(room, an + k / 9 + 2);
    *n = sl_mag_scaled(r, a, an, k);
    return r;
}

/* `a` times 10^k, in a new array that the caller frees. */
static uint32_t *sl_mag_scaled_new(const uint32_t *a, int32_t an, int64_t k, int32_t *n) __attribute__((unused));
static uint32_t *sl_mag_scaled_new(const uint32_t *a, int32_t an, int64_t k, int32_t *n) {
    uint32_t *r = sl_mag_alloc(an + k / 9 + 2);
    *n = sl_mag_scaled(r, a, an, k);
    return r;
}

/* r += x, from r's start, where r has room for `room` limbs and the sum fits them. */
static void sl_mag_add_into(uint32_t *r, int32_t room, const uint32_t *x, int32_t xn) __attribute__((unused));
static void sl_mag_add_into(uint32_t *r, int32_t room, const uint32_t *x, int32_t xn) {
    uint32_t carry = 0;
    int32_t i = 0;
    for (; i < xn; i++) {
        uint32_t s = r[i] + x[i] + carry;
        carry = s >= SL_DEC_BASE;
        r[i] = carry ? s - SL_DEC_BASE : s;
    }
    for (; carry && i < room; i++) {
        carry = ++r[i] == SL_DEC_BASE;
        if (carry) r[i] = 0;
    }
}

/* Past this many limbs on the shorter side, which is 360 digits, a product is split in Karatsuba's way. Below it, schoolbook's fewer steps win. */
#define SL_DEC_KARATSUBA 40

/* r = a * b, all an + bn limbs of it, where r isn't either. Schoolbook for short ones: each step stays under 2^64, as a limb's product is
 * under 10^18. Past `SL_DEC_KARATSUBA`, three products of halves in place of four, so 73727 digits squared takes about a tenth as long. */
static void sl_mag_product(uint32_t *r, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) __attribute__((unused));
static void sl_mag_product(uint32_t *r, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) {
    if (an < bn) {
        const uint32_t *t = a;
        a = b;
        b = t;
        int32_t tn = an;
        an = bn;
        bn = tn;
    }
    if (bn == 1) {
        /* By one limb, as by a quantity: one pass, with nothing to clear first. */
        uint64_t by = b[0], carry = 0;
        for (int32_t i = 0; i < an; i++) {
            uint64_t t = by * a[i] + carry;
            carry = t / SL_DEC_BASE;
            r[i] = (uint32_t)(t - carry * SL_DEC_BASE);
        }
        r[an] = (uint32_t)carry;
        return;
    }
    if (bn < SL_DEC_KARATSUBA) {
        memset(r, 0, (size_t)(an + bn) * sizeof(uint32_t));
        for (int32_t j = 0; j < bn; j++) {
            uint64_t bj = b[j], carry = 0;
            if (bj == 0) continue;
            uint32_t *row = r + j;
            for (int32_t i = 0; i < an; i++) {
                uint64_t t = row[i] + bj * a[i] + carry;
                carry = t / SL_DEC_BASE;
                row[i] = (uint32_t)(t - carry * SL_DEC_BASE);
            }
            row[an] = (uint32_t)carry;
        }
        return;
    }
    if (an >= 2 * bn) {
        /* Much longer on one side: `a` a piece as long as `b` at a time. */
        memset(r, 0, (size_t)(an + bn) * sizeof(uint32_t));
        uint32_t *piece = sl_mag_alloc(2 * (int64_t)bn);
        for (int32_t at = 0; at < an; at += bn) {
            int32_t n = an - at < bn ? an - at : bn;
            sl_mag_product(piece, a + at, n, b, bn);
            sl_mag_add_into(r + at, an + bn - at, piece, n + bn);
        }
        free(piece);
        return;
    }
    /* a = a1 * B^m + a0 and b = b1 * B^m + b0, where b1 has at least one limb, as bn > an / 2. Then a * b is z2 * B^2m + z1 * B^m + z0, with
     * z0 = a0 * b0, z2 = a1 * b1, and z1 = (a0 + a1)(b0 + b1) - z0 - z2. */
    int32_t m = an / 2, a1n = an - m, b1n = bn - m;
    sl_mag_product(r, a, m, b, m);
    sl_mag_product(r + 2 * m, a + m, a1n, b + m, b1n);
    uint32_t *sa = sl_mag_alloc(a1n + 1), *sb = sl_mag_alloc((b1n > m ? b1n : m) + 1);
    int32_t san = sl_mag_add(sa, a, m, a + m, a1n), sbn = sl_mag_add(sb, b, m, b + m, b1n);
    uint32_t *z1 = sl_mag_alloc((int64_t)san + sbn);
    int32_t z1n = 0;
    if (san > 0 && sbn > 0) {
        sl_mag_product(z1, sa, san, sb, sbn);
        z1n = sl_mag_trim(z1, san + sbn);
        z1n = sl_mag_sub(z1, z1, z1n, r, sl_mag_trim(r, 2 * m));
        z1n = sl_mag_sub(z1, z1, z1n, r + 2 * m, sl_mag_trim(r + 2 * m, a1n + b1n));
    }
    sl_mag_add_into(r + m, an + bn - m, z1, z1n);
    free(sa);
    free(sb);
    free(z1);
}

/* q = a / b and r = a % b, by Knuth's algorithm D in base 10^9. `b` isn't zero. `q` has room for an - bn + 1 limbs and `r` for an or bn,
 * whichever is more. */
static void sl_mag_divmod(uint32_t *q, int32_t *qn, uint32_t *r, int32_t *rn, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) __attribute__((unused));
static void sl_mag_divmod(uint32_t *q, int32_t *qn, uint32_t *r, int32_t *rn, const uint32_t *a, int32_t an, const uint32_t *b, int32_t bn) {
    if (sl_mag_cmp(a, an, b, bn) < 0) {
        *qn = 0;
        if (an > 0) memcpy(r, a, (size_t)an * sizeof(uint32_t));
        *rn = an;
        return;
    }
    if (bn == 1) {
        uint64_t rest = 0, by = b[0];
        for (int32_t i = an - 1; i >= 0; i--) {
            uint64_t cur = rest * SL_DEC_BASE + a[i];
            q[i] = (uint32_t)(cur / by);
            rest = cur % by;
        }
        *qn = sl_mag_trim(q, an);
        r[0] = (uint32_t)rest;
        *rn = rest != 0;
        return;
    }
    /* Both times f, so the divisor's top limb is at least half the base, which keeps each guess at most two too big. */
    uint64_t f = SL_DEC_BASE / ((uint64_t)b[bn - 1] + 1);
    uint32_t *u = sl_mag_alloc(an + 1), *v = sl_mag_alloc(bn);
    uint64_t carry = 0;
    for (int32_t i = 0; i < an; i++) {
        uint64_t p = a[i] * f + carry;
        u[i] = (uint32_t)(p % SL_DEC_BASE);
        carry = p / SL_DEC_BASE;
    }
    u[an] = (uint32_t)carry;
    carry = 0;
    for (int32_t i = 0; i < bn; i++) {
        uint64_t p = b[i] * f + carry;
        v[i] = (uint32_t)(p % SL_DEC_BASE);
        carry = p / SL_DEC_BASE;
    }
    uint64_t top = v[bn - 1], next = v[bn - 2];
    for (int32_t j = an - bn; j >= 0; j--) {
        uint64_t num = (uint64_t)u[j + bn] * SL_DEC_BASE + u[j + bn - 1];
        uint64_t guess = num / top, rest = num % top;
        while (guess >= SL_DEC_BASE || guess * next > rest * SL_DEC_BASE + u[j + bn - 2]) {
            guess--;
            rest += top;
            if (rest >= SL_DEC_BASE) break;
        }
        /* u[j..j+bn] -= guess * v */
        int64_t borrow = 0;
        carry = 0;
        for (int32_t i = 0; i < bn; i++) {
            uint64_t p = guess * v[i] + carry;
            carry = p / SL_DEC_BASE;
            int64_t t = (int64_t)u[i + j] - (int64_t)(p - carry * SL_DEC_BASE) - borrow;
            borrow = t < 0;
            u[i + j] = (uint32_t)(borrow ? t + SL_DEC_BASE : t);
        }
        int64_t last = (int64_t)u[j + bn] - (int64_t)carry - borrow;
        if (last < 0) {
            /* One too many: add `v` back. */
            guess--;
            uint32_t c = 0;
            for (int32_t i = 0; i < bn; i++) {
                uint32_t s = u[i + j] + v[i] + c;
                c = s >= SL_DEC_BASE;
                u[i + j] = c ? s - SL_DEC_BASE : s;
            }
            last += c;
        }
        u[j + bn] = (uint32_t)last;
        q[j] = (uint32_t)guess;
    }
    *qn = sl_mag_trim(q, an - bn + 1);
    /* The remainder is what's left of u, divided by f again, which is exact. */
    uint64_t rest = 0;
    for (int32_t i = bn - 1; i >= 0; i--) {
        uint64_t cur = rest * SL_DEC_BASE + u[i];
        r[i] = (uint32_t)(cur / f);
        rest = cur % f;
    }
    *rn = sl_mag_trim(r, bn);
    free(u);
    free(v);
}

/* q = a / 10^k, with how the k digits cut off compare with half of 10^k (-1, 0 or 1), and whether any of them wasn't 0. `q` has room for an limbs
 * and isn't `a`. */
static int32_t sl_mag_cut(uint32_t *q, const uint32_t *a, int32_t an, int64_t k, int *half, bool *cut) __attribute__((unused));
static int32_t sl_mag_cut(uint32_t *q, const uint32_t *a, int32_t an, int64_t k, int *half, bool *cut) {
    *half = -1;
    *cut = false;
    if (k == 0) {
        if (an > 0) memcpy(q, a, (size_t)an * sizeof(uint32_t));
        return an;
    }
    /* The first digit cut off, and whether any after it isn't 0. */
    int64_t at = (k - 1) / 9;
    int place = (int)((k - 1) % 9);
    uint32_t first = at < an ? a[at] / sl_dec_pow10[place] % 10 : 0;
    bool rest = at < an && a[at] % sl_dec_pow10[place] != 0;
    for (int64_t i = 0; !rest && i < at && i < an; i++) rest = a[i] != 0;
    *half = first > 5 ? 1 : first < 5 ? -1 : rest ? 1 : 0;
    *cut = first != 0 || rest;
    int64_t whole = k / 9;
    if (whole >= an) return 0;
    uint64_t m = sl_dec_pow10[k % 9], left = 0;
    int32_t n = (int32_t)(an - whole);
    for (int32_t i = n - 1; i >= 0; i--) {
        uint64_t cur = left * SL_DEC_BASE + a[whole + i];
        q[i] = (uint32_t)(cur / m);
        left = cur % m;
    }
    return sl_mag_trim(q, n);
}

/* How many of the lowest digits are 0, of a magnitude that isn't. */
static int64_t sl_mag_trailing_zeros(const uint32_t *d, int32_t n) __attribute__((unused));
static int64_t sl_mag_trailing_zeros(const uint32_t *d, int32_t n) {
    int64_t zeros = 0;
    int32_t i = 0;
    while (i < n && d[i] == 0) {
        zeros += 9;
        i++;
    }
    if (i == n) return zeros;
    for (uint32_t x = d[i]; x % 10 == 0; x /= 10) zeros++;
    return zeros;
}

/* The digits of a magnitude as text, most significant first, into `out`, which has room for n * 9. Returns how many: "0" for zero. */
static int64_t sl_mag_text(char *out, const uint32_t *d, int32_t n) __attribute__((unused));
static int64_t sl_mag_text(char *out, const uint32_t *d, int32_t n) {
    if (n == 0) {
        out[0] = '0';
        return 1;
    }
    int64_t at = 0;
    char top[10];
    int len = 0;
    for (uint32_t x = d[n - 1]; x != 0; x /= 10) top[len++] = (char)('0' + x % 10);
    while (len > 0) out[at++] = top[--len];
    for (int32_t i = n - 2; i >= 0; i--) {
        uint32_t x = d[i];
        for (int j = 8; j >= 0; j--) {
            out[at + j] = (char)('0' + x % 10);
            x /= 10;
        }
        at += 9;
    }
    return at;
}

/* A value's sign, scale and magnitude, whichever form it's in. `own` holds an inline value's limbs, so a view isn't copied. */
typedef struct {
    const uint32_t *d;
    int32_t n;
    int32_t scale;
    bool negative;
    uint32_t own[5];
} SlDecView;

static void sl_dec_view(SlDecView *v, SlDecimal x) __attribute__((unused));
static void sl_dec_view(SlDecView *v, SlDecimal x) {
    v->negative = sl_dec_negative(x);
    if (sl_dec_is_heap(x)) {
        SlDecHeap *h = sl_dec_heap(x);
        v->d = h->limb;
        v->n = h->len;
        v->scale = h->scale;
        return;
    }
    v->n = sl_mag_of_u128(v->own, sl_dec_coef(x));
    v->d = v->own;
    v->scale = sl_dec_scale(x);
}

/* The one place a value is made from a magnitude: inline if it fits, on the heap if not, or why it can't be. */
static const char *sl_dec_make(SlDecimal *out, bool negative, int64_t scale, const uint32_t *d, int32_t n) __attribute__((unused));
static const char *sl_dec_make(SlDecimal *out, bool negative, int64_t scale, const uint32_t *d, int32_t n) {
    n = sl_mag_trim(d, n);
    if (scale > SL_DEC_LIMIT_SCALE) return SL_DEC_TOO_FINE;
    int64_t digits = sl_mag_digits(d, n);
    if (digits - scale > SL_DEC_LIMIT_WHOLE) return SL_DEC_TOO_LONG;
    if (digits <= 34 && scale <= SL_DEC_MAX_SCALE) {
        *out = sl_dec_raw(negative, (int)scale, sl_mag_to_u128(d, n));
        return NULL;
    }
    SlDecHeap *h = sl_alloc_more(sizeof(SlDecHeap), (size_t)n * sizeof(uint32_t), NULL);
    h->scale = (int32_t)scale;
    h->len = n;
    if (n > 0) memcpy(h->limb, d, (size_t)n * sizeof(uint32_t));
    *out = (SlDecimal){(uint64_t)(uintptr_t)h, SL_DEC_SCALE_BITS | (negative && n > 0 ? SL_DEC_SIGN : 0)};
    return NULL;
}

/* A heap form with room for `n` limbs, for an operation to work its magnitude out in, which `sl_dec_finish` then makes the value: so it isn't
 * worked out in working space and copied. */
static SlDecHeap *sl_dec_heap_room(int64_t n) __attribute__((unused));
static SlDecHeap *sl_dec_heap_room(int64_t n) {
    return sl_alloc_more(sizeof(SlDecHeap), (size_t)(n > 0 ? n : 1) * sizeof(uint32_t), NULL);
}

/* As `sl_dec_make` of `h`'s first `n` limbs, keeping `h` as the value when it's on the heap, and freeing it when it isn't. */
static const char *sl_dec_finish(SlDecimal *out, SlDecHeap *h, bool negative, int64_t scale, int32_t n) __attribute__((unused));
static const char *sl_dec_finish(SlDecimal *out, SlDecHeap *h, bool negative, int64_t scale, int32_t n) {
    n = sl_mag_trim(h->limb, n);
    /* Five limbs are 37 digits or more, so the digits need counting only near the limits. */
    bool heap = n >= 5 && (int64_t)n * 9 - scale <= SL_DEC_LIMIT_WHOLE && scale <= SL_DEC_LIMIT_SCALE;
    int64_t digits = heap ? 0 : sl_mag_digits(h->limb, n);
    if (!heap && (scale > SL_DEC_LIMIT_SCALE || digits - scale > SL_DEC_LIMIT_WHOLE || (digits <= 34 && scale <= SL_DEC_MAX_SCALE))) {
        const char *why = sl_dec_make(out, negative, scale, h->limb, n);
        sl_release(h);
        return why;
    }
    h->scale = (int32_t)scale;
    h->len = n;
    *out = (SlDecimal){(uint64_t)(uintptr_t)h, SL_DEC_SCALE_BITS | (negative && n > 0 ? SL_DEC_SIGN : 0)};
    return NULL;
}

static const char *sl_dec_pack_wide(SlDecimal *out, bool negative, int64_t scale, SlU128 c) {
    uint32_t d[5];
    return sl_dec_make(out, negative, scale, d, sl_mag_of_u128(d, c));
}

static const char *sl_dec_add_big(SlDecimal *out, SlDecimal a, SlDecimal b) SL_DEC_COLD;
static const char *sl_dec_add_big(SlDecimal *out, SlDecimal a, SlDecimal b) {
    SlDecView va, vb;
    sl_dec_view(&va, a);
    sl_dec_view(&vb, b);
    if (va.scale == vb.scale) {
        /* Lined up already, as values of one column are: into the new value's own limbs. */
        SlDecHeap *h = sl_dec_heap_room((va.n > vb.n ? va.n : vb.n) + 1);
        bool negative = va.negative;
        int32_t n;
        if (va.negative == vb.negative) {
            n = sl_mag_add(h->limb, va.d, va.n, vb.d, vb.n);
        } else if (sl_mag_cmp(va.d, va.n, vb.d, vb.n) >= 0) {
            n = sl_mag_sub(h->limb, va.d, va.n, vb.d, vb.n);
        } else {
            n = sl_mag_sub(h->limb, vb.d, vb.n, va.d, va.n);
            negative = vb.negative;
        }
        return sl_dec_finish(out, h, negative, va.scale, n);
    }
    int32_t scale = va.scale > vb.scale ? va.scale : vb.scale, xn, yn, rn;
    SlDecRoom rx, ry, rr;
    const uint32_t *x = sl_mag_lined_up(&rx, va.d, va.n, scale - va.scale, &xn), *y = sl_mag_lined_up(&ry, vb.d, vb.n, scale - vb.scale, &yn);
    uint32_t *r = sl_room(&rr, (xn > yn ? xn : yn) + 1);
    bool negative = va.negative;
    if (va.negative == vb.negative) {
        rn = sl_mag_add(r, x, xn, y, yn);
    } else if (sl_mag_cmp(x, xn, y, yn) >= 0) {
        rn = sl_mag_sub(r, x, xn, y, yn);
    } else {
        rn = sl_mag_sub(r, y, yn, x, xn);
        negative = vb.negative;
    }
    const char *why = sl_dec_make(out, negative, scale, r, rn);
    sl_room_free(&rx);
    sl_room_free(&ry);
    sl_room_free(&rr);
    return why;
}

/* Lets go of what an operation owns, once it's done with it. */
static void sl_dec_let_go(SlDecimal a, SlDecimal b, int own) __attribute__((unused));
static void sl_dec_let_go(SlDecimal a, SlDecimal b, int own) {
    if (own & 1) sl_dec_release(a);
    if (own & 2) sl_dec_release(b);
}

static const char *sl_dec_add_unaligned(SlDecimal *out, SlDecimal a, SlDecimal b, int own) {
    if (sl_dec_is_heap(a) || sl_dec_is_heap(b)) {
        const char *why = sl_dec_add_big(out, a, b);
        sl_dec_let_go(a, b, own);
        return why;
    }
    int sa = sl_dec_scale(a), sb = sl_dec_scale(b);
    SlU128 ca = sl_dec_coef(a), cb = sl_dec_coef(b);
    int scale = sa > sb ? sa : sb;
    /* Lined up past 34 digits, the sum may be too: that's for the heap form. */
    if (!sl_dec_scale_up(&ca, scale - sa) || !sl_dec_scale_up(&cb, scale - sb)) return sl_dec_add_big(out, a, b);
    bool na = sl_dec_negative(a), nb = sl_dec_negative(b);
    if (na == nb && (ca >= SL_DEC_LIMIT || cb >= SL_DEC_LIMIT)) return sl_dec_add_big(out, a, b);
    if (na == nb) return sl_dec_pack(out, na, scale, ca + cb);
    if (ca >= cb) return sl_dec_pack(out, na, scale, ca - cb);
    return sl_dec_pack(out, nb, scale, cb - ca);
}

static int sl_dec_cmp_big(SlDecimal a, SlDecimal b) SL_DEC_COLD;
static int sl_dec_cmp_big(SlDecimal a, SlDecimal b) {
    SlDecView va, vb;
    sl_dec_view(&va, a);
    sl_dec_view(&vb, b);
    if (va.n == 0 && vb.n == 0) return 0;
    /* A zero is never negative. */
    if (va.negative != vb.negative) return va.negative ? -1 : 1;
    int m;
    if (va.n == 0) {
        m = -1;
    } else if (vb.n == 0) {
        m = 1;
    } else {
        int64_t wa = sl_mag_digits(va.d, va.n) - va.scale, wb = sl_mag_digits(vb.d, vb.n) - vb.scale;
        if (wa != wb) {
            m = wa < wb ? -1 : 1;
        } else {
            int32_t scale = va.scale > vb.scale ? va.scale : vb.scale, xn, yn;
            SlDecRoom rx, ry;
            const uint32_t *x = sl_mag_lined_up(&rx, va.d, va.n, scale - va.scale, &xn), *y = sl_mag_lined_up(&ry, vb.d, vb.n, scale - vb.scale, &yn);
            m = sl_mag_cmp(x, xn, y, yn);
            sl_room_free(&rx);
            sl_room_free(&ry);
        }
    }
    return va.negative ? -m : m;
}

static int sl_dec_cmp_unaligned(SlDecimal a, SlDecimal b) {
    if (sl_dec_is_heap(a) || sl_dec_is_heap(b)) return sl_dec_cmp_big(a, b);
    bool na = sl_dec_negative(a), nb = sl_dec_negative(b);
    if (na != nb) return na ? -1 : 1;
    int sa = sl_dec_scale(a), sb = sl_dec_scale(b);
    SlU128 ca = sl_dec_coef(a), cb = sl_dec_coef(b);
    int scale = sa > sb ? sa : sb, m;
    /* A coefficient that doesn't fit once lined up is the bigger, as the other is under 10^34. */
    bool fits_a = sl_dec_scale_up(&ca, scale - sa), fits_b = sl_dec_scale_up(&cb, scale - sb);
    if (!fits_a) m = 1;
    else if (!fits_b) m = -1;
    else m = ca < cb ? -1 : ca > cb;
    return na ? -m : m;
}

static const char *sl_dec_rem_big(SlDecimal *out, SlDecimal a, SlDecimal b) SL_DEC_COLD;
static const char *sl_dec_rem_big(SlDecimal *out, SlDecimal a, SlDecimal b) {
    SlDecView va, vb;
    sl_dec_view(&va, a);
    sl_dec_view(&vb, b);
    int32_t scale = va.scale > vb.scale ? va.scale : vb.scale, xn, yn, qn, rn;
    uint32_t *x = sl_mag_scaled_new(va.d, va.n, scale - va.scale, &xn), *y = sl_mag_scaled_new(vb.d, vb.n, scale - vb.scale, &yn);
    uint32_t *q = sl_mag_alloc(xn - yn + 1), *r = sl_mag_alloc(xn > yn ? xn : yn);
    sl_mag_divmod(q, &qn, r, &rn, x, xn, y, yn);
    const char *why = sl_dec_make(out, va.negative, scale, r, rn);
    free(x);
    free(y);
    free(q);
    free(r);
    return why;
}

static const char *sl_dec_rem_unaligned(SlDecimal *out, SlDecimal a, SlDecimal b, int own) {
    if (sl_dec_is_zero(b)) {
        sl_dec_let_go(a, b, own);
        return SL_DEC_REM_ZERO;
    }
    if (sl_dec_is_heap(a) || sl_dec_is_heap(b)) {
        const char *why = sl_dec_rem_big(out, a, b);
        sl_dec_let_go(a, b, own);
        return why;
    }
    int sa = sl_dec_scale(a), sb = sl_dec_scale(b);
    SlU128 ca = sl_dec_coef(a), cb = sl_dec_coef(b), r;
    if (sa < sb) {
        /* (ca * 10^(sb - sa)) mod cb, a digit at a time, as each step stays under 10^35. */
        r = ca % cb;
        for (int i = sa; i < sb && r != 0; i++) r = r * 10 % cb;
        return sl_dec_pack(out, sl_dec_negative(a), sb, r);
    }
    /* cb * 10^(sa - sb) past 128 bits is bigger than `a`, which is then all that's left. */
    r = sl_dec_scale_up(&cb, sa - sb) ? ca % cb : ca;
    return sl_dec_pack(out, sl_dec_negative(a), sa, r);
}

static const char *sl_dec_mul_wide(SlDecimal *out, SlDecimal a, SlDecimal b) SL_DEC_COLD;
static const char *sl_dec_mul_big(SlDecimal *out, SlDecimal a, SlDecimal b, int own) {
    const char *why = sl_dec_mul_wide(out, a, b);
    sl_dec_let_go(a, b, own);
    return why;
}

static const char *sl_dec_mul_wide(SlDecimal *out, SlDecimal a, SlDecimal b) {
    SlDecView va, vb;
    sl_dec_view(&va, a);
    sl_dec_view(&vb, b);
    int64_t scale = (int64_t)va.scale + vb.scale;
    if (scale > SL_DEC_LIMIT_SCALE) return SL_DEC_TOO_FINE;
    if (va.n == 0 || vb.n == 0) return sl_dec_make(out, false, scale, va.own, 0);
    /* The product has at least this many digits, so a product that's too long is refused before it's worked out. They're counted only when the
     * limbs could be that many. */
    if (((int64_t)va.n + vb.n) * 9 - scale > SL_DEC_LIMIT_WHOLE && sl_mag_digits(va.d, va.n) + sl_mag_digits(vb.d, vb.n) - 1 - scale > SL_DEC_LIMIT_WHOLE) return SL_DEC_TOO_LONG;
    SlDecHeap *h = sl_dec_heap_room((int64_t)va.n + vb.n);
    sl_mag_product(h->limb, va.d, va.n, vb.d, vb.n);
    return sl_dec_finish(out, h, va.negative != vb.negative, scale, va.n + vb.n);
}

static SlDecimal sl_dec_normalized_big(SlDecimal d) {
    SlDecView v;
    sl_dec_view(&v, d);
    if (v.n == 0) return (SlDecimal){0, 0};
    int64_t zeros = sl_mag_trailing_zeros(v.d, v.n);
    if (zeros > v.scale) zeros = v.scale;
    if (zeros == 0) return sl_dec_kept(d);
    uint32_t *q = sl_mag_alloc(v.n);
    int half;
    bool cut;
    int32_t qn = sl_mag_cut(q, v.d, v.n, zeros, &half, &cut);
    SlDecimal out = {0, 0};
    sl_dec_make(&out, v.negative, v.scale - zeros, q, qn); /* fewer digits than it had: it can't fail */
    free(q);
    return out;
}

/* By the value without its trailing zeros: as the inline form's hash when that fits, which it then does inline too. `leaf` is `sl_hash_int`, or a map's. */
static uint64_t sl_dec_hash_big(SlDecimal d, uint64_t (*leaf)(uint64_t)) {
    SlDecimal n = sl_dec_normalized_big(d);
    if (!sl_dec_is_heap(n)) return sl_hash_combine(leaf(n.lo), leaf(n.hi));
    SlDecHeap *h = sl_dec_heap(n);
    uint64_t hash = leaf((uint64_t)h->scale | (n.hi & SL_DEC_SIGN));
    for (int32_t i = 0; i < h->len; i++) hash = sl_hash_combine(hash, leaf(h->limb[i]));
    sl_dec_release(n);
    return hash;
}

static const char *sl_dec_to_int_big(int64_t *out, SlDecimal d) {
    SlDecView v;
    sl_dec_view(&v, d);
    int64_t whole = sl_mag_digits(v.d, v.n) - v.scale;
    if (whole <= 0) {
        *out = 0;
        return NULL;
    }
    if (whole > 19) return SL_DEC_UNFIT;
    uint32_t *q = sl_mag_alloc(v.n);
    int half;
    bool cut;
    int32_t qn = sl_mag_cut(q, v.d, v.n, v.scale, &half, &cut);
    SlU128 c = sl_mag_to_u128(q, qn);
    free(q);
    return sl_dec_int_of(out, v.negative, c);
}

static double sl_dec_to_double_big(SlDecimal d) {
    SlDecView v;
    sl_dec_view(&v, d);
    char *text = malloc((size_t)v.n * 9 + 32);
    if (!text) abort();
    int64_t n = 0;
    if (v.negative) text[n++] = '-';
    n += sl_mag_text(text + n, v.d, v.n);
    snprintf(text + n, 24, "e-%d", (int)v.scale);
    double x = strtod(text, NULL);
    free(text);
    return x;
}

static void sl_b_dec_big(SlBuilder *b, SlDecimal d) {
    SlDecView v;
    sl_dec_view(&v, d);
    char *digits = malloc((size_t)v.n * 9 + 1);
    if (!digits) abort();
    int64_t n = sl_mag_text(digits, v.d, v.n);
    sl_b_dec_digits(b, v.negative, v.scale, digits, n);
    free(digits);
}

static const char *sl_dec_round_big(SlDecimal *out, SlDecimal d, int64_t scale, int64_t mode) {
    SlDecView v;
    sl_dec_view(&v, d);
    const char *why;
    if (scale >= v.scale) {
        int32_t xn;
        uint32_t *x = sl_mag_scaled_new(v.d, v.n, scale - v.scale, &xn);
        why = sl_dec_make(out, v.negative, scale, x, xn);
        free(x);
        return why;
    }
    uint32_t *q = sl_mag_alloc(v.n + 1);
    int half;
    bool cut;
    int32_t qn = sl_mag_cut(q, v.d, v.n, v.scale - scale, &half, &cut);
    if (sl_dec_rounds_up(mode, v.negative, qn > 0 && (q[0] & 1), half, cut)) qn = sl_mag_inc(q, qn);
    why = sl_dec_make(out, v.negative, scale, q, qn);
    free(q);
    return why;
}

static const char *sl_dec_move_point_big(SlDecimal *out, SlDecimal d, int64_t n) {
    if (n < -SL_DEC_LIMIT_SCALE) return SL_DEC_TOO_FINE;
    SlDecView v;
    sl_dec_view(&v, d);
    int64_t scale = v.scale - n; /* n is at least -16383, so this can't overflow */
    if (scale > SL_DEC_LIMIT_SCALE) return SL_DEC_TOO_FINE;
    if (v.n == 0) return sl_dec_make(out, false, scale < 0 ? 0 : scale, v.own, 0);
    if (scale >= 0) return sl_dec_make(out, v.negative, scale, v.d, v.n);
    /* Zeros after the digits, which can only be so many. */
    if (-scale > SL_DEC_LIMIT_WHOLE || sl_mag_digits(v.d, v.n) - scale > SL_DEC_LIMIT_WHOLE) return SL_DEC_TOO_LONG;
    int32_t xn;
    uint32_t *x = sl_mag_scaled_new(v.d, v.n, -scale, &xn);
    const char *why = sl_dec_make(out, v.negative, 0, x, xn);
    free(x);
    return why;
}

static const char *sl_dec_divide_big(SlDecimal *out, SlDecimal a, SlDecimal b, int64_t scale, int64_t mode) {
    SlDecView va, vb;
    sl_dec_view(&va, a);
    sl_dec_view(&vb, b);
    bool negative = va.negative != vb.negative;
    if (va.n == 0) return sl_dec_make(out, false, scale, va.own, 0);
    /* The quotient has at least this many digits before the point, so one that's too long is refused before it's worked out. */
    if ((sl_mag_digits(va.d, va.n) - va.scale) - (sl_mag_digits(vb.d, vb.n) - vb.scale) > SL_DEC_LIMIT_WHOLE) return SL_DEC_TOO_LONG;
    int64_t k = scale + vb.scale - va.scale;
    int32_t xn, yn, qn, rn, twice_n;
    uint32_t *x = sl_mag_scaled_new(va.d, va.n, k > 0 ? k : 0, &xn), *y = sl_mag_scaled_new(vb.d, vb.n, k < 0 ? -k : 0, &yn);
    uint32_t *q = sl_mag_alloc((xn > yn ? xn - yn : 0) + 2), *r = sl_mag_alloc(xn > yn ? xn : yn), *twice = sl_mag_alloc(yn + 1);
    sl_mag_divmod(q, &qn, r, &rn, x, xn, y, yn);
    twice_n = sl_mag_add(twice, r, rn, r, rn);
    int half = sl_mag_cmp(twice, twice_n, y, yn);
    if (sl_dec_rounds_up(mode, negative, qn > 0 && (q[0] & 1), half, rn != 0)) qn = sl_mag_inc(q, qn);
    const char *why = sl_dec_make(out, negative, scale, q, qn);
    free(x);
    free(y);
    free(q);
    free(r);
    free(twice);
    return why;
}

/* The heap form from text that `sl_dec_parse` has read once already: `digits` significant digits, then `zeros` more, at `scale`. */
static const char *sl_dec_parse_big(SlDecimal *out, const char *s, int64_t len, bool negative, int64_t digits, int64_t zeros, int64_t scale) SL_DEC_COLD;
static const char *sl_dec_parse_big(SlDecimal *out, const char *s, int64_t len, bool negative, int64_t digits, int64_t zeros, int64_t scale) {
    int64_t total = digits + zeros;
    int32_t n = (int32_t)((total + 8) / 9);
    uint32_t *d = sl_mag_alloc(n);
    memset(d, 0, (size_t)n * sizeof(uint32_t));
    /* Each digit goes in at its place from the bottom: the last significant one is `zeros` up. */
    int64_t place = total - 1;
    bool started = false;
    for (int64_t at = 0; at < len && place >= zeros; at++) {
        char ch = s[at];
        if (ch == 'e' || ch == 'E') break;
        if (ch < '0' || ch > '9') continue;
        if (!started && ch == '0') continue;
        started = true;
        d[place / 9] += (uint32_t)(ch - '0') * sl_dec_pow10[place % 9];
        place--;
    }
    const char *why = sl_dec_make(out, negative, scale, d, n);
    free(d);
    return why;
}

/* Text of a sign, at most 19 digits and a point, as most is: one test a character and 64 bits, where the general loop below counts five things.
 * False for anything else, which that loop reads instead, so the two agree. 19 digits are under 2^64, and at most 19 places are inline. */
static inline bool sl_dec_parse_short(SlDecimal *out, const char *s, int64_t len) {
    int64_t at = 0, point = -1;
    bool negative = false;
    if (at < len && (s[at] == '-' || s[at] == '+')) negative = s[at++] == '-';
    int64_t start = at;
    uint64_t w = 0;
    for (; at < len; at++) {
        unsigned digit = (unsigned)(unsigned char)s[at] - '0';
        if (digit < 10) {
            w = w * 10 + digit;
        } else if (s[at] == '.' && point < 0) {
            point = at;
        } else {
            return false;
        }
    }
    int64_t seen = at - start - (point >= 0);
    if (seen == 0 || seen > 19) return false;
    *out = sl_dec_raw(negative, point < 0 ? 0 : (int)(at - point - 1), w);
    return true;
}

/* Reads `-12.50`, `+3`, `.5`, `5.` and `1.5E-3`, as PostgreSQL and Java do. Anything else, or past the limits, is why it's refused. Nothing is
 * allocated until the text is known to be within them, so the longest text can only make a value of PostgreSQL's size.
 *
 * `sent` is for text a program was sent or parses, as all but a database's and an operator's is, which an exponent mustn't make far bigger than it
 * is: written out, without its exponent, such a number has at most 34 digits, as many as a value holds without the heap, or one for each character of
 * the text, counting places as digits. Text with no exponent never has more, so only an exponent is refused, as `1e131071`, which is 131072 digits,
 * and `1e-16382`, which is 16382 places. So what's kept and what using it costs, as writing it out or adding to it, is in proportion to the text. */
static const char *sl_dec_read(SlDecimal *out, const char *s, int64_t len, bool sent) __attribute__((unused));
static const char *sl_dec_read(SlDecimal *out, const char *s, int64_t len, bool sent) {
    static const char not_a_number[] = "isn't a decimal number";
    if (sl_dec_parse_short(out, s, len)) return NULL;
    int64_t at = 0;
    bool negative = false;
    if (at < len && (s[at] == '-' || s[at] == '+')) negative = s[at++] == '-';
    SlU128 c = 0;
    int64_t digits = 0, places = 0, seen = 0; /* digits kept past leading zeros, digits after the point, and all digits */
    bool point = false;
    for (; at < len; at++) {
        char ch = s[at];
        if (ch == '.' && !point) {
            point = true;
            continue;
        }
        if (ch < '0' || ch > '9') break;
        seen++;
        if (point) places++;
        if (digits == 0 && ch == '0') continue;
        if (++digits > 34) continue; /* the heap form reads them again */
        c = c * 10 + (SlU128)(ch - '0');
    }
    if (seen == 0) return not_a_number;
    int64_t exponent = 0;
    if (at < len && (s[at] == 'e' || s[at] == 'E')) {
        at++;
        bool down = false;
        if (at < len && (s[at] == '-' || s[at] == '+')) down = s[at++] == '-';
        if (at == len) return not_a_number;
        for (; at < len && s[at] >= '0' && s[at] <= '9'; at++) {
            if (exponent < 1000000) exponent = exponent * 10 + (s[at] - '0');
        }
        if (down) exponent = -exponent;
    }
    if (at != len) return not_a_number;
    int64_t scale = places - exponent;
    /* PostgreSQL's limits: 131072 digits before the point. */
    if (scale > SL_DEC_LIMIT_SCALE || (digits > 0 && digits - scale > SL_DEC_LIMIT_WHOLE)) return "is past the limits of a `Decimal`: 131072 digits before the point and 16383 after";
    /* A negative scale is that many zeros after the digits. */
    int64_t zeros = scale < 0 && digits > 0 ? -scale : 0;
    if (scale < 0) scale = 0;
    int64_t written = digits + zeros > scale ? digits + zeros : scale;
    if (sent && written > 34 && written > len) return "is longer written out, without its exponent, than its text allows: a `Decimal` can have 34 digits, or one for each character";
    if (SL_UNLIKELY(digits + zeros > 34 || scale > SL_DEC_MAX_SCALE)) return sl_dec_parse_big(out, s, len, negative, digits, zeros, scale);
    sl_dec_scale_up(&c, zeros);
    *out = sl_dec_raw(negative, (int)scale, c);
    return NULL;
}
static const char *sl_dec_parse(SlDecimal *out, const char *s, int64_t len) __attribute__((unused));
static const char *sl_dec_parse(SlDecimal *out, const char *s, int64_t len) { return sl_dec_read(out, s, len, false); }

/* The shortest text that reads back as `x`, as a `Decimal`: 0.1 is 0.1. NaN and the infinities aren't numbers, and are for the caller. */
static const char *sl_dec_from_double(SlDecimal *out, double x) __attribute__((unused));
static const char *sl_dec_from_double(SlDecimal *out, double x) {
    char text[64];
    for (int precision = x != 0 && __builtin_fabs(x) < 2.2250738585072014e-308 ? 0 : 14; precision <= 16; precision++) {
        snprintf(text, sizeof text, "%.*e", precision, x);
        if (strtod(text, NULL) == x) break;
    }
    /* d.ddde±x, with the zeros at the end of the digits dropped, so 100.0 is 100 and not 100.0000000000000. */
    char *e = strchr(text, 'e');
    char *end = e;
    while (end > text && end[-1] == '0') end--;
    if (end > text && end[-1] == '.') end--;
    char shortest[64];
    size_t n = (size_t)(end - text);
    memcpy(shortest, text, n);
    snprintf(shortest + n, sizeof shortest - n, "%s", e);
    return sl_dec_parse(out, shortest, (int64_t)strlen(shortest));
}

#endif
