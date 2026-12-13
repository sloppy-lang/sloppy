/* Random bytes from the system, SHA-1, SHA-256, SHA-384 and SHA-512 (FIPS 180-4), SHA-3 (FIPS 202), BLAKE3, HMAC with SHA-1 and SHA-2 (RFC 2104), HKDF (RFC 5869), PBKDF2
 * (RFC 8018), one-time codes (RFC 4226) and comparing secrets. No OpenSSL, and nothing here is new. */
#include "sl_crypto.h"
#include "sl_sha1.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/random.h>
#endif

/* SHA-256 has instructions of its own on x86-64 (the SHA extensions) and on ARM64 (ARMv8's, which every Apple chip has). Where they're there, that's found once,
 * at the first hash, and whole functions are compiled for them with `target`, as sl_crc32.h does, so the rest of the program needs nothing the baseline doesn't. */
#if defined(__x86_64__)
#include <cpuid.h>
#include <immintrin.h>
#define SL_SHA_X86 1
#elif defined(__aarch64__)
#include <arm_neon.h>
#if defined(__ARM_FEATURE_SHA2)
#define SL_SHA_ARM_ALWAYS 1
#elif defined(__linux__)
#include <sys/auxv.h>
#ifndef HWCAP_SHA2
#define HWCAP_SHA2 (1 << 6)
#endif
#endif
#define SL_SHA_ARM 1
#endif

SlString *sl_crypto_random(int64_t count) {
    char *bytes = sl_buf_alloc((size_t)count + 1);
    for (int64_t done = 0; done < count; done += 256) {
        /* One call gives at most 256 bytes, and it either gives them all or fails. */
        size_t part = (size_t)(count - done < 256 ? count - done : 256);
        if (getentropy(bytes + done, part) != 0) {
            sl_buf_free(bytes);
            return NULL;
        }
    }
    bytes[count] = 0;
    return sl_string_take(bytes, count);
}

static const uint32_t ROUND[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

static inline uint32_t rotate(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

/* The plain C, and the reference for the CPU's own instructions below. */
static void sha256_block_plain(uint32_t state[8], const unsigned char *block) {
    uint32_t w[64];
    for (int i = 0; i < 16; i++) w[i] = (uint32_t)block[i * 4] << 24 | (uint32_t)block[i * 4 + 1] << 16 | (uint32_t)block[i * 4 + 2] << 8 | block[i * 4 + 3];
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotate(w[i - 15], 7) ^ rotate(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = rotate(w[i - 2], 17) ^ rotate(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = state[0], b = state[1], c = state[2], d = state[3], e = state[4], f = state[5], g = state[6], h = state[7];
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = h + (rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)) + ((e & f) ^ (~e & g)) + ROUND[i] + w[i];
        uint32_t t2 = (rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
        h = g, g = f, f = e, e = d + t1, d = c, c = b, b = a, a = t1 + t2;
    }
    state[0] += a, state[1] += b, state[2] += c, state[3] += d, state[4] += e, state[5] += f, state[6] += g, state[7] += h;
}

#if defined(SL_SHA_X86)
/* Intel's SHA extensions: each `sha256rnds2` is two rounds, and `sha256msg1` and `sha256msg2` make the next four words of the schedule. The state is held as
 * ABEF and CDGH, which is what the rounds want. SSSE3 swaps each word's bytes and SSE4.1 blends the state in and out. */
__attribute__((target("sha,sse4.1"))) static void sha256_blocks_instructions(uint32_t state[8], const unsigned char *at, size_t blocks) {
    const __m128i swap = _mm_set_epi64x(0x0c0d0e0f08090a0bULL, 0x0405060700010203ULL);
    __m128i cdab = _mm_shuffle_epi32(_mm_loadu_si128((const __m128i *)state), 0xB1), efgh = _mm_shuffle_epi32(_mm_loadu_si128((const __m128i *)(state + 4)), 0x1B);
    __m128i abef = _mm_alignr_epi8(cdab, efgh, 8), cdgh = _mm_blend_epi16(efgh, cdab, 0xF0);
    for (; blocks; blocks--, at += 64) {
        const __m128i abef_before = abef, cdgh_before = cdgh;
        __m128i words[4];
        for (int i = 0; i < 4; i++) words[i] = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(at + 16 * i)), swap);
#pragma GCC unroll 16 /* so `words` stays in registers */
        for (int i = 0; i < 16; i++) {
            const __m128i k = _mm_add_epi32(words[i & 3], _mm_loadu_si128((const __m128i *)(ROUND + 4 * i)));
            cdgh = _mm_sha256rnds2_epu32(cdgh, abef, k);
            abef = _mm_sha256rnds2_epu32(abef, cdgh, _mm_shuffle_epi32(k, 0x0E));
            if (i < 12) {
                const __m128i w = _mm_add_epi32(_mm_sha256msg1_epu32(words[i & 3], words[(i + 1) & 3]), _mm_alignr_epi8(words[(i + 3) & 3], words[(i + 2) & 3], 4));
                words[i & 3] = _mm_sha256msg2_epu32(w, words[(i + 3) & 3]);
            }
        }
        abef = _mm_add_epi32(abef, abef_before);
        cdgh = _mm_add_epi32(cdgh, cdgh_before);
    }
    const __m128i feba = _mm_shuffle_epi32(abef, 0x1B), dchg = _mm_shuffle_epi32(cdgh, 0xB1);
    _mm_storeu_si128((__m128i *)state, _mm_blend_epi16(feba, dchg, 0xF0));
    _mm_storeu_si128((__m128i *)(state + 4), _mm_alignr_epi8(dchg, feba, 8));
}
#elif defined(SL_SHA_ARM)
#if defined(SL_SHA_ARM_ALWAYS)
#define SL_SHA_TARGET
#else
#define SL_SHA_TARGET __attribute__((target("+sha2")))
#endif
/* ARMv8's: `sha256h` and `sha256h2` are four rounds on the two halves of the state, and `sha256su0` and `sha256su1` make the next four words of the schedule. */
SL_SHA_TARGET static void sha256_blocks_instructions(uint32_t state[8], const unsigned char *at, size_t blocks) {
    uint32x4_t abcd = vld1q_u32(state), efgh = vld1q_u32(state + 4);
    for (; blocks; blocks--, at += 64) {
        const uint32x4_t abcd_before = abcd, efgh_before = efgh;
        uint32x4_t words[4];
        for (int i = 0; i < 4; i++) words[i] = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(at + 16 * i)));
#pragma GCC unroll 16 /* so `words` stays in registers */
        for (int i = 0; i < 16; i++) {
            const uint32x4_t k = vaddq_u32(words[i & 3], vld1q_u32(ROUND + 4 * i)), was = abcd;
            abcd = vsha256hq_u32(abcd, efgh, k);
            efgh = vsha256h2q_u32(efgh, was, k);
            if (i < 12) words[i & 3] = vsha256su1q_u32(vsha256su0q_u32(words[i & 3], words[(i + 1) & 3]), words[(i + 2) & 3], words[(i + 3) & 3]);
        }
        abcd = vaddq_u32(abcd, abcd_before);
        efgh = vaddq_u32(efgh, efgh_before);
    }
    vst1q_u32(state, abcd);
    vst1q_u32(state + 4, efgh);
}
#endif

/* -1 until it's known whether this CPU has the instructions, then 0 or 1. Any thread may find out, as they'd all find the same. */
static int sha256_has_instructions = -1;

static bool sha256_instructions_here(void) {
    int has = __atomic_load_n(&sha256_has_instructions, __ATOMIC_RELAXED);
    if (has >= 0) return has;
    has = 0;
#if defined(SL_SHA_X86)
    unsigned a, b, c, d;
    if (__get_cpuid(1, &a, &b, &c, &d) && (c & 1u << 9) && (c & 1u << 19) && __get_cpuid_count(7, 0, &a, &b, &c, &d)) has = (b & 1u << 29) != 0; /* SSSE3, SSE4.1, SHA */
#elif defined(SL_SHA_ARM_ALWAYS)
    has = 1;
#elif defined(SL_SHA_ARM) && defined(__linux__)
    has = (getauxval(AT_HWCAP) & HWCAP_SHA2) != 0;
#endif
    __atomic_store_n(&sha256_has_instructions, has, __ATOMIC_RELAXED);
    return has;
}

static void sha256_blocks(uint32_t state[8], const unsigned char *at, size_t blocks) {
#if defined(SL_SHA_X86) || defined(SL_SHA_ARM)
    if (sha256_instructions_here()) {
        sha256_blocks_instructions(state, at, blocks);
        return;
    }
#endif
    for (; blocks; blocks--, at += 64) sha256_block_plain(state, at);
}

static void sha256_block(uint32_t state[8], const unsigned char *block) { sha256_blocks(state, block, 1); }

/* `head`, if given, is a whole block hashed before the rest, so HMAC can put its key in front of a message without copying it.
   Always inline, so `sl_crypto_sha256` stays the code it was before `head` existed, and a program that only hashes pays nothing for HMAC. */
__attribute__((always_inline)) static inline void sha256(const unsigned char *head, const unsigned char *at, int64_t len, unsigned char digest[32]) {
    uint32_t state[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    if (head) sha256_block(state, head);
    sha256_blocks(state, at, (size_t)(len / 64));
    at += len / 64 * 64;
    const int64_t left = len % 64;
    /* The rest, a 1 bit, and the length in bits at the very end, taking one more block if it doesn't fit. */
    unsigned char last[128] = {0};
    if (left > 0) memcpy(last, at, (size_t)left);
    last[left] = 0x80;
    int size = left < 56 ? 64 : 128;
    uint64_t bits = ((uint64_t)len + (head ? 64 : 0)) * 8;
    for (int i = 0; i < 8; i++) last[size - 1 - i] = (unsigned char)(bits >> (i * 8));
    sha256_blocks(state, last, (size_t)size / 64);
    for (int i = 0; i < 32; i++) digest[i] = (unsigned char)(state[i / 4] >> (24 - i % 4 * 8));
}

SlString *sl_crypto_sha256(const SlString *data) {
    unsigned char digest[32];
    sha256(NULL, (const unsigned char *)data->bytes, data->len, digest);
    return sl_string_copy((const char *)digest, 32);
}

/* RFC 2104: a key longer than a block is replaced by its hash, a shorter one is padded with zeros, and the hash is taken twice, with the key in front each time. */
static void hmac_sha256(const unsigned char *key, int64_t key_len, const unsigned char *message, int64_t len, unsigned char tag[32]) {
    unsigned char pad[64] = {0}, inner[32];
    if (key_len > 64) sha256(NULL, key, key_len, pad);
    else if (key_len > 0) memcpy(pad, key, (size_t)key_len);
    /* A byte at a time: as vectors, these two would leave their constants in every program that imports this, whether or not it calls it. */
#pragma clang loop vectorize(disable) unroll(disable)
    for (int i = 0; i < 64; i++) pad[i] ^= 0x36;
    sha256(pad, message, len, inner);
#pragma clang loop vectorize(disable) unroll(disable)
    for (int i = 0; i < 64; i++) pad[i] ^= 0x36 ^ 0x5c;
    sha256(pad, inner, 32, tag);
}

SlString *sl_crypto_hmac_sha256(const SlString *key, const SlString *message) {
    unsigned char tag[32];
    hmac_sha256((const unsigned char *)key->bytes, key->len, (const unsigned char *)message->bytes, message->len, tag);
    return sl_string_copy((const char *)tag, 32);
}

/* RFC 5869: the key is HMAC'd under the salt, which an empty one does as 32 zeros would, and that is the key for each block of the output, which is the block before
 * it, `info` and the block's number from 1. The caller has checked that `length` is from 0 to 255 blocks. */
SlString *sl_crypto_hkdf_sha256(const SlString *key, const SlString *salt, const SlString *info, int64_t length) {
    unsigned char prk[32], block[32];
    hmac_sha256((const unsigned char *)salt->bytes, salt->len, (const unsigned char *)key->bytes, key->len, prk);
    unsigned char *input = malloc((size_t)(32 + info->len + 1));
    char *out = sl_buf_alloc((size_t)length + 1);
    if (!input) abort();
    for (int64_t done = 0, n = 1; done < length; done += 32, n++) {
        int64_t at = 0;
        if (n > 1) memcpy(input, block, 32), at = 32;
        memcpy(input + at, info->bytes, (size_t)info->len);
        input[at + info->len] = (unsigned char)n;
        hmac_sha256(prk, 32, input, at + info->len + 1, block);
        memcpy(out + done, block, (size_t)(length - done < 32 ? length - done : 32));
    }
    free(input);
    out[length] = 0;
    return sl_string_take(out, length);
}

/* Compares every byte whatever it finds; `volatile` keeps the compiler from stopping at the first difference. The lengths aren't secret. */
bool sl_crypto_equal(const SlString *a, const SlString *b) {
    if (a->len != b->len) return false;
    volatile unsigned char differs = 0;
    for (int64_t i = 0; i < a->len; i++) differs |= (unsigned char)a->bytes[i] ^ (unsigned char)b->bytes[i];
    return differs == 0;
}

/* SHA-512 and SHA-384 (FIPS 180-4), which are one function from two starting points, with SHA-384 keeping the first 48 bytes. */
static const uint64_t ROUND512[80] = {
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc, 0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2, 0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65, 0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4, 0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df, 0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30, 0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8, 0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec, 0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178, 0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c, 0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
};

static inline uint64_t rotate64(uint64_t x, int n) { return (x >> n) | (x << (64 - n)); }

static void sha512_block(uint64_t state[8], const unsigned char *block) {
    uint64_t w[80];
    for (int i = 0; i < 16; i++) {
        uint64_t word = 0;
        for (int j = 0; j < 8; j++) word = word << 8 | block[i * 8 + j];
        w[i] = word;
    }
    for (int i = 16; i < 80; i++) {
        uint64_t s0 = rotate64(w[i - 15], 1) ^ rotate64(w[i - 15], 8) ^ (w[i - 15] >> 7);
        uint64_t s1 = rotate64(w[i - 2], 19) ^ rotate64(w[i - 2], 61) ^ (w[i - 2] >> 6);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint64_t a = state[0], b = state[1], c = state[2], d = state[3], e = state[4], f = state[5], g = state[6], h = state[7];
    for (int i = 0; i < 80; i++) {
        uint64_t t1 = h + (rotate64(e, 14) ^ rotate64(e, 18) ^ rotate64(e, 41)) + ((e & f) ^ (~e & g)) + ROUND512[i] + w[i];
        uint64_t t2 = (rotate64(a, 28) ^ rotate64(a, 34) ^ rotate64(a, 39)) + ((a & b) ^ (a & c) ^ (b & c));
        h = g, g = f, f = e, e = d + t1, d = c, c = b, b = a, a = t1 + t2;
    }
    state[0] += a, state[1] += b, state[2] += c, state[3] += d, state[4] += e, state[5] += f, state[6] += g, state[7] += h;
}

/* A hash by what sets it apart, for what's the same over any of them: HMAC, PBKDF2 and one-time codes. Each is eight words, a sixteenth of a block each, mixed
 * with one block at a time. `sl_crypto_sha256` and `sl_crypto_hmac_sha256` don't come through here, so a program with only those links none of this. */
typedef union {
    uint32_t narrow[8];
    uint64_t wide[8];
} State;

typedef struct {
    int block, size; /* the bytes in a block, and in a digest */
    const void *start;
    void (*mix)(State *state, const unsigned char *block);
} Hash;

static void mix_sha1(State *state, const unsigned char *block) { sl_sha1_block(state->narrow, block); }
static void mix_sha256(State *state, const unsigned char *block) { sha256_block(state->narrow, block); }
static void mix_sha512(State *state, const unsigned char *block) { sha512_block(state->wide, block); }

static const uint32_t START1[8] = {0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0};
static const uint32_t START256[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
static const uint64_t START384[8] = {0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939, 0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4};
static const uint64_t START512[8] = {0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179};

static const Hash SHA1 = {64, 20, START1, mix_sha1};
static const Hash SHA256 = {64, 32, START256, mix_sha256};
static const Hash SHA384 = {128, 48, START384, mix_sha512};
static const Hash SHA512 = {128, 64, START512, mix_sha512};

/* By its number in lib/crypto.slop's `Hash.code`. */
static const Hash *hash_of(int64_t code) {
    switch (code) {
    case 0: return &SHA1;
    case 1: return &SHA256;
    case 2: return &SHA384;
    default: return &SHA512;
    }
}

static void start(const Hash *hash, State *state) { memcpy(state, hash->start, (size_t)hash->block / 2); }

/* The rest of a message into `state`, and its digest: whole blocks, then what's left with a 1 bit and the length in bits at the very end, in one more block if that
 * doesn't fit. `before` is the bytes `state` has already had, which the length counts too. A block of 128 bytes ends with 16 for the length, and the first 8 stay 0. */
static void finish(const Hash *hash, State *state, const unsigned char *at, int64_t len, int64_t before, unsigned char *digest) {
    const int block = hash->block;
    int64_t left = len;
    for (; left >= block; at += block, left -= block) hash->mix(state, at);
    unsigned char last[256] = {0};
    if (left > 0) memcpy(last, at, (size_t)left);
    last[left] = 0x80;
    const int size = left < block - block / 8 ? block : 2 * block;
    const uint64_t bits = ((uint64_t)len + (uint64_t)before) * 8;
    for (int i = 0; i < 8; i++) last[size - 1 - i] = (unsigned char)(bits >> (i * 8));
    hash->mix(state, last);
    if (size > block) hash->mix(state, last + block);
    for (int i = 0; i < hash->size; i++) {
        digest[i] = block == 64 ? (unsigned char)(state->narrow[i / 4] >> (24 - i % 4 * 8)) : (unsigned char)(state->wide[i / 8] >> (56 - i % 8 * 8));
    }
}

static SlString *digest_of(const Hash *hash, const SlString *data) {
    unsigned char digest[64];
    State state;
    start(hash, &state);
    finish(hash, &state, (const unsigned char *)data->bytes, data->len, 0, digest);
    return sl_string_copy((const char *)digest, hash->size);
}

SlString *sl_crypto_sha1(const SlString *data) { return digest_of(&SHA1, data); }
SlString *sl_crypto_sha384(const SlString *data) { return digest_of(&SHA384, data); }
SlString *sl_crypto_sha512(const SlString *data) { return digest_of(&SHA512, data); }

/* A key as HMAC uses it (RFC 2104): the hash's state after the key's block, for the inner hash and for the outer one. A key is mixed in once, however many tags are
 * made with it, which is what PBKDF2 does thousands of times. */
typedef struct {
    State inner, outer;
} Keyed;

static void hmac_key(const Hash *hash, const unsigned char *key, int64_t key_len, Keyed *keyed) {
    unsigned char pad[128] = {0};
    if (key_len > hash->block) {
        State state;
        start(hash, &state);
        finish(hash, &state, key, key_len, 0, pad);
    } else if (key_len > 0) {
        memcpy(pad, key, (size_t)key_len);
    }
    /* A byte at a time, as in `hmac_sha256`: a vector's constants would stay in every program that imports this. */
#pragma clang loop vectorize(disable) unroll(disable)
    for (int i = 0; i < hash->block; i++) pad[i] ^= 0x36;
    start(hash, &keyed->inner);
    hash->mix(&keyed->inner, pad);
#pragma clang loop vectorize(disable) unroll(disable)
    for (int i = 0; i < hash->block; i++) pad[i] ^= 0x36 ^ 0x5c;
    start(hash, &keyed->outer);
    hash->mix(&keyed->outer, pad);
}

/* `tag` can be `message`, which has been read by the time anything is written. */
static void hmac_tag(const Hash *hash, const Keyed *keyed, const unsigned char *message, int64_t len, unsigned char *tag) {
    unsigned char inner[64];
    State state = keyed->inner;
    finish(hash, &state, message, len, hash->block, inner);
    state = keyed->outer;
    finish(hash, &state, inner, hash->size, hash->block, tag);
}

SlString *sl_crypto_hmac(int64_t code, const SlString *key, const SlString *message) {
    const Hash *hash = hash_of(code);
    Keyed keyed;
    unsigned char tag[64];
    hmac_key(hash, (const unsigned char *)key->bytes, key->len, &keyed);
    hmac_tag(hash, &keyed, (const unsigned char *)message->bytes, message->len, tag);
    return sl_string_copy((const char *)tag, hash->size);
}

/* BLAKE3 and SHA-3, taken a piece at a time. Their hashings start with this where `Hashing` has NULL, and only their own `new` sets it, so a program that never
 * makes one links none of their code. */
typedef struct Other {
    void (*add)(void *h, const unsigned char *at, int64_t len);
    SlString *(*finish)(void *h);
    size_t size; /* of the whole hashing */
} Other;

static const Other *other_of(void *handle) { return *(const Other *const *)handle; }

/* A hash or an HMAC taken a piece at a time: the state after every whole block so far, and what's come since that isn't a block yet. For an HMAC, `state` started
 * from the key's inner block and `outer` is kept for the end. */
typedef struct {
    const Other *other; /* NULL */
    const Hash *hash;
    State state, outer;
    bool keyed;
    int held_len;
    uint64_t mixed; /* the bytes `state` has had, the key's block among them */
    unsigned char held[128];
} Hashing;

void *sl_crypto_hashing_new(int64_t code, const SlString *key, bool keyed) {
    Hashing *h = calloc(1, sizeof *h);
    if (!h) abort();
    h->hash = hash_of(code);
    h->keyed = keyed;
    if (keyed) {
        Keyed pair;
        hmac_key(h->hash, (const unsigned char *)key->bytes, key->len, &pair);
        h->state = pair.inner;
        h->outer = pair.outer;
        h->mixed = (uint64_t)h->hash->block;
    } else {
        start(h->hash, &h->state);
    }
    return h;
}

/* It can hold a key's two states, so it's wiped as what PBKDF2 makes is. */
void sl_crypto_hashing_free(void *handle) {
    const size_t size = other_of(handle) ? other_of(handle)->size : sizeof(Hashing);
    volatile unsigned char *wiped = handle;
    for (size_t i = 0; i < size; i++) wiped[i] = 0;
    free(handle);
}

static void hashing_add(Hashing *h, const unsigned char *at, int64_t left) {
    if (h->other) {
        h->other->add(h, at, left);
        return;
    }
    const int block = h->hash->block;
    /* What was held is filled up to a block first, and only then does anything go in straight from `at`. */
    if (h->held_len > 0) {
        const int64_t fits = block - h->held_len;
        const int64_t taken = left < fits ? left : fits;
        memcpy(h->held + h->held_len, at, (size_t)taken);
        h->held_len += (int)taken;
        at += taken;
        left -= taken;
        if (h->held_len < block) return;
        h->hash->mix(&h->state, h->held);
        h->mixed += (uint64_t)block;
        h->held_len = 0;
    }
    for (; left >= block; at += block, left -= block) {
        h->hash->mix(&h->state, at);
        h->mixed += (uint64_t)block;
    }
    if (left > 0) memcpy(h->held, at, (size_t)left);
    h->held_len = (int)left;
}

void sl_crypto_hashing_add(void *handle, const SlString *data) { hashing_add(handle, (const unsigned char *)data->bytes, data->len); }

/* The digest of everything added, or the tag. The state is used up, and crypto.slop lets nothing more be added. */
SlString *sl_crypto_hashing_finish(void *handle) {
    Hashing *h = handle;
    if (h->other) return h->other->finish(h);
    unsigned char digest[64];
    finish(h->hash, &h->state, h->held, h->held_len, (int64_t)h->mixed, digest);
    if (h->keyed) finish(h->hash, &h->outer, digest, h->hash->size, h->hash->block, digest);
    return sl_string_copy((const char *)digest, h->hash->size);
}

/* SHA3-256 and SHA3-512 (FIPS 202): Keccak-f[1600] as a sponge. Each block of `rate` bytes is XORed into the state's first lanes, little-endian, and the state is
 * permuted. The end is padded with 0x06 and 0x80, and the digest is the first lanes again. */
typedef struct {
    const Other *other;
    uint64_t lanes[25];
    int rate, size, held; /* the bytes in a block and in a digest, and how far into a block what's been added reaches */
} Sha3;

static void keccak(uint64_t a[25]) {
    static const uint64_t ROUNDS[24] = {
        0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000, 0x000000000000808b, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a, 0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800a, 0x800000008000000a, 0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    };
    static const uint8_t TURN[24] = {1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44};
    static const uint8_t TO[24] = {10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1};
    for (int round = 0; round < 24; round++) {
        uint64_t c[5];
        for (int x = 0; x < 5; x++) c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20];
        for (int x = 0; x < 5; x++) {
            const uint64_t d = c[(x + 4) % 5] ^ rotate64(c[(x + 1) % 5], 63);
            for (int y = 0; y < 25; y += 5) a[y + x] ^= d;
        }
        uint64_t moving = a[1];
        for (int i = 0; i < 24; i++) {
            const uint64_t next = a[TO[i]];
            a[TO[i]] = rotate64(moving, 64 - TURN[i]);
            moving = next;
        }
        for (int y = 0; y < 25; y += 5) {
            const uint64_t row[5] = {a[y], a[y + 1], a[y + 2], a[y + 3], a[y + 4]};
            for (int x = 0; x < 5; x++) a[y + x] = row[x] ^ (~row[(x + 1) % 5] & row[(x + 2) % 5]);
        }
        a[0] ^= ROUNDS[round];
    }
}

static void sha3_add(void *handle, const unsigned char *at, int64_t left) {
    Sha3 *s = handle;
    while (left > 0) {
        if (s->held == 0 && left >= s->rate) {
            for (int i = 0; i < s->rate / 8; i++) {
                uint64_t lane = 0;
                for (int j = 7; j >= 0; j--) lane = lane << 8 | at[i * 8 + j];
                s->lanes[i] ^= lane;
            }
            keccak(s->lanes);
            at += s->rate;
            left -= s->rate;
            continue;
        }
        s->lanes[s->held / 8] ^= (uint64_t)*at++ << (s->held % 8 * 8);
        left--;
        if (++s->held == s->rate) {
            keccak(s->lanes);
            s->held = 0;
        }
    }
}

static void sha3_end(Sha3 *s, unsigned char *digest) {
    s->lanes[s->held / 8] ^= (uint64_t)0x06 << (s->held % 8 * 8);
    s->lanes[(s->rate - 1) / 8] ^= (uint64_t)0x80 << ((s->rate - 1) % 8 * 8);
    keccak(s->lanes);
    for (int i = 0; i < s->size; i++) digest[i] = (unsigned char)(s->lanes[i / 8] >> (i % 8 * 8));
}

static SlString *sha3_finish(void *handle) {
    Sha3 *s = handle;
    unsigned char digest[64];
    sha3_end(s, digest);
    return sl_string_copy((const char *)digest, s->size);
}

static const Other SHA3 = {sha3_add, sha3_finish, sizeof(Sha3)};

static void sha3_start(Sha3 *s, int64_t size) {
    memset(s, 0, sizeof *s);
    s->other = &SHA3;
    s->size = (int)size;
    s->rate = 200 - 2 * (int)size;
}

SlString *sl_crypto_sha3(const SlString *data, int64_t size) {
    Sha3 s;
    unsigned char digest[64];
    sha3_start(&s, size);
    sha3_add(&s, (const unsigned char *)data->bytes, data->len);
    sha3_end(&s, digest);
    return sl_string_copy((const char *)digest, size);
}

void *sl_crypto_sha3_hashing(int64_t size) {
    Sha3 *s = malloc(sizeof *s);
    if (!s) abort();
    sha3_start(s, size);
    return s;
}

/* BLAKE3, as its paper and reference implementation have it, a word at a time with no vector instructions. The input is cut into chunks of 1024 bytes, each
 * chunk's blocks of 64 are compressed in a chain, and each pair of chunks, then each pair of those, is a parent node, up to the root, which gives the digest. */
enum { B3_CHUNK_START = 1, B3_CHUNK_END = 2, B3_PARENT = 4, B3_ROOT = 8 };

typedef struct {
    const Other *other;
    uint32_t cv[8]; /* the chaining value of the chunk being added to */
    uint64_t chunk; /* which chunk that is, from 0 */
    unsigned char block[64];
    int block_len, blocks; /* the bytes in `block`, and the blocks of this chunk compressed before it */
    int stack_len;
    uint32_t stack[54][8]; /* the chaining values of whole subtrees to the left, one for each bit set in the count of chunks so far */
} Blake3;

static inline uint32_t rotate_right(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

static void blake3_g(uint32_t s[16], int a, int b, int c, int d, uint32_t x, uint32_t y) {
    s[a] += s[b] + x;
    s[d] = rotate_right(s[d] ^ s[a], 16);
    s[c] += s[d];
    s[b] = rotate_right(s[b] ^ s[c], 12);
    s[a] += s[b] + y;
    s[d] = rotate_right(s[d] ^ s[a], 8);
    s[c] += s[d];
    s[b] = rotate_right(s[b] ^ s[c], 7);
}

/* The first eight words of the compression of `block` under `cv`, which is all anything here uses. `out` can be `cv`. */
static void blake3_compress(const uint32_t cv[8], const unsigned char block[64], uint64_t counter, uint32_t len, uint32_t flags, uint32_t out[8]) {
    static const uint8_t ORDER[7][16] = {
        {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}, {2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8},
        {3, 4, 10, 12, 13, 2, 7, 14, 6, 5, 9, 0, 11, 15, 8, 1}, {10, 7, 12, 9, 14, 3, 13, 15, 4, 0, 11, 2, 5, 8, 1, 6},
        {12, 13, 9, 11, 15, 10, 14, 8, 7, 2, 5, 3, 0, 1, 6, 4}, {9, 14, 11, 5, 8, 12, 15, 1, 13, 3, 0, 10, 2, 6, 4, 7},
        {11, 15, 5, 0, 1, 9, 8, 6, 14, 10, 2, 12, 3, 4, 7, 13},
    };
    uint32_t m[16], s[16];
    for (int i = 0; i < 16; i++) m[i] = (uint32_t)block[i * 4] | (uint32_t)block[i * 4 + 1] << 8 | (uint32_t)block[i * 4 + 2] << 16 | (uint32_t)block[i * 4 + 3] << 24;
    for (int i = 0; i < 8; i++) s[i] = cv[i];
    for (int i = 0; i < 4; i++) s[8 + i] = START256[i];
    s[12] = (uint32_t)counter, s[13] = (uint32_t)(counter >> 32), s[14] = len, s[15] = flags;
    for (int r = 0; r < 7; r++) {
        const uint8_t *o = ORDER[r];
        blake3_g(s, 0, 4, 8, 12, m[o[0]], m[o[1]]);
        blake3_g(s, 1, 5, 9, 13, m[o[2]], m[o[3]]);
        blake3_g(s, 2, 6, 10, 14, m[o[4]], m[o[5]]);
        blake3_g(s, 3, 7, 11, 15, m[o[6]], m[o[7]]);
        blake3_g(s, 0, 5, 10, 15, m[o[8]], m[o[9]]);
        blake3_g(s, 1, 6, 11, 12, m[o[10]], m[o[11]]);
        blake3_g(s, 2, 7, 8, 13, m[o[12]], m[o[13]]);
        blake3_g(s, 3, 4, 9, 14, m[o[14]], m[o[15]]);
    }
    for (int i = 0; i < 8; i++) out[i] = s[i] ^ s[i + 8];
}

static void blake3_parent(const uint32_t left[8], const uint32_t right[8], uint32_t flags, uint32_t out[8]) {
    unsigned char block[64];
    for (int i = 0; i < 8; i++) {
        for (int j = 0; j < 4; j++) {
            block[i * 4 + j] = (unsigned char)(left[i] >> (j * 8));
            block[32 + i * 4 + j] = (unsigned char)(right[i] >> (j * 8));
        }
    }
    blake3_compress(START256, block, 0, 64, B3_PARENT | flags, out);
}

static void blake3_add(void *handle, const unsigned char *at, int64_t left) {
    Blake3 *b = handle;
    while (left > 0) {
        /* A chunk is only closed once more comes after it, as the last one is the root if it's the only one. */
        if (b->blocks * 64 + b->block_len == 1024) {
            uint32_t cv[8];
            blake3_compress(b->cv, b->block, b->chunk, 64, B3_CHUNK_END | (b->blocks == 0 ? B3_CHUNK_START : 0), cv);
            uint64_t chunks = ++b->chunk;
            for (; (chunks & 1) == 0; chunks >>= 1) blake3_parent(b->stack[--b->stack_len], cv, 0, cv);
            memcpy(b->stack[b->stack_len++], cv, sizeof cv);
            memcpy(b->cv, START256, sizeof b->cv);
            b->blocks = b->block_len = 0;
        }
        if (b->block_len == 64) {
            blake3_compress(b->cv, b->block, b->chunk, 64, b->blocks == 0 ? B3_CHUNK_START : 0, b->cv);
            b->blocks++;
            b->block_len = 0;
        }
        const int64_t room = 64 - b->block_len, taken = left < room ? left : room;
        memcpy(b->block + b->block_len, at, (size_t)taken);
        b->block_len += (int)taken;
        at += taken;
        left -= taken;
    }
}

static void blake3_end(Blake3 *b, unsigned char digest[32]) {
    uint32_t out[8];
    memset(b->block + b->block_len, 0, (size_t)(64 - b->block_len));
    const uint32_t chunk_flags = B3_CHUNK_END | (b->blocks == 0 ? B3_CHUNK_START : 0);
    if (b->stack_len == 0) {
        blake3_compress(b->cv, b->block, b->chunk, (uint32_t)b->block_len, chunk_flags | B3_ROOT, out);
    } else {
        blake3_compress(b->cv, b->block, b->chunk, (uint32_t)b->block_len, chunk_flags, out);
        for (int i = b->stack_len - 1; i >= 0; i--) blake3_parent(b->stack[i], out, i == 0 ? B3_ROOT : 0, out);
    }
    for (int i = 0; i < 32; i++) digest[i] = (unsigned char)(out[i / 4] >> (i % 4 * 8));
}

static SlString *blake3_finish(void *handle) {
    unsigned char digest[32];
    blake3_end(handle, digest);
    return sl_string_copy((const char *)digest, 32);
}

static const Other BLAKE3 = {blake3_add, blake3_finish, sizeof(Blake3)};

static void blake3_start(Blake3 *b) {
    b->other = &BLAKE3;
    memcpy(b->cv, START256, sizeof b->cv);
    b->chunk = 0;
    b->block_len = b->blocks = b->stack_len = 0;
}

SlString *sl_crypto_blake3(const SlString *data) {
    Blake3 b;
    unsigned char digest[32];
    blake3_start(&b);
    blake3_add(&b, (const unsigned char *)data->bytes, data->len);
    blake3_end(&b, digest);
    return sl_string_copy((const char *)digest, 32);
}

void *sl_crypto_blake3_hashing(void) {
    Blake3 *b = malloc(sizeof *b);
    if (!b) abort();
    blake3_start(b);
    return b;
}

/* A file being hashed: opened once, so a file renamed over it while it's hashed doesn't mix two files' bytes, with what it held when it was opened, and where
 * each run is read to. `error` is the system's errno for whatever went wrong, or -1 for something that isn't a regular file. */
typedef struct {
    int fd, error;
    int64_t size;
    unsigned char *run;
} HashedFile;

#define HASHED_RUN 1048576

void *sl_crypto_file_new(void) {
    HashedFile *f = calloc(1, sizeof *f);
    if (!f) abort();
    f->fd = -1;
    return f;
}

/* On the blocking pool, as opening can wait on a disk: whether it opened, with `error` saying why not. */
bool sl_crypto_file_open(void *handle, const SlString *path) {
    HashedFile *f = handle;
    SL_TEST_READS(path);
    /* Not blocking, so a FIFO with nobody writing to it doesn't hold this forever. It's refused below. */
    f->fd = strlen(path->bytes) == (size_t)path->len ? open(path->bytes, O_RDONLY | O_CLOEXEC | O_NONBLOCK) : -1;
    struct stat found;
    if (f->fd < 0) {
        f->error = strlen(path->bytes) == (size_t)path->len ? errno : EINVAL;
    } else if (fstat(f->fd, &found) != 0) {
        f->error = errno;
    } else if (!S_ISREG(found.st_mode)) {
        f->error = -1;
    } else {
        f->size = (int64_t)found.st_size;
    }
    return f->error == 0;
}

void sl_crypto_file_free(void *handle) {
    HashedFile *f = handle;
    if (f->fd >= 0) close(f->fd);
    free(f->run);
    free(f);
}

SlString *sl_crypto_file_error(void *handle) {
    const HashedFile *f = handle;
    const char *why = f->error == 0 ? "" : f->error < 0 ? "what's there isn't a file" : strerror(f->error);
    return sl_string_copy(why, (int64_t)strlen(why));
}

int64_t sl_crypto_file_size(void *handle) { return ((HashedFile *)handle)->size; }

/* On the blocking pool: up to `most` bytes from `at`, at most a run's worth, into `hashing`. How many there were, 0 at the file's end, or -1 having kept why. It
 * touches no object of the program's, only C's own memory, as the pool requires. */
int64_t sl_crypto_file_hash(void *handle, void *hashing, int64_t at, int64_t most) {
    HashedFile *f = handle;
    if (!f->run) f->run = malloc(HASHED_RUN);
    if (!f->run) abort();
    const size_t want = (size_t)(most < HASHED_RUN ? most : HASHED_RUN);
    for (;;) {
        const ssize_t got = pread(f->fd, f->run, want, (off_t)at);
        if (got < 0 && errno == EINTR) continue;
        if (got < 0) {
            f->error = errno;
            return -1;
        }
        hashing_add(hashing, f->run, (int64_t)got);
        return (int64_t)got;
    }
}

/* RFC 4226: the counter as 8 bytes, its HMAC, 31 bits of that from where the tag's last 4 bits say, and their last `digits` decimal digits, which the caller
 * has checked is from 6 to 8. */
SlString *sl_crypto_hotp(int64_t code, const SlString *key, int64_t counter, int64_t digits) {
    const Hash *hash = hash_of(code);
    Keyed keyed;
    unsigned char moving[8], tag[64];
    for (int i = 0; i < 8; i++) moving[i] = (unsigned char)((uint64_t)counter >> (56 - i * 8));
    hmac_key(hash, (const unsigned char *)key->bytes, key->len, &keyed);
    hmac_tag(hash, &keyed, moving, 8, tag);
    const unsigned char *at = tag + (tag[hash->size - 1] & 15);
    uint32_t number = (uint32_t)(at[0] & 0x7f) << 24 | (uint32_t)at[1] << 16 | (uint32_t)at[2] << 8 | at[3];
    uint32_t modulus = 1;
    for (int64_t i = 0; i < digits; i++) modulus *= 10;
    number %= modulus;
    char text[9];
    for (int64_t i = digits - 1; i >= 0; i--, number /= 10) text[i] = (char)('0' + number % 10);
    return sl_string_copy(text, digits);
}

/* What PBKDF2 makes, held outside the language's memory while it's made, as that's on another thread. */
typedef struct {
    unsigned char *bytes;
    int64_t size;
} Derived;

void *sl_crypto_derived_new(int64_t size) {
    Derived *derived = calloc(1, sizeof *derived);
    if (!derived || !(derived->bytes = calloc(1, (size_t)size + 1))) abort();
    derived->size = size;
    return derived;
}

void sl_crypto_derived_free(void *handle) {
    Derived *derived = handle;
    volatile unsigned char *wiped = derived->bytes;
    for (int64_t i = 0; i < derived->size; i++) wiped[i] = 0;
    free(derived->bytes);
    free(derived);
}

SlString *sl_crypto_derived_bytes(void *handle) {
    Derived *derived = handle;
    return sl_string_copy((const char *)derived->bytes, derived->size);
}

/* RFC 8018's PBKDF2 with HMAC: each block of the output is the HMAC, under the password, of the salt and the block's number from 1, XORed with the HMAC of that, and of
 * that, `iterations` times in all. The caller has checked that there's at least one. */
void sl_crypto_pbkdf2(void *handle, int64_t code, const SlString *password, const SlString *salt, int64_t iterations) {
    Derived *derived = handle;
    const Hash *hash = hash_of(code);
    Keyed keyed;
    hmac_key(hash, (const unsigned char *)password->bytes, password->len, &keyed);
    unsigned char *first = malloc((size_t)salt->len + 4);
    if (!first) abort();
    memcpy(first, salt->bytes, (size_t)salt->len);
    for (int64_t done = 0, n = 1; done < derived->size; done += hash->size, n++) {
        unsigned char link[64], sum[64];
        for (int i = 0; i < 4; i++) first[salt->len + i] = (unsigned char)((uint64_t)n >> (24 - i * 8));
        hmac_tag(hash, &keyed, first, salt->len + 4, link);
        memcpy(sum, link, (size_t)hash->size);
        for (int64_t i = 1; i < iterations; i++) {
            hmac_tag(hash, &keyed, link, hash->size, link);
            for (int j = 0; j < hash->size; j++) sum[j] ^= link[j];
        }
        memcpy(derived->bytes + done, sum, (size_t)(derived->size - done < hash->size ? derived->size - done : hash->size));
    }
    free(first);
}
