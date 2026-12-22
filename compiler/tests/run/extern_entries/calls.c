#include "calls.h"
#include <stdarg.h>

int old_style(a, b) int a; short b; { return a * 10 + b; }
int typed(int a) { return a + 1; }
Packed packed_next(Packed p) { p.kind++; p.at *= 2; return p; }
long nine_sum(Nine a, Nine b, Nine c, Nine d) {
	long t = 0;
	for (int i = 0; i < 9; i++) t = t * 2 + a.v[i] + 10 * b.v[i] + 100 * c.v[i] + 1000 * d.v[i];
	return t;
}
long sum(int n, ...) {
	va_list l;
	long t = 0;
	va_start(l, n);
	while (n--) t += va_arg(l, int);
	va_end(l);
	return t;
}
double wide(long double x) { return (double)(x * 2); }
int low(signed char c, unsigned short s) { return c * 100000 + s; }
int is_set(bool b) { return b ? 1 : 0; }
double halved(double x) { return x / 2; }
