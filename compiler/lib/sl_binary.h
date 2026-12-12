/* What `import std/binary` keeps in C. See lib/binary.slop. */
#ifndef SL_BINARY_H
#define SL_BINARY_H

#include "sloppy.h"

/* CRC-32 carried on from `so_far`, which starts at 0: the one zip, gzip and PNG use, or Castagnoli's. And Adler-32, which starts at 1. */
int64_t sl_binary_crc(const SlString *data, int64_t so_far, bool castagnoli);
int64_t sl_binary_adler(const SlString *data, int64_t so_far);

#endif
