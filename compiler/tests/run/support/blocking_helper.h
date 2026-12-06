/* C that waits, as a driver or a library that only has blocking calls would. */
#ifndef BLOCKING_HELPER_H
#define BLOCKING_HELPER_H
#include <stdbool.h>
#include <stdint.h>

int64_t nap_ms(int64_t ms);
const char *nap_then_say(const char *text, int64_t ms);
const char *nap_then_maybe(const char *text);
void nap_quietly(int64_t ms);
void remember_thread(void);
bool same_thread(void);

/* Each waits `ms` at most, a millisecond at a time, and stops as soon as `sl_cancelled` says its task is. `told_after` is how long the last one had
 * waited when it was told, or -1 if it never was. */
int64_t wait_for_cancel(int64_t ms);
const char *wait_then_say(int64_t ms);
SlBytes wait_then_bytes(int64_t ms);
int64_t wait_then_leave(int64_t ms, char **said);
void helper_free(char *made);
int64_t told_after(void);
bool asks_cancelled(void);
bool asks_while_blocking(void);
bool asks_on_its_own_thread(void);
#endif
