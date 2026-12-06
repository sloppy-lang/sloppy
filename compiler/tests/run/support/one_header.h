/* A library in one header, as stb's are: what it declares, and with ONE_HEADER_IMPLEMENTATION defined first, what those are. ONE_HEADER_FACTOR and
 * ONE_HEADER_NAME change what it does, and are only seen where it's compiled. */
#ifndef ONE_HEADER_H
#define ONE_HEADER_H
#include <stdint.h>
int64_t one_header_scale(int64_t n);
const char *one_header_name(void);
#endif

#ifdef ONE_HEADER_IMPLEMENTATION
#ifndef ONE_HEADER_FACTOR
#define ONE_HEADER_FACTOR 1
#endif
#ifndef ONE_HEADER_NAME
#define ONE_HEADER_NAME "plain"
#endif
int64_t one_header_scale(int64_t n) { return n * ONE_HEADER_FACTOR; }
const char *one_header_name(void) { return ONE_HEADER_NAME; }
#endif
