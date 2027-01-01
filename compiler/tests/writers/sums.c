// Link the functions in sums.txt. Put the first and last bytes up
// against inaccessible pages and compare each result with a scalar loop.
#define _GNU_SOURCE
#include <assert.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#ifdef NDEBUG
#error This check needs assertions
#endif

typedef uint64_t Word;
extern Word lab_fn_0_pnn_i(Word, Word, Word);
extern void lab_fn_1_pnniip_v(Word, Word, Word, Word, Word, Word *);
extern void lab_fn_2_pnniip_v(Word, Word, Word, Word, Word, Word *);
extern Word lab_fn_3_pnn_i(Word, Word, Word);
extern Word lab_fn_4_pnnf_i(Word, Word, Word, double);

static void check(const uint8_t *bytes, Word length, Word start, Word end, Word initial) {
    Word sum = 0, signed_sum = 0, a = initial, b = ~initial, weight = a, total = b;
    for (Word i = 0; i < length; ++i) {
        sum += bytes[i];
        signed_sum += (int8_t)bytes[i];
        a = (uint32_t)(a + bytes[i]);
        b = (uint32_t)(b + a);
        total = (uint32_t)(total + weight * bytes[i]);
        weight = (uint32_t)(weight - 7);
    }
    const Word base = (Word)bytes - start, limit = end - 16;
    Word out[2];
    assert(lab_fn_0_pnn_i(base, start, limit) == sum);
    lab_fn_1_pnniip_v(base, start, limit, initial, ~initial, out);
    assert(out[0] == a && out[1] == b);
    lab_fn_2_pnniip_v(base - 3, start, limit, initial, ~initial, out);
    assert(out[0] == weight && out[1] == total);
    assert(lab_fn_3_pnn_i(base, start, limit) == signed_sum);
    double f = -123.25;
    Word bits;
    memcpy(&bits, &f, sizeof bits);
    assert(lab_fn_4_pnnf_i(base, start, limit, f) == (bits ^ sum));
}

int main(void) {
    const size_t page = sysconf(_SC_PAGESIZE);
    uint8_t *p = mmap(NULL, 3 * page, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(p != MAP_FAILED);
    assert(!mprotect(p + page, page, PROT_READ | PROT_WRITE));
    for (size_t i = 0; i < page; ++i) p[page + i] = 255 - 73 * i;
    assert(!mprotect(p + page, page, PROT_READ));
    check(NULL, 0, INT64_MAX, INT64_MIN, UINT64_MAX);
    for (Word n = 0; n < 136; ++n) {
        check(p + page, n, INT64_MIN, (Word)INT64_MIN + n, UINT32_MAX);
        check(p + 2 * page - n, n, INT64_MAX - n, INT64_MAX, UINT64_MAX);
        check(p + 2 * page - n, n, -(n / 2), n - n / 2, 0);
    }
    check(p + page, page, 0, page, 0x12345678abcdef01);
    assert(!munmap(p, 3 * page));
}
