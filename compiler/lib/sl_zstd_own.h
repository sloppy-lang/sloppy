/* How sl_zstd.c, sl_zstd_enc.c and sl_zstd_high.c compile zstd's own files, which each of them includes.
 *
 * lib/zstd has zstd 1.5.7's that they need, unchanged, from its release tarball, whose SHA-256 is
 * eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3: not the threads, the dictionary builder, the legacy formats or the assembly. Its licence is
 * lib/zstd/LICENSE.
 *
 * They're included so that all of zstd's names are the including file's own, as `static` would make them, by the `#pragma clang attribute` around them. It's for
 * functions alone, as zstd's variables are all `static` already. Another zstd in the program, such as one that a package links or that curl's library brings,
 * then has nothing to do with this one. What zstd includes of the system's comes first, here, as it isn't ours. That isn't <assert.h>, as zstd checks itself
 * wherever it finds `assert`, which takes it a third longer. */
#ifndef SL_ZSTD_OWN_H
#define SL_ZSTD_OWN_H

#include <inttypes.h>
#include <limits.h>
#include <stdalign.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(__SSE2__)
#include <immintrin.h>
#elif defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#define ZSTD_STATIC_LINKING_ONLY
#define ZSTDLIB_VISIBLE
#define ZSTDERRORLIB_VISIBLE
#define ZSTD_DISABLE_ASM 1
#define DYNAMIC_BMI2 0
#define HUF_FORCE_DECOMPRESS_X1 1
#define ZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT 1
#define ZSTD_STRIP_ERROR_STRINGS 1
#define ZSTD_LEGACY_SUPPORT 0
#define ZSTD_NO_TRACE 1

#endif
