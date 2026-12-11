/* What `import std/binary` keeps in C. See lib/binary.slop. */
#ifndef SL_BINARY_H
#define SL_BINARY_H

#include "sloppy.h"

typedef struct SlBinary SlBinary;

SlBinary *sl_binary_new(void);
void sl_binary_free(SlBinary *b);
void sl_binary_int(SlBinary *b, int64_t value, int64_t size, bool big); /* the low `size` bytes */
void sl_binary_set(SlBinary *b, int64_t at, int64_t value, int64_t size, bool big); /* over what's written already, which the caller has checked */
void sl_binary_bytes(SlBinary *b, const SlString *data);
int64_t sl_binary_size(SlBinary *b);
SlString *sl_binary_finish(SlBinary *b); /* what's been written; it then starts empty again */
int64_t sl_binary_number(const SlString *data, int64_t at, int64_t size, bool big); /* the caller has checked it's all there */

/* LEB128 varints, as protobuf has them, of all 64 bits, and zig-zag ones, where the sign is the lowest bit. `sl_binary_varint_size` is how many bytes the one at
 * `at` takes, from 1 to 10, or 0 if it runs past `end`, -1 if it goes on past 10 bytes, and -2 if its tenth byte has bits past the 64th. */
void sl_binary_varint_put(SlBinary *b, int64_t value, bool zigzag);
int64_t sl_binary_varint_size(const SlString *data, int64_t at, int64_t end);
int64_t sl_binary_varint(const SlString *data, int64_t at, bool zigzag); /* once the size says it's all there */

/* CRC-32 carried on from `so_far`, which starts at 0: the one zip, gzip and PNG use, or Castagnoli's. And Adler-32, which starts at 1. */
int64_t sl_binary_crc(const SlString *data, int64_t so_far, bool castagnoli);
int64_t sl_binary_adler(const SlString *data, int64_t so_far);

#endif
