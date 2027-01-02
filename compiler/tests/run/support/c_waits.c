#include "c_waits.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define MS 1000000

static int others[1024];
static int64_t last, live, told;

int ends_open(void) {
    int two[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, two) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(two[i], F_SETFL, O_NONBLOCK);
        others[two[i]] = two[1 - i];
    }
    return two[0];
}

int ends_other(int end) { return others[end]; }

void ends_close(int end) { close(end); }

/* Whether to try again, now that `end` wasn't ready. */
static bool again(int end, int what, int64_t ms) {
    if (errno == EINTR) return true;
    if (errno != EAGAIN) return false;
    switch (sl_wait_fd(end, what, ms < 0 ? -1 : ms * MS)) {
    case SL_READY: return true;
    case SL_TIMED_OUT: errno = 0; return false;
    case SL_CANCELLED: errno = ECANCELED; return false;
    }
    return false;
}

static int64_t done(int64_t had) { return last = errno ? -errno : had; }

int64_t ends_read(int end, int64_t count, int64_t ms) {
    char into[4096];
    int64_t had = 0;
    while (had < count) {
        const size_t room = count - had < (int64_t)sizeof into ? (size_t)(count - had) : sizeof into;
        const ssize_t n = read(end, into, room);
        if (n > 0) had += n;
        else if (n == 0) break;
        else if (!again(end, SL_TO_READ, ms)) return done(had);
    }
    errno = 0;
    return done(had);
}

int64_t ends_write(int end, int64_t count) {
    static const char from[4096];
    int64_t had = 0;
    while (had < count) {
        const size_t some = count - had < (int64_t)sizeof from ? (size_t)(count - had) : sizeof from;
        const ssize_t n = send(end, from, some, MSG_NOSIGNAL);
        if (n > 0) had += n;
        else if (!again(end, SL_TO_WRITE, -1)) return done(had);
    }
    errno = 0;
    return done(had);
}

int64_t ends_ask(int end, int64_t ms) {
    char answer;
    const int64_t n = ends_write(end, 1) < 0 ? last : ends_read(end, 1, ms);
    if (n != -ECANCELED) return n;
    /* As a database is told to stop a query, and its answer to that has to be read before the next one. */
    if (send(end, "", 1, MSG_NOSIGNAL) != 1) return -errno;
    while (read(end, &answer, 1) != 1) {
        if (errno != EAGAIN) return last = -errno;
        if (sl_wait_fd(end, SL_TO_READ | SL_ANYWAY, -1) != SL_READY) return last = -1;
    }
    return last = 1;
}

int64_t ends_last(void) { return last; }

int ends_either(int end, int64_t ms) {
    char byte;
    if (sl_wait_fd(end, SL_TO_READ | SL_TO_WRITE, ms * MS) != SL_READY) return 0;
    return (recv(end, &byte, 1, MSG_PEEK) >= 0 ? 1 : 0) + (send(end, "", 1, MSG_NOSIGNAL) == 1 ? 2 : 0);
}

bool wait_ms(int64_t ms) { return sl_wait_ns(ms * MS); }

bool wait_turns(int64_t count) {
    for (int64_t i = 0; i < count; i++)
        if (!sl_wait_turn()) return false;
    return true;
}

static void nap(void *ms) {
    struct timespec t = {*(int64_t *)ms / 1000, *(int64_t *)ms % 1000 * MS};
    while (nanosleep(&t, &t) != 0) {}
}

bool wait_for_call(int64_t ms) { return sl_wait_call(nap, &ms); }

int64_t waited_ms(int64_t ms) {
    const uint64_t began = sl_now_ns();
    sl_wait_ns(ms * MS);
    return (int64_t)((sl_now_ns() - began) / MS);
}

int64_t blocking_wait_ms(int64_t ms) { return waited_ms(ms); }

struct Thing { int n; };

/* Whether to give back what there is, after the wait. */
static bool gives(int64_t ms, bool anyway) { return wait_ms(ms) || anyway; }

static Thing *thing_made(void) {
    Thing *thing = calloc(1, sizeof *thing);
    if (!thing) abort();
    live++;
    return thing;
}

static char *text_made(const char *text) {
    char *made = strdup(text);
    if (!made) abort();
    live++;
    return made;
}

Thing *thing_after(int64_t ms, bool anyway) { return gives(ms, anyway) ? thing_made() : NULL; }

Thing *thing_maybe(int64_t ms, bool anyway) { return thing_after(ms, anyway); }

void thing_free(Thing *thing) {
    if (!sl_wait_ns(MS)) told++;
    live--;
    free(thing);
}

char *text_after(int64_t ms, bool anyway) { return gives(ms, anyway) ? text_made("some text") : NULL; }

void text_free(char *text) {
    live--;
    free(text);
}

SlBytes bytes_after(int64_t ms, bool anyway) {
    if (!gives(ms, anyway)) return (SlBytes){NULL, 0};
    uint8_t *made = sl_bytes_alloc(3);
    if (!made) abort();
    memcpy(made, "abc", 3);
    return (SlBytes){made, 3};
}

size_t size_after(int64_t ms, bool anyway) { return gives(ms, anyway) ? 7 : (size_t)-1; }

/* What these leave in the slots is made before the wait, so it's there whatever they return. */
size_t size_beside(int64_t ms, bool anyway, char **text, Thing **thing) {
    *text = text_made("left"), *thing = thing_made();
    return size_after(ms, anyway);
}

char *text_beside(int64_t ms, bool anyway, char **text, Thing **thing) {
    *text = text_made("left"), *thing = thing_made();
    return text_after(ms, anyway);
}

int64_t things_live(void) { return live; }

int64_t frees_told(void) { return told; }
