/* For extern_whole.slop: C that's given strings and `Bytes` as the program has them, each with its length, and that makes its own. */
#ifndef EXTERN_WHOLE_H
#define EXTERN_WHOLE_H
#include "sloppy.h"

int64_t whole_length(const SlString *text);
SlString *whole_reversed(SlString *data);
SlString *whole_joined(const SlString *a, const SlString *b); /* NULL if both are */
SlString *whole_back(SlString *text); /* the one it's lent, which the program then has twice */

void whole_keep(SlString *text); /* lets go of the one it kept before, and at the end of the program of the last */
SlString *whole_kept(void); /* hands over the one it kept, or NULL */

SlString *whole_before(const SlString *text, const SlString *mark, int64_t *at);
SlString *whole_taken(const SlString *data, int64_t *left);
int64_t whole_slow_sum(const SlString *data, const SlString *more, int64_t *longest);

static inline int64_t whole_first(const SlString *data) { return data->len ? (unsigned char)data->bytes[0] : -1; }

/* More than 16 bytes and aligned to 16, so a call goes through an entry of its own that takes the struct's address. */
typedef struct WholeScale {
    _Alignas(16) double by;
    double plus, most;
} WholeScale;
SlString *whole_scaled(const SlString *name, WholeScale scale, double value);
#endif
