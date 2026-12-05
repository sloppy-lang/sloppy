/* What `import std/gzip` keeps in C. See lib/gzip.slop. */
#ifndef SL_GZIP_H
#define SL_GZIP_H

#include "tasks.h"

/* All of it, or NULL if it isn't gzip or comes to more than `limit` (`too_large` tells which). Runs on the blocking pool so a big one doesn't hold up other tasks. */
SlString *sl_gzip_decompress(const SlString *data, int64_t limit);
bool sl_gzip_too_large(void);
SlString *sl_gzip_error(void);

/* Compresses a piece at a time; lib/gzip.slop keeps the state between pieces. `first` puts gzip's header in front. */
SlString *sl_gzip_deflate(const SlString *data, bool first);
SlString *sl_gzip_end(int64_t crc, int64_t size, bool first);
int64_t sl_gzip_crc(int64_t so_far, const SlString *data);

/* Decompresses a piece at a time, holding about 100 KiB however much goes through: gzip, zlib, or deflate alone, which is what a zip entry is. `feed` adds input. `next` is the next piece of
 * output, empty when it needs more input or is done, and NULL once it's wrong (`sl_gzip_error` says how). `last` says no more input is coming, so running out is an error. */
typedef struct SlInflater SlInflater;
SlInflater *sl_inflate_new(int64_t wrap); /* what's around the deflate: 0 for nothing, 1 for gzip, 2 for zlib */
void sl_inflate_free(SlInflater *z);
void sl_inflate_feed(SlInflater *z, const SlString *data);
SlString *sl_inflate_next(SlInflater *z, bool last);
bool sl_inflate_done(SlInflater *z);       /* its end has been read: for gzip, the end of a member with no input after it */
int64_t sl_inflate_unused(SlInflater *z);  /* how many bytes it was fed and hasn't used */
int64_t sl_gzip_adler(int64_t so_far, const SlString *data); /* Adler-32, which starts at 1 */

#endif
