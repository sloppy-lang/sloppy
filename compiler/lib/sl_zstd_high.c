/* What zstd's encoder finds repeats with at levels above 4: see sl_zstd_encoder.h. */
#include "sl_zstd.h"
#include "sl_zstd_own.h"

#pragma clang attribute push(__attribute__((internal_linkage)), apply_to = function)
#include "sl_zstd_encoder.h"
#include "zstd/compress/zstd_lazy.c"
#include "zstd/compress/zstd_opt.c"
#pragma clang attribute pop

#define FINDER(NAME) .NAME = ZSTD_compressBlock_##NAME,
static const SlZstdFinders FINDERS = {SL_ZSTD_FINDERS(FINDER)};

void sl_zstd_enc_high(void) { sl_zstd_enc_finders(&FINDERS); }
