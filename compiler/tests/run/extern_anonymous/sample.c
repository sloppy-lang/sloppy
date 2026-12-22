#include "sample.h"
#include <string.h>

int sample_same(Sample a, const Sample *b) { return a.kind == b->kind && a.x == b->x && a.y == b->y && a.level == b->level && a.at == b->at; }
Sample sample_next(volatile Sample *e) {
	Sample n;
	memset(&n, 0, sizeof n);
	n.kind = e->kind + 1; n.x = e->y; n.y = e->x; n.level = e->level + 1; n.at = -e->at;
	n.label = "next";
	return n;
}
