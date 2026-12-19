#include <stdlib.h>
#include <string.h>
#include "made_by_c.h"

/* n bytes counting up from 1, or NULL for a negative n. */
SlBytes made_bytes(int64_t n) {
    if (n < 0) return (SlBytes){NULL, 0};
    uint8_t *made = sl_bytes_alloc(n + 100);
    for (int64_t i = 0; i < n; i++) made[i] = (uint8_t)(i + 1);
    return (SlBytes){made, n};
}

SlBytes made_maybe(int64_t n) { return made_bytes(n); }

/* One of its own, which stays C's, or NULL. */
int64_t left_own(int64_t which, const char **said) {
    static const char *names[] = {"zero", "one"};
    *said = which >= 0 && which < 2 ? names[which] : NULL;
    return which * 10;
}

static int64_t freed;

/* One made for the caller, which made_free frees, and how long it is. */
void left_made(const char *from, char **said, int64_t *length) {
    if (from[0] == 0) {
        *said = NULL;
        *length = -1;
        return;
    }
    size_t n = strlen(from);
    *said = malloc(n + 3);
    memcpy(*said, "<", 1);
    memcpy(*said + 1, from, n);
    memcpy(*said + 1 + n, ">", 2);
    *length = (int64_t)n + 2;
}

void made_free(char *made) {
    freed++;
    free(made);
}

int64_t made_freed(void) { return freed; }
