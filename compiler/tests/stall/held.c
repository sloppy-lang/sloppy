#include "held.h"

#include <pthread.h>
#include <time.h>
#include <unistd.h>

static void *write_later(void *arg) {
    const int *ends = arg;
    struct timespec t = {(time_t)(ends[2] / 1000), (long)(ends[2] % 1000) * 1000000};
    while (nanosleep(&t, &t) != 0) {}
    (void)!write(ends[1], "x", 1);
    return NULL;
}

/* Reads a pipe that another thread writes to `ms` from now, and returns the descriptor it read, or -1. */
int64_t read_after_ms(int64_t ms) {
    int ends[3];
    if (pipe(ends) != 0) return -1;
    ends[2] = (int)ms;
    pthread_t writer;
    if (pthread_create(&writer, NULL, write_later, ends) != 0) return -1;
    char got;
    const ssize_t n = read(ends[0], &got, 1);
    pthread_join(writer, NULL);
    close(ends[1]);
    close(ends[0]);
    return n == 1 ? ends[0] : -1;
}
