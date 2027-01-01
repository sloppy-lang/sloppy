#ifndef EXTERN_STRUCT_H
#define EXTERN_STRUCT_H
#include <stdbool.h>
#include <stddef.h>

/* A header can turn one of C's names into its library's own, as SDL's does with `main`. What a struct looks like is learned with neither. */
#define main extern_struct_main
#define printf extern_struct_printf

/* What tests/run/extern_struct.slop declares: structs passed, returned and filled, with more in them than the declaration names. */
typedef struct {
    float x, y;
} Vec;

typedef struct {
    Vec min, max;
    int layer;
    bool hidden;
    void *owner; /* not declared there, so always NULL from it */
} Box;

typedef long span_start;

struct span {
    span_start from;
    unsigned short width;
    signed char step;
};

typedef struct {
    float m[4];
    int rows[2];
    unsigned long big[2];
    double scale;
} Grid;

Vec vec_add(Vec a, Vec b);
float vec_length(const Vec *v);
Box box_around(Vec center, float half);
bool box_owned(Box box);
float box_area(const Box *box);
int box_grow(Box *box, float by);
void span_read(struct span *out);
struct span span_twice(struct span s);
int span_split(const struct span *s, struct span *first, struct span *second);
Grid grid_scaled(Grid g, double by);
double grid_sum(const Grid *g);
void grid_huge(Grid *g);
Vec vec_slow(Vec a, int ms);
int box_slow_grow(Box *box, int ms, Vec *center);
#endif
