/* Things whose cleanup takes a while, or does what none may: what each does as it goes is what it's named. */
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
    const uint64_t began = sl_now_ns();
    if (strstr(gone.does, "waits")) sl_sleep_ms(20);
    const bool cut = strstr(gone.does, "waits") && !sl_unwinding && sl_now_ns() - began < 20000000;
    if (strstr(gone.does, "gives way")) sl_yield();
    static const char WHY[] = "it can't close";
    if (strstr(gone.does, "panics")) sl_panic_soft("cleanup.h", WHY);
    if (strstr(gone.does, "says why")) sl_panic_string_soft("cleanup.h", sl_string_copy(WHY, sizeof WHY - 1));
    if (strstr(gone.does, "is quiet")) sl_panic_quiet("cleanup.h", WHY);
    if (strstr(gone.does, "is wrong")) sl_byte_unfit("cleanup.h", 300); /* what sloppy.h has for C to call checks what it's given */
    printf("%s%s, and it's gone%s\n", gone.does, cut ? ", cut short" : "", sl_unwinding == SL_UNWIND_PANIC ? ", in a panic" : sl_unwinding ? ", in a cancel" : "");
}
#endif
