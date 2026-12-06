// What tests/run/extern_out.slop and the trap_extern_* programs call: results through pointers, buffers, and strings the caller frees.
#include "extern_out.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int out_live = 0;
struct OutBox { int size; };

out_handle out_open(int n) {
    int *made = malloc(sizeof *made);
    *made = n;
    out_live++;
    return made;
}

int out_close(out_handle h) {
    free(h);
    out_live--;
    return 3;
}

int out_value(out_handle h) { return *(int *)h; }

int out_dims(out_handle h, int *width, long *height, bool *wide) {
    *width = *(int *)h;
    *height = 2L * *(int *)h;
    *wide = *width > 10;
    return 0;
}

void out_only(short n, unsigned short *twice) { *twice = (unsigned short)(2 * n); }

void out_pair(int *a, int *b) {
    *a = 1;
    *b = 2;
}

unsigned long out_huge(void) { return (unsigned long)-1; }

size_t out_count(const char *text, size_t n) { return strlen(text) == n ? n : 0; }

int out_box_open(const char *name, OutBox **box) {
    *box = NULL;
    if (!name[0]) return 1;
    *box = malloc(sizeof **box);
    (*box)->size = (int)strlen(name);
    out_live++;
    return 0;
}

int out_box_size(const OutBox *box) { return box->size; }

void out_box_close(OutBox *box) {
    free(box);
    out_live--;
}

int out_fill(unsigned char *into, size_t *len) {
    size_t n = *len < 5 ? *len : 5;
    memcpy(into, "abcde", n);
    *len = n;
    return 0;
}

long out_sum(const unsigned char *data, size_t n) {
    long sum = 0;
    for (size_t i = 0; i < n; i++) sum += data[i];
    return sum;
}

int out_grow(int *n) {
    *n += 1;
    return *n > 3;
}

char *out_made(const char *name) {
    char *made = malloc(strlen(name) + 8);
    sprintf(made, "made %s", name);
    return made;
}

char *out_made_or_not(int make) { return make ? out_made("it") : NULL; }

void out_free(void *made) { free(made); }

int out_slow_fill(unsigned char *into, unsigned long n, int *written) {
    usleep(20000);
    memset(into, 'x', n);
    *written = (int)n;
    return 0;
}

char *out_slow_made(int n, long *twice) {
    usleep(1000);
    *twice = 2L * n;
    return out_made("slowly");
}

int out_name(int n, const char **name) {
    *name = n > 0 ? "some" : "none";
    return n;
}

int out_message(int n, char **message) {
    *message = n < 3 ? out_made("too few") : NULL;
    return n < 3;
}

enum OutColor out_next(enum OutColor color) { return color == OUT_RED ? OUT_GREEN : OUT_RED; }

out_offset out_seek(out_offset by, out_offset *at) {
    *at += by;
    return *at;
}

out_serial out_last(void) { return (out_serial)-1; }

int out_total(int n, ...) { return n; }

int out_join(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const unsigned char *g, const void *h, const unsigned char *i, const char *j, void *k, char *l) {
    k = memcpy(k, "kk", 2);
    l[0] = 'l';
    return (int)(strlen(a) + strlen(b) + strlen(c) + strlen(d) + strlen(e) + strlen(f) + strlen(j)) + g[0] + *(const unsigned char *)h + i[0];
}

int out_slow_box(int ms, OutBox **box) {
    usleep(ms * 1000);
    return out_box_open("slow", box);
}

long out_slow_add(long a, long b) {
    usleep(1000);
    return a + b;
}
