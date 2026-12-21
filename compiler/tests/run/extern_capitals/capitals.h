/* Functions whose names have capitals, as zlib's compressBound and SDL's do, and a macro that looks like one. */
#ifndef CAPITALS_H
#define CAPITALS_H
#include <stdint.h>
int64_t Caps_Twice(int64_t n);
int64_t capsBound(int64_t n);
#define CAPS_HALF(n) ((n) / 2)
#endif
