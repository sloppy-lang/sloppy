/* For extern_whole.slop: C that waits as its task does, and then makes a string, even if the task was told to stop in the meantime. */
#ifndef EXTERN_WHOLE_WAITS_H
#define EXTERN_WHOLE_WAITS_H
#include "sloppy.h"
#include "tasks.h"

static inline SlString *whole_after(int64_t ms) {
    sl_sleep_ms(ms);
    return sl_string_copy("made", 4);
}

static inline SlString *whole_after_beside(int64_t ms, int64_t *waited) {
    *waited = ms;
    return whole_after(ms);
}
#endif
