/* zstd's own encoder, for sl_zstd_enc.c and sl_zstd_high.c, without what it finds repeats with at levels above 4: zstd_lazy.c and zstd_opt.c, which are most of
 * it. sl_zstd_enc.c calls those through a table of them that sl_zstd_high.c gives it once a program may ask for such a level. So a program that never does
 * has none of them. Included where a `#pragma clang attribute` makes its names the file's own: see sl_zstd_own.h. */
#include "zstd/common/entropy_common.c"
#include "zstd/common/error_private.c"
#include "zstd/common/fse_decompress.c"
#include "zstd/common/xxhash.c"
#include "zstd/common/zstd_common.c"
#include "zstd/compress/fse_compress.c"
#include "zstd/compress/hist.c"
#include "zstd/compress/huf_compress.c"
#include "zstd/compress/zstd_compress.c"
#include "zstd/compress/zstd_compress_literals.c"
#include "zstd/compress/zstd_compress_sequences.c"
#include "zstd/compress/zstd_compress_superblock.c"
#include "zstd/compress/zstd_double_fast.c"
#include "zstd/compress/zstd_fast.c"
#include "zstd/compress/zstd_ldm.c"
#include "zstd/compress/zstd_preSplit.c"

/* Each of zstd's `ZSTD_compressBlock_NAME` that the table has: those of zstd_lazy.c and zstd_opt.c that zstd calls without a dictionary. */
#define SL_ZSTD_FINDERS(X) \
    X(greedy) X(greedy_row) X(greedy_extDict) X(greedy_extDict_row) \
    X(lazy) X(lazy_row) X(lazy_extDict) X(lazy_extDict_row) \
    X(lazy2) X(lazy2_row) X(lazy2_extDict) X(lazy2_extDict_row) \
    X(btlazy2) X(btlazy2_extDict) \
    X(btopt) X(btopt_extDict) X(btultra) X(btultra_extDict) X(btultra2)

#define SL_ZSTD_FINDER(NAME) ZSTD_BlockCompressor_f NAME;
typedef struct SlZstdFinders {
    SL_ZSTD_FINDERS(SL_ZSTD_FINDER)
} SlZstdFinders;
