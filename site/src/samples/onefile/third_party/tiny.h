/* tiny.h: a library in one file, as stb's are. It declares, and one C file defines TINY_IMPLEMENTATION before it includes it, which defines. */
#ifndef TINY_H
#define TINY_H
#include <stddef.h>
#include <stdint.h>

int64_t tiny_checksum(const unsigned char *data, size_t length);

#endif

#ifdef TINY_IMPLEMENTATION
const int64_t tiny_seed = 7;

int64_t tiny_checksum(const unsigned char *data, size_t length) {
  int64_t sum = tiny_seed;
  for (size_t i = 0; i < length; i++) sum = sum * 31 + data[i];
  return sum;
}

/* Declared only here, where it's defined, as some libraries do. */
const char *tiny_version(void) { return "1.2"; }
#endif
