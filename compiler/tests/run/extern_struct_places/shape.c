#include "shape.h"
Mark mark_next(Mark a) { a.n++; a.tag[0]++; return a; }
int mark_split(Mark a, Mark *half) { *half = a; half->x /= 2; half->y /= 2; return a.n; }
Spot spot_slow(Spot a) { a.id = -a.id; return a; }
