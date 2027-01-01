#include "extern_waits.h"
#include "tasks.h"

// Gives way to other tasks, as the runtime's own functions do.
int64_t waits_for(int64_t ms) {
    int64_t started = sl_now_ns();
    sl_yield();
    sl_sleep_ms(ms);
    return (sl_now_ns() - started) / 1000000;
}
