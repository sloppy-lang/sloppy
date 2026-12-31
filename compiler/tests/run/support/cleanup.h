/* Things whose cleanup takes a while: what each does as it goes is what it's named. */
#ifndef CLEANUP_H
#define CLEANUP_H
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tasks.h"

typedef struct Thing Thing;
struct Thing {
    char does[40];
};

static inline Thing *thing_new(const char *does) {
    Thing *t = calloc(1, sizeof *t);
    if (!t) abort();
    snprintf(t->does, sizeof t->does, "%s", does);
    return t;
}

static inline void thing_free(Thing *t) {
    const Thing gone = *t;
    free(t);
    if (strstr(gone.does, "waits")) sl_sleep_ms(20);
    if (strstr(gone.does, "gives way")) sl_yield();
    printf("%s, and it's gone%s\n", gone.does, sl_unwinding == SL_UNWIND_PANIC ? ", in a panic" : sl_unwinding ? ", in a cancel" : "");
}
#endif
