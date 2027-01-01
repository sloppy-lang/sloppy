// Link against the object made from turns.txt. Check the sequence of calls as well as the result.
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unwind.h>

#ifdef NDEBUG
#error This check needs assertions
#endif

extern int64_t lab_fn_0_iinb_i(int64_t, int64_t, int64_t, bool);
int main(void);
_Thread_local unsigned char sl_unwinding;
static int64_t a, b;
static bool keep;
static int calls, stop, panic;

bool lab_unwound(void) { return sl_unwinding != 0; }

// Give each callee-saved register a different value. Check both how the unwinder recovers them during the call and what's there on return.
__attribute__((noinline)) int64_t invoke(int64_t x, int64_t y, int64_t turns, bool same) {
    register uintptr_t b3 __asm__("rbx") = 103, b12 __asm__("r12") = 112, b13 __asm__("r13") = 113,
        b14 __asm__("r14") = 114, b15 __asm__("r15") = 115;
    __asm__ volatile("" : "+r"(b3), "+r"(b12), "+r"(b13), "+r"(b14), "+r"(b15));
    const int64_t answer = lab_fn_0_iinb_i(x, y, turns, same);
    __asm__ volatile("" : "+r"(b3), "+r"(b12), "+r"(b13), "+r"(b14), "+r"(b15));
    assert(b3 == 103 && b12 == 112 && b13 == 113 && b14 == 114 && b15 == 115);
    return answer;
}

// The lab loader skips .eh_frame. In this object there's just one function to walk through.
static _Unwind_Reason_Code visit(struct _Unwind_Context *context, void *arg) {
    int *seen = arg;
    const uintptr_t at = _Unwind_GetRegionStart(context);
    if (at == (uintptr_t)lab_fn_0_iinb_i) *seen = 1;
    if (at == (uintptr_t)invoke && *seen == 1) {
        assert(_Unwind_GetGR(context, 3) == 103);
        for (int i = 12; i <= 15; ++i) assert(_Unwind_GetGR(context, i) == (uintptr_t)(100 + i));
        *seen = 2;
    }
    if (at == (uintptr_t)main && *seen == 2) {
        *seen = 3;
        return _URC_END_OF_STACK;
    }
    return _URC_NO_REASON;
}

static void walk(void) {
    int seen = 0;
    _Unwind_Backtrace(visit, &seen);
    assert(seen == 3);
}

void out_1_ii_v_u(int64_t x, int64_t y) {
    const bool swapped = !keep && (calls & 1);
    assert(!sl_unwinding && !panic);
    assert(x == (swapped ? b : a) && y == (swapped ? a : b));
    if (!calls) walk();
    if (++calls == stop) sl_unwinding = 1;
}

void lab_panic(const char *where, const char *what) {
    assert(!sl_unwinding && !panic);
    assert(!strcmp(where, "turns.slop:12") && !strcmp(what, "integer overflow in +"));
    walk();
    ++panic;
    sl_unwinding = 1;
}

int main(void) {
    const int64_t words[] = {INT64_MIN, -2, -1, 0, 1, 42, INT64_MAX - 1, INT64_MAX};
    const size_t count = sizeof words / sizeof words[0];
    unsigned trials = 0, stopped = 0, over = 0;
    for (size_t i = 0; i < count; ++i) for (size_t j = 0; j < count; ++j)
        for (int n = 0; n < 8; ++n) for (int k = 0; k < 2; ++k) for (stop = 0; stop <= n; ++stop) {
            keep = k;
            a = words[i];
            b = words[j];
            calls = panic = sl_unwinding = 0;
            const int64_t actual = invoke(a, b, n, keep);
            const int64_t last = (!keep && (n & 1)) ? b : a;
            const bool overflow = !stop && last == INT64_MAX;
            assert(calls == (stop ? stop : n) && panic == overflow && sl_unwinding == (stop || overflow));
            assert(actual == ((stop || overflow) ? 0 : last + 1));
            ++trials;
            stopped += !!stop;
            over += overflow;
        }
    printf("%u cases: %u stopped by callback, %u detected overflow, %u normal\n", trials, stopped, over, trials - stopped - over);
}
