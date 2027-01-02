#include "sloppy.h"

static inline void waits_for(int what) { sl_wait_fd(1, what, 0); }
