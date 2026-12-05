/* A small C library, as a Sloppy program would wrap one. */
#ifndef FFI_HELPER_H
#define FFI_HELPER_H
#include <stdbool.h>
#include <stdint.h>

typedef struct Counter Counter;

Counter *counter_new(const char *name);
Counter *counter_maybe(bool make);
void counter_add(Counter *c, int32_t n);
int32_t counter_value(const Counter *c);
const char *counter_name(const Counter *c);
const char *counter_note(const Counter *c);
void counter_free(Counter *c);
double half(double x);
bool is_positive(int64_t n);
int32_t length_or_minus_one(const char *text);
int32_t live_counters(void);
#endif
