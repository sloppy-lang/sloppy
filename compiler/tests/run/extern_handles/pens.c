#include "pens.h"
#include <stdio.h>
#include <stdlib.h>

struct pen { int ink; };
pen *pen_new(int ink) { pen *p = malloc(sizeof *p); p->ink = ink; return p; }
int pen_ink(const pen *p) { return p->ink; }
int pen_or_none(const pen *p) { return p ? p->ink : -1; }
int pen_both(const pen *a, const pen *b) { return a->ink * 100 + b->ink; }
void pen_free(pen *p) { printf("frees %d\n", p->ink); fflush(stdout); p->ink = -9; free(p); }
