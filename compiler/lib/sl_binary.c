/* Checksums for `import std/binary`. */
#include "sl_binary.h"
#include "sl_crc32.h"

int64_t sl_binary_crc(const SlString *text, int64_t so_far, bool castagnoli) {
    return (int64_t)sl_crc32(castagnoli, (uint32_t)so_far, (const unsigned char *)text->bytes, (size_t)text->len);
}

int64_t sl_binary_adler(const SlString *text, int64_t so_far) {
    const unsigned char *data = (const unsigned char *)text->bytes;
    size_t size = (size_t)text->len;
    uint32_t a = (uint32_t)so_far & 0xFFFF, b = (uint32_t)so_far >> 16 & 0xFFFF;
    while (size) {
        const size_t run = size < 5552 ? size : 5552; /* the most that can be added before either sum could wrap */
        for (size_t i = 0; i < run; i++) {
            a += data[i];
            b += a;
        }
        a %= 65521;
        b %= 65521;
        data += run;
        size -= run;
    }
    return (int64_t)(b << 16 | a);
}
