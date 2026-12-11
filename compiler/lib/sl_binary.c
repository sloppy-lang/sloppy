/* The C half of `import std/binary`: a buffer that grows, so writing a byte at a time costs what it should. */
#include "sl_binary.h"
#include "sl_crc32.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

struct SlBinary {
    char *bytes;
    size_t size, capacity;
};

SlBinary *sl_binary_new(void) {
    SlBinary *b = calloc(1, sizeof *b);
    if (!b) sl_panic("binary", "out of memory");
    return b;
}

void sl_binary_free(SlBinary *b) {
    free(b->bytes);
    free(b);
}

static char *room(SlBinary *b, size_t more) {
    if (b->size + more + 1 > b->capacity) { /* + 1 for the NUL a string ends with */
        size_t capacity = b->capacity ? b->capacity * 2 : 256;
        if (capacity < b->size + more + 1) capacity = b->size + more + 1;
        b->bytes = realloc(b->bytes, capacity);
        if (!b->bytes) sl_panic("binary", "out of memory");
        b->capacity = capacity;
    }
    char *at = b->bytes + b->size;
    b->size += more;
    return at;
}

void sl_binary_int(SlBinary *b, int64_t value, int64_t size, bool big) {
    char *at = room(b, (size_t)size);
    for (int64_t i = 0; i < size; i++) at[big ? size - 1 - i : i] = (char)((uint64_t)value >> (i * 8));
}

void sl_binary_set(SlBinary *b, int64_t at, int64_t value, int64_t size, bool big) {
    char *into = b->bytes + at;
    for (int64_t i = 0; i < size; i++) into[big ? size - 1 - i : i] = (char)((uint64_t)value >> (i * 8));
}

void sl_binary_bytes(SlBinary *b, const SlString *data) {
    if (data->len) memcpy(room(b, (size_t)data->len), data->bytes, (size_t)data->len);
}

int64_t sl_binary_number(const SlString *data, int64_t at, int64_t size, bool big) {
    uint64_t value = 0;
    for (int64_t i = 0; i < size; i++) value = value << 8 | (unsigned char)data->bytes[at + (big ? i : size - 1 - i)];
    return (int64_t)value;
}

void sl_binary_varint_put(SlBinary *b, int64_t value, bool zigzag) {
    uint64_t left = zigzag ? ((uint64_t)value << 1) ^ (uint64_t)(value >> 63) : (uint64_t)value;
    char bytes[10];
    int size = 0;
    while (left >= 0x80) {
        bytes[size++] = (char)((left & 0x7F) | 0x80);
        left >>= 7;
    }
    bytes[size++] = (char)left;
    memcpy(room(b, (size_t)size), bytes, (size_t)size);
}

int64_t sl_binary_varint_size(const SlString *data, int64_t at, int64_t end) {
    for (int64_t i = 0; i < 10; i++) {
        if (at + i >= end) return 0;
        unsigned char byte = (unsigned char)data->bytes[at + i];
        if (i == 9) return byte & 0x80 ? -1 : byte > 1 ? -2 : 10;
        if (!(byte & 0x80)) return i + 1;
    }
    return -1;
}

int64_t sl_binary_varint(const SlString *data, int64_t at, bool zigzag) {
    uint64_t value = 0;
    for (int i = 0; i < 10; i++) {
        unsigned char byte = (unsigned char)data->bytes[at + i];
        value |= (uint64_t)(byte & 0x7F) << (7 * i);
        if (!(byte & 0x80)) break;
    }
    return zigzag ? (int64_t)((value >> 1) ^ -(value & 1)) : (int64_t)value;
}

int64_t sl_binary_size(SlBinary *b) { return (int64_t)b->size; }

SlString *sl_binary_finish(SlBinary *b) {
    if (b->size == 0) return sl_string_copy("", 0);
    b->bytes[b->size] = 0;
    SlString *done = sl_string_take(b->bytes, (int64_t)b->size);
    b->bytes = NULL;
    b->size = b->capacity = 0;
    return done;
}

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
