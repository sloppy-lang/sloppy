#include "extern_struct.h"
#include <math.h>
#include <unistd.h>

Vec vec_add(Vec a, Vec b) { return (Vec){a.x + b.x, a.y + b.y}; }

float vec_length(const Vec *v) { return sqrtf(v->x * v->x + v->y * v->y); }

Box box_around(Vec center, float half) {
    static int owner;
    return (Box){{center.x - half, center.y - half}, {center.x + half, center.y + half}, 2, true, &owner};
}

bool box_owned(Box box) { return box.owner != NULL; }

float box_area(const Box *box) { return (box->max.x - box->min.x) * (box->max.y - box->min.y); }

int box_grow(Box *box, float by) {
    box->min.x -= by;
    box->min.y -= by;
    box->max.x += by;
    box->max.y += by;
    box->layer++;
    box->hidden = !box->hidden;
    return box->layer;
}

void span_read(struct span *out) { *out = (struct span){1L << 40, 65535, -3}; }

struct span span_twice(struct span s) { return (struct span){2 * s.from, (unsigned short)(2 * s.width), (signed char)(2 * s.step)}; }

int span_split(const struct span *s, struct span *first, struct span *second) {
    *first = (struct span){s->from, (unsigned short)(s->width / 2), s->step};
    *second = (struct span){s->from + s->width / 2, (unsigned short)(s->width - s->width / 2), s->step};
    return 2;
}

Grid grid_scaled(Grid g, double by) {
    for (int i = 0; i < 4; i++) g.m[i] = (float)(g.m[i] * by);
    for (int i = 0; i < 2; i++) g.rows[i] = (int)(g.rows[i] * by);
    g.scale *= by;
    return g;
}

double grid_sum(const Grid *g) { return g->m[0] + g->m[1] + g->m[2] + g->m[3] + g->rows[0] + g->rows[1] + (double)g->big[0] + (double)g->big[1]; }

void grid_huge(Grid *g) { g->big[1] = (unsigned long)-1; }

Vec vec_slow(Vec a, int ms) {
    usleep(ms * 1000);
    return (Vec){a.y, a.x};
}

int box_slow_grow(Box *box, int ms, Vec *center) {
    usleep(ms * 1000);
    box_grow(box, 1);
    *center = (Vec){(box->min.x + box->max.x) / 2, (box->min.y + box->max.y) / 2};
    return box->layer;
}
