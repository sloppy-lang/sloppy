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
#endif
