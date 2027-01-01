/* The vector code of lib/sl_crc32.h against its own plain C, which is the reference: every length up to a few hundred at every alignment, pieces of a stream, and
 * input that ends just before a page that can't be read. Under ASan and UBSan, a vector that read past the end would be caught; at the page, it would crash with
 * or without them. The runtime's, which is Odin, is tested beside it, in rt/core. */
#include "../../lib/sl_crc32.h"

#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

static int failures;
static int64_t checked;

#define CHECK(what, cond)                                                                                                                                             \
    do {                                                                                                                                                              \
        if (cond) printf("ok      %s\n", what);                                                                                                                       \
        else {                                                                                                                                                        \
            printf("FAILED  %s (%s, line %d)\n", what, #cond, __LINE__);                                                                                              \
            failures++;                                                                                                                                               \
        }                                                                                                                                                             \
    } while (0)

/* One failure of each kind is said, with what it was given; counting the rest is enough. */
static int said;
#define AGREE(what, cond, ...)                                                                                                                                        \
    do {                                                                                                                                                              \
        checked++;                                                                                                                                                    \
        if (!(cond)) {                                                                                                                                                \
            failures++;                                                                                                                                               \
            if (said++ < 20) {                                                                                                                                        \
                printf("FAILED  %s: ", what);                                                                                                                         \
                printf(__VA_ARGS__);                                                                                                                                  \
                printf("\n");                                                                                                                                         \
            }                                                                                                                                                         \
        }                                                                                                                                                             \
    } while (0)

static uint64_t seed = 0x9E3779B97F4A7C15ull;
static uint32_t next_random(void) {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return (uint32_t)(seed >> 11);
}

/* A buffer that ends where a page that can't be read starts, so a read past the end is a crash. */
static unsigned char *guarded;
static size_t page;
static unsigned char *ending_at_page(size_t len) { return guarded + page - len; }

static void make_guarded(void) {
    page = (size_t)sysconf(_SC_PAGESIZE);
    guarded = mmap(NULL, 2 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (guarded == MAP_FAILED || mprotect(guarded + page, page, PROT_NONE) != 0) {
        perror("mmap");
        exit(2);
    }
}

static void crc(void) {
    const unsigned char *nine = (const unsigned char *)"123456789";
    CHECK("CRC-32 of 123456789 is CBF43926", sl_crc32(0, 0, nine, 9) == 0xCBF43926u);
    CHECK("CRC-32C of 123456789 is E3069283", sl_crc32(1, 0, nine, 9) == 0xE3069283u);
    CHECK("the plain CRC-32 agrees", ~sl_crc_plain(0, ~0u, nine, 9) == 0xCBF43926u);
    CHECK("the plain CRC-32C agrees", ~sl_crc_plain(1, ~0u, nine, 9) == 0xE3069283u);
    /* RFC 3720's: 32 bytes of zeros, of ones, counting up and counting down. */
    unsigned char rfc[32];
    memset(rfc, 0, 32);
    CHECK("CRC-32C of 32 zeros is 8A9136AA", sl_crc32(1, 0, rfc, 32) == 0x8A9136AAu);
    memset(rfc, 0xFF, 32);
    CHECK("CRC-32C of 32 0xFF is 62A8AB43", sl_crc32(1, 0, rfc, 32) == 0x62A8AB43u);
    for (int i = 0; i < 32; i++) rfc[i] = (unsigned char)i;
    CHECK("CRC-32C of 0 to 31 is 46DD794E", sl_crc32(1, 0, rfc, 32) == 0x46DD794Eu);
    for (int i = 0; i < 32; i++) rfc[i] = (unsigned char)(31 - i);
    CHECK("CRC-32C of 31 to 0 is 113FDB5C", sl_crc32(1, 0, rfc, 32) == 0x113FDB5Cu);
    static unsigned char zeros[1 << 16];
    CHECK("CRC-32 of 64 KiB of zeros is D7978EEB", sl_crc32(0, 0, zeros, sizeof zeros) == 0xD7978EEBu);

    enum { MOST = 1100 };
    static unsigned char data[MOST + 64];
    for (size_t i = 0; i < sizeof data; i++) data[i] = (unsigned char)next_random();
    const int64_t before = checked;
    for (int which = 0; which < 2; which++) {
        for (size_t len = 0; len <= MOST; len++) {
            for (size_t at = 0; at < 64; at += len < 300 ? 1 : 7) {
                const uint32_t want = ~sl_crc_plain(which, ~0u, data + at, len);
                AGREE("crc", sl_crc32(which, 0, data + at, len) == want, "which %d, len %zu, at %zu", which, len, at);
#if defined(SL_CRC_X86)
                if (which == 0 && sl_crc_fast[0] && len >= 64 && len % 16 == 0)
                    AGREE("crc folded", ~sl_crc32_folded(~0u, data + at, len) == want, "len %zu, at %zu", len, at);
                if (which == 1 && sl_crc_fast[1]) AGREE("crc32c instruction", ~sl_crc32c_instruction(~0u, data + at, len) == want, "len %zu, at %zu", len, at);
#endif
            }
            /* As a stream: cut in two anywhere, the second part continues from the first's. */
            const size_t cut = len ? next_random() % (len + 1) : 0;
            AGREE("crc in two pieces", sl_crc32(which, sl_crc32(which, 0, data, cut), data + cut, len - cut) == sl_crc32(which, 0, data, len), "which %d, len %zu, cut %zu", which, len, cut);
            memcpy(ending_at_page(len), data, len);
            AGREE("crc at the page's end", sl_crc32(which, 0, ending_at_page(len), len) == ~sl_crc_plain(which, ~0u, data, len), "which %d, len %zu", which, len);
        }
    }
    printf("ok      CRC-32 and CRC-32C agree with the tables on %lld inputs%s\n", (long long)(checked - before),
           sl_crc_fast[0] || sl_crc_fast[1] ? "" : " (this CPU has neither instruction, so only the tables were run)");
#if defined(SL_CRC_X86)
    /* So that a CPU without them can't be what made this pass. */
    unsigned a = 0, b = 0, c = 0, d = 0;
    __get_cpuid(1, &a, &b, &c, &d);
    CHECK("PCLMULQDQ is used where the CPU has it", sl_crc_fast[0] == ((c & 1u << 1) && (c & 1u << 19)));
    CHECK("SSE4.2 is used where the CPU has it", sl_crc_fast[1] == ((c & 1u << 20) != 0));
#endif
}

int main(void) {
    make_guarded();
    crc();
    printf("%lld comparisons\n", (long long)checked);
    printf("%s\n", failures ? "FAILED" : "all passed");
    return failures ? 1 : 0;
}
