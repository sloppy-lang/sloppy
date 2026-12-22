/* A struct C aligns to 16, as one with an SSE vector in it is, and unions, kept whole by a record and passed every way a struct is. Each
 * function that's given one says how far from its alignment it was given it, which has to be 0. */
#ifndef EXTERN_ALIGNED_H
#define EXTERN_ALIGNED_H
#include <stdalign.h>
#include <stdint.h>

typedef struct { alignas(16) int32_t x; int32_t hidden; } al_vec;
typedef struct { alignas(16) double a; double b; int64_t hidden; } al_wide;

static inline int al_off(const void *p) { return (int)((uintptr_t)p % 16); }

static inline void al_vec_fill(al_vec *v, int n) { v->x = n; v->hidden = n * 2; }
static inline int al_vec_hidden(const al_vec *v) { return v->hidden + 1000 * al_off(v); }
static inline void al_vec_grow(al_vec *v) { v->x += 1; v->hidden += 10; }
static inline al_vec al_vec_make(int n) { al_vec v = {n, n * 3}; return v; }
static inline int al_vec_sum(al_vec v) { return v.x + v.hidden; }
static inline al_wide al_wide_make(double a, int64_t hidden) { al_wide w = {a, a * 2, hidden}; return w; }
static inline int64_t al_wide_hidden(const al_wide *w) { return w->hidden + (int64_t)w->b + 1000 * al_off(w); }

typedef union { int32_t i; float f; } al_num;
typedef union { double d; float f[2]; } al_real;
typedef union { int32_t i[3]; float f; } al_three;
typedef union { int64_t n[3]; double d; } al_big;

static inline al_num al_num_int(int32_t i) { al_num u; u.i = i; return u; }
static inline al_num al_num_float(float f) { al_num u; u.f = f; return u; }
static inline int32_t al_num_bits(al_num u) { return u.i; }
static inline double al_num_value(al_num u, int is_float) { return is_float ? (double)u.f : (double)u.i; }
static inline al_real al_real_of(double d) { al_real u; u.d = d; return u; }
static inline double al_real_twice(al_real u) { return u.d * 2; }
static inline al_three al_three_of(int32_t a, int32_t b, int32_t c) { al_three u; u.i[0] = a; u.i[1] = b; u.i[2] = c; return u; }
static inline int32_t al_three_sum(al_three u) { return u.i[0] + u.i[1] + u.i[2]; }
static inline al_big al_big_of(int64_t a, int64_t b, int64_t c) { al_big u; u.n[0] = a; u.n[1] = b; u.n[2] = c; return u; }
static inline int64_t al_big_sum(const al_big *u) { return u->n[0] + u->n[1] + u->n[2]; }
#endif
