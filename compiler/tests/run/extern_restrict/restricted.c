#include "restricted.h"
#include <string.h>
int restricted_fill(int64_t n, struct restricted_point *restrict into) { into->x = n; into->y = n * 2; return 0; }
int restricted_grow(int *restrict n) { *n += 1; return *n; }
int64_t restricted_copy(char *restrict into, int64_t size) { const char *word = "lent"; int64_t n = size < 4 ? size : 4; memcpy(into, word, (size_t)n); return n; }
double restricted_split(double x, int64_t *whole) { *whole = (int64_t)x; return x - (double)*whole; }
