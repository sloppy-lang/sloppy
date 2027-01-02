#include "nap.h"

#include "sloppy.h"

bool nap(int64_t ms) { return sl_wait_ns(ms * 1000000); }
