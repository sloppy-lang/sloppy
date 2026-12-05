/* What `import std/brotli` keeps in C, around brotli 1.2.0's decoder in lib/brotli. See lib/brotli.slop. It never starts a thread, and allocates through the
 * runtime's `sl_buf_alloc`. */
#ifndef SL_BROTLI_H
#define SL_BROTLI_H

#include "tasks.h"

/* All of it, or NULL if it isn't brotli or comes to more than `limit` (`too_large` tells which). Runs on the blocking pool so a big one doesn't hold up other tasks. */
SlString *sl_brotli_decompress(const SlString *data, int64_t limit);
bool sl_brotli_too_large(void);
SlString *sl_brotli_error(void);

/* Decompresses a piece at a time. A stream whose window is over `window` bytes is an error, as that's what it would hold. `feed` adds input. `next` is the next
 * piece of output, empty when it needs more input or is done, and NULL once it's wrong (`sl_brotli_error` says how). `last` says no more input is coming. */
typedef struct SlUnbrotli SlUnbrotli;
SlUnbrotli *sl_unbrotli_new(int64_t window);
void sl_unbrotli_free(SlUnbrotli *b);
void sl_unbrotli_feed(SlUnbrotli *b, const SlString *data);
SlString *sl_unbrotli_next(SlUnbrotli *b, bool last);
bool sl_unbrotli_done(SlUnbrotli *b); /* the end of the stream, with nothing after it, after `last` */

#endif
