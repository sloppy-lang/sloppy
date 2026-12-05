#include "blocking_helper.h"

#include <pthread.h>
#include <stdio.h>
#include <time.h>

static void nap(int64_t ms) {
    struct timespec t = {(time_t)(ms / 1000), (long)(ms % 1000) * 1000000};
    while (nanosleep(&t, &t) != 0) {}
}

int64_t nap_ms(int64_t ms) {
    nap(ms);
    return ms;
}

/* What comes back is the calling thread's own, as some C libraries' is, so it's only good until that thread makes the next call. */
const char *nap_then_say(const char *text, int64_t ms) {
    static _Thread_local char said[64];
    nap(ms);
    snprintf(said, sizeof said, "said %s", text);
    return said;
}

const char *nap_then_maybe(const char *text) {
    nap(1);
    return text;
}

void nap_quietly(int64_t ms) { nap(ms); }

static pthread_t first;

void remember_thread(void) { first = pthread_self(); }

/* Whether this is the thread that `remember_thread` was called on. */
bool same_thread(void) { return pthread_equal(first, pthread_self()); }
