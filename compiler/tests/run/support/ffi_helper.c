#include "ffi_helper.h"
#include <stdlib.h>
#include <string.h>

struct Counter {
    char *name;
    int32_t value;
};

static int32_t live;

Counter *counter_new(const char *name) {
    Counter *c = malloc(sizeof *c);
    /* C has to keep its own copy: the text is only lent for the call. */
    c->name = strdup(name);
    c->value = 0;
    live++;
    return c;
}

Counter *counter_maybe(bool make) { return make ? counter_new("made") : NULL; }
void counter_add(Counter *c, int32_t n) { c->value += n; }
int32_t counter_value(const Counter *c) { return c->value; }
const char *counter_name(const Counter *c) { return c->name; }
const char *counter_note(const Counter *c) { return c->value > 0 ? "busy" : NULL; }

void counter_free(Counter *c) {
    free(c->name);
    free(c);
    live--;
}

double half(double x) { return x / 2; }
bool is_positive(int64_t n) { return n > 0; }
int32_t length_or_minus_one(const char *text) { return text ? (int32_t)strlen(text) : -1; }
int32_t live_counters(void) { return live; }
