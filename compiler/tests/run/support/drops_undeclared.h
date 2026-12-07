/* Two types that are each made with `malloc`, so C's own `free` is what drops both. */
#ifndef DROPS_UNDECLARED_H
#define DROPS_UNDECLARED_H
#include <stdio.h>
#include <stdlib.h>

typedef struct { int n; } first_t;
typedef struct second { double x; } second_t;

static inline first_t *first_new(int n) {
    first_t *made = malloc(sizeof *made);
    if (made) made->n = n;
    return made;
}
static inline int first_value(const first_t *f) { return f->n; }

static inline struct second *second_new(double x) {
    struct second *made = malloc(sizeof *made);
    if (made) made->x = x;
    return made;
}
static inline double second_value(const struct second *s) { return s->x; }
static inline void second_leave(struct second **into, double x) { *into = second_new(x); }
#endif
