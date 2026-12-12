/*
 * CRC-32, as zlib, gzip, zip and PNG have it, and CRC-32C, Castagnoli's, as iSCSI, ext4 and Kafka have it. `gzip` and `binary` both include this, so neither
 * links the other.
 *
 * Eight bytes at a time with a table for each is the plain C, and stays the reference. Where the CPU can do better, that's found once, at the first call:
 *   - CRC-32 on x86-64 with PCLMULQDQ folds 64 bytes at a time by carry-less multiplication, as Intel's paper "Fast CRC Computation for Generic Polynomials
 *     Using PCLMULQDQ Instruction" has it, with the constants for this polynomial that Linux and zlib use.
 *   - CRC-32C on x86-64 with SSE4.2 is its `crc32` instruction, eight bytes a time.
 *   - Both on ARM64 with the CRC extension are its `crc32x` and `crc32cx`. Every Apple chip has it, so a Mac build uses it without asking.
 * Whole functions are compiled for those instructions with `target`, so the rest of the program needs nothing the baseline doesn't have.
 */
#ifndef SL_CRC32_H
#define SL_CRC32_H

#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__x86_64__)
#include <cpuid.h>
#include <immintrin.h>
#define SL_CRC_X86 1
#elif defined(__aarch64__)
#include <arm_acle.h>
#if defined(__ARM_FEATURE_CRC32)
#define SL_CRC_ARM_ALWAYS 1
#elif defined(__linux__)
#include <sys/auxv.h>
#ifndef HWCAP_CRC32
#define HWCAP_CRC32 (1 << 7)
#endif
#endif
#define SL_CRC_ARM 1
#endif

/* The reflected polynomials, the first for CRC-32 and the second for CRC-32C. */
static uint32_t sl_crc_tables[2][8][256];
/* Which of the faster ways this CPU has, by polynomial. */
static bool sl_crc_fast[2];
static pthread_once_t sl_crc_ready = PTHREAD_ONCE_INIT;

static void sl_crc_build(void) {
    static const uint32_t reversed[2] = {0xEDB88320u, 0x82F63B78u};
    for (int which = 0; which < 2; which++) {
        uint32_t (*t)[256] = sl_crc_tables[which];
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++) c = c & 1 ? reversed[which] ^ c >> 1 : c >> 1;
            t[0][i] = c;
        }
        for (uint32_t i = 0; i < 256; i++) {
            for (int n = 1; n < 8; n++) t[n][i] = t[0][t[n - 1][i] & 0xFF] ^ t[n - 1][i] >> 8;
        }
    }
#if defined(SL_CRC_X86)
    unsigned a, b, c, d;
    if (__get_cpuid(1, &a, &b, &c, &d)) {
        sl_crc_fast[0] = (c & 1u << 1) && (c & 1u << 19); /* PCLMULQDQ, and SSE4.1 for taking a lane out */
        sl_crc_fast[1] = (c & 1u << 20) != 0;              /* SSE4.2 */
    }
#elif defined(SL_CRC_ARM_ALWAYS)
    sl_crc_fast[0] = sl_crc_fast[1] = true;
#elif defined(SL_CRC_ARM) && defined(__linux__)
    sl_crc_fast[0] = sl_crc_fast[1] = (getauxval(AT_HWCAP) & HWCAP_CRC32) != 0;
#endif
}

/* `crc` here and below is the register as the algorithm keeps it: the checksum with its bits flipped. */
static uint32_t sl_crc_plain(int which, uint32_t crc, const unsigned char *data, size_t size) {
    uint32_t (*t)[256] = sl_crc_tables[which];
    for (; size >= 8; data += 8, size -= 8) {
        uint32_t low, high;
        memcpy(&low, data, 4);
        memcpy(&high, data + 4, 4);
        low ^= crc;
        crc = t[7][low & 0xFF] ^ t[6][low >> 8 & 0xFF] ^ t[5][low >> 16 & 0xFF] ^ t[4][low >> 24] ^ t[3][high & 0xFF] ^ t[2][high >> 8 & 0xFF] ^ t[1][high >> 16 & 0xFF] ^ t[0][high >> 24];
    }
    for (size_t i = 0; i < size; i++) crc = t[0][(crc ^ data[i]) & 0xFF] ^ crc >> 8;
    return crc;
}

#if defined(SL_CRC_X86)
/* Folds `size` bytes, at least 64 and a multiple of 16, into the register: four lanes of 16 bytes at a time, then those into one, then 16 at a time, and then down to
 * 32 bits by Barrett reduction. */
__attribute__((target("pclmul,sse4.1"))) static uint32_t sl_crc32_folded(uint32_t crc, const unsigned char *data, size_t size) {
    const __m128i k1k2 = _mm_set_epi64x(0x01c6e41596, 0x0154442bd4);
    const __m128i k3k4 = _mm_set_epi64x(0x00ccaa009e, 0x01751997d0);
    const __m128i k5 = _mm_set_epi64x(0, 0x0163cd6124);
    const __m128i poly = _mm_set_epi64x(0x01f7011641, 0x01db710641);
    const __m128i low32 = _mm_setr_epi32(~0, 0, ~0, 0);
    __m128i x1 = _mm_loadu_si128((const __m128i *)data), x2 = _mm_loadu_si128((const __m128i *)(data + 16));
    __m128i x3 = _mm_loadu_si128((const __m128i *)(data + 32)), x4 = _mm_loadu_si128((const __m128i *)(data + 48));
    x1 = _mm_xor_si128(x1, _mm_cvtsi32_si128((int)crc));
    data += 64;
    size -= 64;
    for (; size >= 64; data += 64, size -= 64) {
        const __m128i l1 = _mm_clmulepi64_si128(x1, k1k2, 0x00), l2 = _mm_clmulepi64_si128(x2, k1k2, 0x00);
        const __m128i l3 = _mm_clmulepi64_si128(x3, k1k2, 0x00), l4 = _mm_clmulepi64_si128(x4, k1k2, 0x00);
        x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k1k2, 0x11), l1), _mm_loadu_si128((const __m128i *)data));
        x2 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x2, k1k2, 0x11), l2), _mm_loadu_si128((const __m128i *)(data + 16)));
        x3 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x3, k1k2, 0x11), l3), _mm_loadu_si128((const __m128i *)(data + 32)));
        x4 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x4, k1k2, 0x11), l4), _mm_loadu_si128((const __m128i *)(data + 48)));
    }
    x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), _mm_clmulepi64_si128(x1, k3k4, 0x00)), x2);
    x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), _mm_clmulepi64_si128(x1, k3k4, 0x00)), x3);
    x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), _mm_clmulepi64_si128(x1, k3k4, 0x00)), x4);
    for (; size >= 16; data += 16, size -= 16) {
        x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), _mm_clmulepi64_si128(x1, k3k4, 0x00)), _mm_loadu_si128((const __m128i *)data));
    }
    /* 128 bits to 64. */
    x2 = _mm_clmulepi64_si128(x1, k3k4, 0x10);
    x1 = _mm_xor_si128(_mm_srli_si128(x1, 8), x2);
    x2 = _mm_srli_si128(x1, 4);
    x1 = _mm_xor_si128(_mm_clmulepi64_si128(_mm_and_si128(x1, low32), k5, 0x00), x2);
    /* And to 32. */
    x2 = _mm_and_si128(_mm_clmulepi64_si128(_mm_and_si128(x1, low32), poly, 0x10), low32);
    x2 = _mm_clmulepi64_si128(x2, poly, 0x00);
    x1 = _mm_xor_si128(x1, x2);
    return (uint32_t)_mm_extract_epi32(x1, 1);
}

__attribute__((target("sse4.2,crc32"))) static uint32_t sl_crc32c_instruction(uint32_t crc, const unsigned char *data, size_t size) {
    uint64_t wide = crc;
    for (; size >= 8; data += 8, size -= 8) {
        uint64_t word;
        memcpy(&word, data, 8);
        wide = _mm_crc32_u64(wide, word);
    }
    crc = (uint32_t)wide;
    for (; size; data++, size--) crc = _mm_crc32_u8(crc, *data);
    return crc;
}
#endif

#if defined(SL_CRC_ARM)
#if defined(SL_CRC_ARM_ALWAYS)
#define SL_CRC_TARGET
#else
#define SL_CRC_TARGET __attribute__((target("+crc")))
#endif
SL_CRC_TARGET static uint32_t sl_crc_instruction(int which, uint32_t crc, const unsigned char *data, size_t size) {
    for (; size >= 8; data += 8, size -= 8) {
        uint64_t word;
        memcpy(&word, data, 8);
        crc = which ? __crc32cd(crc, word) : __crc32d(crc, word);
    }
    for (; size; data++, size--) crc = which ? __crc32cb(crc, *data) : __crc32b(crc, *data);
    return crc;
}
#endif

/* The checksum of `size` more bytes, after `so_far` for those before them, which is 0 for none: 0 for CRC-32 and 1 for CRC-32C as `which`. */
static uint32_t sl_crc32(int which, uint32_t so_far, const unsigned char *data, size_t size) {
    pthread_once(&sl_crc_ready, sl_crc_build);
    uint32_t crc = ~so_far;
#if defined(SL_CRC_X86)
    if (sl_crc_fast[which] && which == 1) return ~sl_crc32c_instruction(crc, data, size);
    if (sl_crc_fast[which] && size >= 64) {
        const size_t folded = size & ~(size_t)15;
        crc = sl_crc32_folded(crc, data, folded);
        data += folded;
        size -= folded;
    }
#elif defined(SL_CRC_ARM)
    if (sl_crc_fast[which]) return ~sl_crc_instruction(which, crc, data, size);
#endif
    return ~sl_crc_plain(which, crc, data, size);
}

#endif
