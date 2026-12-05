/* What lib/sl_gzip.c needs from the runtime, so that compare.c can call it by itself. */
#ifndef STUB_TASKS_H
#define STUB_TASKS_H
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef struct SlString {
    int64_t len;
    const char *bytes;
} SlString;
static inline SlString *sl_string_take(char *bytes, int64_t len) {
    SlString *s = malloc(sizeof *s);
    s->len = len;
    s->bytes = bytes;
    return s;
}
static inline SlString *sl_string_copy(const char *bytes, int64_t len) {
    char *copy = malloc((size_t)len + 1);
    memcpy(copy, bytes, (size_t)len);
    copy[len] = 0;
    return sl_string_take(copy, len);
}
static inline void sl_blocking(void (*fn)(void *), void *arg) { fn(arg); }
#endif
