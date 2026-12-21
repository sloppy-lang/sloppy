/* Slots C writes through pointers it declares `restrict`, as stat's `struct stat *restrict` and readlink's `char *restrict` are, and a
 * double C returns beside a slot, as frexp does. */
#ifndef RESTRICTED_H
#define RESTRICTED_H
#include <stdint.h>
struct restricted_point { int64_t x, y; };
int restricted_fill(int64_t n, struct restricted_point *restrict into);
int restricted_grow(int *restrict n);
int64_t restricted_copy(char *restrict into, int64_t size);
double restricted_split(double x, int64_t *whole);
#endif
