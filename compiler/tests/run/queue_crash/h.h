#include <stdint.h>

int64_t queue_test_fork(void);
/* How it ended: its exit code, or 128 plus the signal that killed it. */
int64_t queue_test_wait(int64_t pid);
void queue_test_die(void);
/* Takes SQLite's exclusive lock on the file, which keeps out readers as well as writers, writes `ready` once it has it, holds it for `ms`, and gives it up. 0 if it held it. */
int64_t queue_test_hold_exclusive(const char *path, const char *ready, int64_t ms);
