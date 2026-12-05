/* What `import std/random` keeps in C: each thread's generator, behind `random.int` and the rest, and seeds from the system. See lib/random.slop. The rest are
 * here as `static inline`, so a draw is a few instructions in the program, with no call. */
#ifndef SL_RANDOM_H
#define SL_RANDOM_H

#include "sloppy.h"

/* Each thread's xoshiro256** state, and when it was seeded: 0 for never, and otherwise what `sl_random_era` was then. A draw never waits, so no other task
 * can come in during one, and the tasks on a thread can share its state with no lock. */
extern _Thread_local uint64_t sl_random_words[4];
extern _Thread_local uint64_t sl_random_since;

int64_t sl_random_seed(void); /* 64 bits from the system's source, or in a simulated test, from the test's seed */

#ifdef SL_SIM
uint64_t sl_sim_run(void); /* runtime/tasks.h has both */
uint64_t sl_sim_draw(void);
/* Each run of a simulated test seeds the thread's state again, so a seed gives the same numbers whichever tests ran before it. */
static inline uint64_t sl_random_era(void) { return sl_sim_run() + 1; }
#else
static inline uint64_t sl_random_era(void) { return 1; }
#endif

static inline bool sl_random_ready(void) { return sl_random_since == sl_random_era(); }

static inline void sl_random_start(int64_t a, int64_t b, int64_t c, int64_t d) {
    sl_random_words[0] = (uint64_t)a;
    sl_random_words[1] = (uint64_t)b;
    sl_random_words[2] = (uint64_t)c;
    sl_random_words[3] = (uint64_t)d;
    sl_random_since = sl_random_era();
}

static inline uint64_t sl_random_rotl(uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }

/* xoshiro256**, as https://prng.di.unimi.it/xoshiro256starstar.c has it. lib/random.slop's `Rng.next` is the same. */
static inline int64_t sl_random_next(void) {
    uint64_t *s = sl_random_words;
    const uint64_t result = sl_random_rotl(s[1] * 5, 7) * 9, t = s[1] << 17;
    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];
    s[2] ^= t;
    s[3] = sl_random_rotl(s[3], 45);
    return (int64_t)result;
}

/* For Lemire's method, with both read as unsigned: the top 64 bits of `x * n`, and 2^64 mod `n`. */
static inline int64_t sl_random_high(int64_t x, int64_t n) { return (int64_t)(uint64_t)(((unsigned __int128)(uint64_t)x * (uint64_t)n) >> 64); }
static inline int64_t sl_random_floor(int64_t n) { return (int64_t)((0 - (uint64_t)n) % (uint64_t)n); }

#endif
