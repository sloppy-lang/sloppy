/* The C half of `import std/random`: each thread's state, and seeds. */
#include "sl_random.h"

#include <stdlib.h>
#include <unistd.h>
#if defined(__APPLE__) || defined(__wasi__)
#include <sys/random.h> /* getentropy */
#endif

_Thread_local uint64_t sl_random_words[4];
_Thread_local uint64_t sl_random_since;

int64_t sl_random_seed(void) {
#ifdef SL_SIM
    if (sl_sim_run() != 0) return (int64_t)sl_sim_draw();
#endif
    uint64_t seed;
    if (getentropy(&seed, sizeof seed) != 0) abort(); /* only before the kernel has any entropy at all, which a running program has long passed */
    return (int64_t)seed;
}
