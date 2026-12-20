/* Fixed entry points for the IR runtime. The caller lends the operands and
 * supplies room for the result, including when it lives inside a union. */
#include "sl_decimal.h"

static void checked(const char *where, const char *why) {
    if (!why) return;
    if (sl_panic_soft_hook) sl_panic_soft_hook(where, why);
    else sl_panic(where, why);
}

SlString *sl_ir_dec_read(SlDecimal *out, const SlString *text, int64_t held) {
    const char *why = sl_dec_read(out, text->bytes, text->len, held != 0);
    return why ? sl_string_copy(why, (int64_t)strlen(why)) : NULL;
}

/* `Decimal.fromFloat`, given the double's bits, as a word is all the IR passes: 0 for NaN and the infinities, which are None, as
 * stock's isfinite. */
int64_t sl_ir_dec_from_float(SlDecimal *out, int64_t bits, const char *where) {
    double x;
    memcpy(&x, &bits, sizeof x);
    if (!__builtin_isfinite(x)) return 0;
    checked(where, sl_dec_from_double(out, x));
    return 1;
}

/* `int(d)` and `float(d)`, as stock's SL_DEC_TO_INT and sl_dec_to_double: the int panics where it doesn't fit, and the float is its bits. */
int64_t sl_ir_dec_to_int(const SlDecimal *x, const char *where) {
    int64_t out = 0;
    checked(where, sl_dec_to_int(&out, *x));
    return out;
}
int64_t sl_ir_dec_to_float(const SlDecimal *x) {
    double v = sl_dec_to_double(*x);
    int64_t bits;
    memcpy(&bits, &v, sizeof bits);
    return bits;
}

void sl_ir_dec_literal(SlDecimal *out, const char *s, const char *where) {
    checked(where, sl_dec_parse(out, s, (int64_t)strlen(s)));
}

void sl_ir_dec_show(SlBuilder *b, const SlDecimal *x) { sl_b_dec(b, *x); }
int64_t sl_ir_dec_cmp(const SlDecimal *a, const SlDecimal *b) { return sl_dec_cmp(*a, *b); }
uint64_t sl_ir_dec_hash(const SlDecimal *x) { return sl_dec_hash(*x); }
uint64_t sl_ir_dec_map_hash(const SlDecimal *x) { return sl_dec_map_hash(*x); }
int64_t sl_ir_dec_scale(const SlDecimal *x) { return sl_dec_scale_of(*x); }
int64_t sl_ir_dec_sign(const SlDecimal *x) { return sl_dec_sign_of(*x); }
void sl_ir_dec_int(SlDecimal *out, int64_t x) { *out = sl_dec_from_int(x); }
void sl_ir_dec_uint(SlDecimal *out, uint64_t x) { *out = sl_dec_from_uint(x); }
void sl_ir_dec_neg(SlDecimal *out, const SlDecimal *x) { *out = sl_dec_neg(*x); }
void sl_ir_dec_abs(SlDecimal *out, const SlDecimal *x) { *out = sl_dec_abs(*x); }
void sl_ir_dec_normalized(SlDecimal *out, const SlDecimal *x) { *out = sl_dec_normalized(*x); }
void sl_ir_dec_move_point(SlDecimal *out, const SlDecimal *x, int64_t places, const char *where) {
    checked(where, sl_dec_move_point(out, *x, places));
}
void sl_ir_dec_round(SlDecimal *out, const SlDecimal *x, int64_t scale, int64_t mode, const char *where) {
    checked(where, sl_dec_round(out, *x, scale, mode));
}

#define BIN(op) void sl_ir_dec_##op(SlDecimal *out, const SlDecimal *a, const SlDecimal *b, const char *where) { \
    *out = sl_dec_##op(*a, *b, 0, where); \
}
BIN(add)
BIN(sub)
BIN(mul)
BIN(rem)
#undef BIN

void sl_ir_dec_divide(SlDecimal *out, const SlDecimal *a, const SlDecimal *b, int64_t scale, int64_t mode, const char *where) {
    checked(where, sl_dec_divide(out, *a, *b, scale, mode));
}
