#include <stdint.h>

// Stands in for a library's call that takes a while: a piece of a file decoded, a block hashed.
static inline int64_t work_on(int64_t piece) { return piece * 2; }
