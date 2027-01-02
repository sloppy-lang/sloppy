/* `rand` in place of the C library's, and it waits. A page has no C compiler, so this is how a program there comes to call C of a test's own. */
#include "sloppy.h"

int rand(void) { return sl_wait_ns(1000000) && sl_wait_turn(); }
