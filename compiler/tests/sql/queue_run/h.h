#include <stdint.h>

int64_t queue_test_fork(void);
/* How it ended: its exit code, or 128 plus the signal that killed it. */
int64_t queue_test_wait(int64_t pid);
void queue_test_signal(int64_t pid, int64_t sig);
