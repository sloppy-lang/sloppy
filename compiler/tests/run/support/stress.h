// Ways to put a program in a difficult position, for tests.
#ifndef STRESS_H
#define STRESS_H
#include <stdint.h>

void stress_die_after(int64_t seconds); // the test fails, rather than hanging
void stress_make_fifo(const char *path);
void stress_remove(const char *path);
void stress_set_env(const char *name, const char *value);
int64_t stress_length(const char *text); // as C sees it
int64_t stress_length_calls(void);
int64_t stress_timers_pending(void);
void stress_ask_then_stop(int64_t port); // a separate process connects, says what comes back, and sends this one SIGTERM
void stress_limit_address_space(int64_t megabytes); // not under ASan, which needs a great deal of it

void stress_stderr_to_full_pipe(void); // nothing can be written to stderr until it's restored
void stress_stderr_to_pipe(void); // it's kept, to be counted
int64_t stress_stderr_lines(void);
void stress_restore_stderr(void);
#endif
