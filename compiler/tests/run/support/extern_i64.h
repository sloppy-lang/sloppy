// What tests/run/extern_i64.slop declares with Sloppy's `i64`: C's int64_t by value, in and out, in a struct and from a macro.
#include <stdint.h>

typedef struct {
    int64_t big;
    uint64_t ubig;
    int32_t small;
} i64_pair;

static inline int64_t i64_twice(int64_t x) { return x * 2; }
static inline int64_t i64_least(void) { return INT64_MIN; }
static inline int64_t i64_sum(i64_pair p) { return p.big + (int64_t)p.ubig + p.small; }
static inline void i64_bump(int64_t *x) { *x += 1; }
static inline void i64_fill(int64_t *x, int64_t n) { *x = -n; }
static inline i64_pair i64_pair_of(int64_t big) { return (i64_pair){big, 7, -3}; }
#define I64_HALF(x) ((int64_t)(x) / 2)
