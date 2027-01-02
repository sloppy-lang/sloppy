#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "sloppy.h" /* `SlBytes` and `SlString` */

/* Each waits for a minute. It's told that the task was cancelled, and then returns what the declaration says can't be: a number that's too large, or without `some`, NULL. */
typedef struct Pair { size_t big; int32_t n; } Pair;
typedef struct Large { size_t big[4]; int32_t n; } Large;
typedef struct Floats { float a, b; } Floats;
typedef struct Thing Thing;
typedef struct Raw Raw;

void kind_void(void);
bool kind_bool(void);
int kind_int(void);
uint64_t kind_u64(void);
size_t kind_size(void);
float kind_f32(void);
double kind_f64(void);
const char *kind_text(bool some);
const char *kind_text_maybe(bool some);
SlString *kind_whole(bool some);
SlString *kind_whole_maybe(bool some);
SlBytes kind_bytes(bool some);
Pair kind_pair(void);
Large kind_large(void);
Floats kind_floats(void);
Raw *kind_raw(bool some);
Raw *kind_raw_maybe(bool some);
void kind_inout(size_t *n);
int64_t kind_lent(const char *text, SlBytes bytes, uint8_t *into, size_t room);

/* These have written what they return through pointers before they wait. */
void kind_out_size(size_t *n);
void kind_out_pair(Pair *pair);
int kind_out_all(size_t *n, Pair *pair, const char **text, char **copy, Thing **thing);
SlString *kind_whole_beside(bool some, size_t *n, Thing **thing);
Pair kind_pair_beside(size_t *n, Thing **thing);

void thing_free(Thing *thing);
int64_t things_live(void);
