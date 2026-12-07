/* Structs that hold a pointer to the caller's buffer for the length of a call, as Wuffs's slice and I/O buffer do, and POSIX's `struct iovec`. */
#ifndef EXTERN_LENT_H
#define EXTERN_LENT_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

typedef struct { uint8_t *ptr; size_t len; } lent_slice;
typedef struct { size_t wi; size_t ri; uint64_t pos; bool closed; } lent_meta;
typedef struct { lent_slice data; lent_meta meta; } lent_buffer;
/* What C only reads says so. */
typedef struct { const char *text; int32_t length; const char *private_note; } lent_words;

/* By value: reads what it's lent. */
static inline uint64_t lent_sum(lent_slice s) {
    uint64_t sum = 0;
    for (size_t i = 0; i < s.len; i++) sum += s.ptr[i];
    return sum;
}
/* By value, and writes through the pointer, which is the caller's buffer though the struct is a copy. */
static inline void lent_fill(lent_slice s, uint8_t with) { memset(s.ptr, with, s.len); }
/* Behind a pointer to `const`. */
static inline size_t lent_unread(const lent_buffer *b) { return b->meta.wi - b->meta.ri; }

/* Copies as much of `src` as there's room for in `dst`, and moves both. The numbers are the caller's to carry from one call to the next. */
static inline int lent_copy(lent_buffer *dst, lent_buffer *src) {
    size_t room = dst->data.len - dst->meta.wi, have = src->meta.wi - src->meta.ri;
    size_t n = room < have ? room : have;
    memcpy(dst->data.ptr + dst->meta.wi, src->data.ptr + src->meta.ri, n);
    dst->meta.wi += n;
    dst->meta.pos += n;
    src->meta.ri += n;
    return n < have ? 1 : 0;
}
static inline int lent_copy_slowly(lent_buffer *dst, lent_buffer *src, int ms) {
    struct timespec t = {0, (long)ms * 1000000};
    nanosleep(&t, NULL);
    return lent_copy(dst, src);
}
static inline int32_t lent_count(lent_words w, char of) {
    int32_t n = 0;
    for (int32_t i = 0; i < w.length; i++) n += w.text[i] == of;
    return n;
}

/* What C mustn't do with a buffer it's lent: point the struct somewhere else, or say it's another length. */
static inline void lent_moves(lent_buffer *b) {
    static uint8_t elsewhere[4];
    b->data.ptr = elsewhere;
}
static inline void lent_shortens(lent_slice *s) { s->len -= 1; }
#endif
