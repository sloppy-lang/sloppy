/* Checksums for `import std/binary`. */
#include "sl_binary.h"
#include "sl_crc32.h"

int64_t sl_binary_crc(const SlString *text, int64_t so_far, bool castagnoli) {
    return (int64_t)sl_crc32(castagnoli, (uint32_t)so_far, (const unsigned char *)text->bytes, (size_t)text->len);
}
