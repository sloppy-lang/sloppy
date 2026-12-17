#include "extern_headers.h"
#include <stdarg.h>
#include <stdlib.h>
struct Thing { int64_t v; };
int64_t plain(int64_t a) { return a + 1; }
__attribute__((noinline)) int narrow_back(int64_t a) { return (int)a; }
unsigned narrow_unsigned(int64_t a) { return (unsigned)a; }
int64_t narrow_in(int a) { return a; }
bool flag_of(int64_t a) { return a & 256; }
int int_flag(int64_t a) { return (int)a; }
double half(double a) { return a / 2; }
int64_t from_float(float a) { return (int64_t)(a * 4); }
double widen(int64_t a) { return (double)a + 0.25; }
const char *say(const char *s) { return s[0] ? s : 0; }
int64_t (masked)(int64_t a) { return a * 2; }
int64_t other_name(int64_t a) { return a * 11; }
int64_t many(int64_t n, ...) { va_list v; va_start(v, n); int64_t r = va_arg(v, int64_t); va_end(v); return r + n; }
int64_t eight(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h) { return a+2*b+3*c+4*d+5*e+6*f+7*g+8*h; }
double mixed(double a, int64_t aa, double b, int64_t bb, double c, int64_t cc, double d, int64_t dd, double e, int64_t ee, double f, int64_t ff, double g, int64_t gg, double h, int64_t hh, double i, int64_t ii, double j, int64_t jj, bool last) { double r = 1 * a + 1 * aa * 1000.0 + 2 * b + 2 * bb * 1000.0 + 3 * c + 3 * cc * 1000.0 + 4 * d + 4 * dd * 1000.0 + 5 * e + 5 * ee * 1000.0 + 6 * f + 6 * ff * 1000.0 + 7 * g + 7 * gg * 1000.0 + 8 * h + 8 * hh * 1000.0 + 9 * i + 9 * ii * 1000.0 + 10 * j + 10 * jj * 1000.0; return last ? r : -r; }
Thing *thing_new(int64_t a) { if (a < 0) return 0; Thing *t = malloc(sizeof *t); t->v = a; return t; }
int64_t thing_get(Thing *t) { return t->v; }
void thing_free(Thing *t) { free(t); }
