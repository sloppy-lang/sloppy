/* C that waits in `read` on a pipe, which watchdog.slop calls without saying it blocks. */
#ifndef HELD_H
#define HELD_H
#include <stdint.h>

int64_t read_after_ms(int64_t ms);
#endif
