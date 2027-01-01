/* What `import std/zstd` keeps in C, around zstd 1.5.7 in lib/zstd. See lib/zstd.slop. sl_zstd.c decodes. sl_zstd_enc.c encodes, with sl_zstd_high.c for levels
 * above 4. None of them starts a thread, and they allocate through the runtime's `sl_buf_alloc`. */
#ifndef SL_ZSTD_H
#define SL_ZSTD_H

#include "tasks.h"

/* All of it, or NULL if it isn't zstd or comes to more than `limit` (`too_large` tells which). Runs on the blocking pool so a big one doesn't hold up other tasks. */
SlString *sl_zstd_decompress(const SlString *data, int64_t limit);
bool sl_zstd_too_large(void);
SlString *sl_zstd_error(void);

/* Decompresses a piece at a time. A frame whose window is over `window` bytes is an error, as that's what it would hold. `feed` adds input. `next` is the next
 * piece of output, empty when it needs more input or is done, and NULL once it's wrong (`sl_zstd_error` says how). `last` says no more input is coming. */
typedef struct SlUnzstd SlUnzstd;
SlUnzstd *sl_unzstd_new(int64_t window);
void sl_unzstd_free(SlUnzstd *z);
void sl_unzstd_feed(SlUnzstd *z, const SlString *data);
SlString *sl_unzstd_next(SlUnzstd *z, bool last);
bool sl_unzstd_done(SlUnzstd *z);      /* the end of a frame, with nothing after it, after `last` */
int64_t sl_unzstd_unused(SlUnzstd *z); /* how many bytes it was fed and hasn't used */

/* The encoder, in sl_zstd_enc.c. `level` is 1 to 22. */
SlString *sl_zstd_enc_frame(const SlString *data, int64_t level); /* `data` as one frame of its own, with its size and a checksum */
typedef struct SlZstdStream SlZstdStream;
SlZstdStream *sl_zstd_enc_stream_new(int64_t level, int64_t window); /* one frame that keeps a window of `window` bytes across pieces */
void sl_zstd_enc_stream_free(SlZstdStream *s);
SlString *sl_zstd_enc_stream_add(SlZstdStream *s, const SlString *data); /* compressed and flushed, so the reader can use it now */
SlString *sl_zstd_enc_stream_end(SlZstdStream *s);

/* What levels above 4 need besides, in sl_zstd_high.c. It's called before the encoder is asked for one, any number of times and from any thread. */
void sl_zstd_enc_high(void);
void sl_zstd_enc_finders(const void *finders); /* sl_zstd_high.c gives the encoder its table */

#endif
