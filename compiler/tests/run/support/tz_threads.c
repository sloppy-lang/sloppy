// Several threads asking about different zones at once. The answers must not mix, whichever zone TZ holds at that moment.
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

#include "sl_time.h"
#include "tz_threads.h"

static atomic_int failures;

typedef struct {
    const char *id;
    int64_t offset; // at 2026-01-01T00:00Z
} Case;

static const Case cases[] = {{"Asia/Tokyo", 32400}, {"America/New_York", -18000}, {"Asia/Kathmandu", 20700}, {"UTC", 0}, {"Europe/Oslo", 3600}};

static void *worker(void *arg) {
    const Case *c = arg;
    const SlString zone = {.len = (int64_t)strlen(c->id), .bytes = c->id};
    for (int i = 0; i < 300; i++) {
        if (sl_tz_offset_seconds(&zone, 1767225600) != c->offset) atomic_fetch_add(&failures, 1);
        if (!sl_tz_load(&zone)) atomic_fetch_add(&failures, 1);
    }
    return NULL;
}

int tz_threads_failures(void) {
    pthread_t threads[5];
    for (int i = 0; i < 5; i++) pthread_create(&threads[i], NULL, worker, (void *)&cases[i]);
    for (int i = 0; i < 5; i++) pthread_join(threads[i], NULL);
    return atomic_load(&failures);
}
