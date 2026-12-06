#include "sloppy.h" /* `sl_cancelled`, and `SlBytes` */
#include "blocking_helper.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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

static _Atomic int64_t told = -2;

int64_t wait_for_cancel(int64_t ms) {
    for (int64_t waited = 0; waited < ms; waited++) {
        if (sl_cancelled()) {
            told = waited;
            return waited;
        }
        nap(1);
    }
    told = -1;
    return ms;
}

/* What each returns is the caller's to free, so a task that stops as soon as it's back mustn't leak it. */
const char *wait_then_say(int64_t ms) {
    wait_for_cancel(ms);
    return "waited";
}

SlBytes wait_then_bytes(int64_t ms) {
    wait_for_cancel(ms);
    uint8_t *made = sl_bytes_alloc(1000);
    if (!made) return (SlBytes){NULL, 0};
    memset(made, 7, 1000);
    return (SlBytes){made, 1000};
}

int64_t wait_then_leave(int64_t ms, char **said) {
    *said = strdup("left");
    return wait_for_cancel(ms);
}

void helper_free(char *made) { free(made); }

int64_t told_after(void) { return told; }

bool asks_cancelled(void) { return sl_cancelled(); }

bool asks_while_blocking(void) { return sl_cancelled(); }

static void *ask(void *answer) {
    *(bool *)answer = sl_cancelled();
    return NULL;
}

/* On a thread the runtime didn't start, which nothing can cancel. */
bool asks_on_its_own_thread(void) {
    bool answer = true;
    pthread_t thread;
    if (pthread_create(&thread, NULL, ask, &answer) != 0) return true;
    pthread_join(thread, NULL);
    return answer;
}
