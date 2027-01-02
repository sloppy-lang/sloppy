#include "kinds.h"
#include <stdlib.h>
#include <string.h>

#define TOO_LARGE ((size_t)-1)

struct Thing { int n; };
static int64_t live;

static void wait(void) { (void)sl_wait_ns(60 * 1000000000LL); }
static Thing *thing_made(void) { live++; return calloc(1, sizeof(Thing)); }

void thing_free(Thing *thing) { live--; free(thing); }
int64_t things_live(void) { return live; }

void kind_void(void) { wait(); }
bool kind_bool(void) { wait(); return true; }
int kind_int(void) { wait(); return -1; }
uint64_t kind_u64(void) { wait(); return UINT64_MAX; }
size_t kind_size(void) { wait(); return TOO_LARGE; }
float kind_f32(void) { wait(); return 1; }
double kind_f64(void) { wait(); return 1; }
const char *kind_text(bool some) { wait(); return some ? "static" : NULL; }
const char *kind_text_maybe(bool some) { return kind_text(some); }
SlString *kind_whole(bool some) { wait(); return some ? sl_string_copy("its own, with some length", 25) : NULL; }
SlString *kind_whole_maybe(bool some) { return kind_whole(some); }
Pair kind_pair(void) { wait(); return (Pair){TOO_LARGE, -1}; }
Large kind_large(void) { wait(); return (Large){{TOO_LARGE, TOO_LARGE, 1, 2}, -1}; }
Floats kind_floats(void) { wait(); return (Floats){1, 2}; }
Raw *kind_raw(bool some) { wait(); return some ? (Raw *)&live : NULL; }
Raw *kind_raw_maybe(bool some) { return kind_raw(some); }
void kind_inout(size_t *n) { wait(); *n = TOO_LARGE; }

SlBytes kind_bytes(bool some) {
    wait();
    if (!some) return (SlBytes){0};
    uint8_t *data = sl_bytes_alloc(100);
    memset(data, 1, 100);
    return (SlBytes){data, 100};
}

int64_t kind_lent(const char *text, SlBytes bytes, uint8_t *into, size_t room) {
    wait();
    memset(into, 7, room);
    return (int64_t)strlen(text) + bytes.len + bytes.data[0];
}

void kind_out_size(size_t *n) { *n = TOO_LARGE; wait(); }
void kind_out_pair(Pair *pair) { *pair = kind_pair(); }

int kind_out_all(size_t *n, Pair *pair, const char **text, char **copy, Thing **thing) {
    *n = TOO_LARGE, *pair = (Pair){TOO_LARGE, -1}, *text = "static", *copy = strdup("copied"), *thing = thing_made();
    wait();
    return -1;
}

SlString *kind_whole_beside(bool some, size_t *n, Thing **thing) {
    *n = TOO_LARGE, *thing = thing_made();
    return kind_whole(some);
}

Pair kind_pair_beside(size_t *n, Thing **thing) {
    *n = TOO_LARGE, *thing = thing_made();
    return kind_pair();
}
