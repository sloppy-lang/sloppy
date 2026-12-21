/* A library in one header, as tiny.h in the site's onefile sample is, with a constant and a macro the program reads, and with
 * SEEDED_IMPLEMENTATION defined first, a variable and functions it defines. */
#ifndef SEEDED_HEADER_H
#define SEEDED_HEADER_H
#include <stdint.h>
#define SEEDED_BASE 5
#define SEEDED_TWICE(n) ((n) * 2)
int64_t seeded_next(int64_t n);
#endif

#ifdef SEEDED_IMPLEMENTATION
const int64_t seeded_seed = 7;
int64_t seeded_next(int64_t n) { return n * 31 + seeded_seed; }
#endif
