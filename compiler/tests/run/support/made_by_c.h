/* For made_by_c.slop: bytes C makes with `sl_bytes_alloc`, which become the `Bytes` itself, and strings C leaves in an `out`, its own or one it
   made for the caller. */
#ifndef MADE_BY_C_H
#define MADE_BY_C_H
#include <stdint.h>
#include "sloppy.h"

SlBytes made_bytes(int64_t n);
SlBytes made_maybe(int64_t n);
int64_t left_own(int64_t which, const char **said);
void left_made(const char *from, char **said, int64_t *length);
void made_free(char *made);
int64_t made_freed(void);
#endif
