#include "pairs.h"
#include <unistd.h>

Point point_turned(Point a) { return (Point){a.y, a.x}; }
Colour colour_turned(Colour a) { return (Colour){a.g, a.b, a.r}; }
Rgba rgba_turned(Rgba a) { return (Rgba){a.g, a.b, a.a, a.r}; }
Sample sample_next(Sample a, long by) { return (Sample){a.at / 2, a.n + by}; }
Count count_next(Count a, double by) { return (Count){a.n - 1, a.at + by}; }
Tagged tagged_next(Tagged a) { return (Tagged){a.y, a.x, a.n + 1}; }
Within within_next(Within a) { return (Within){{a.p.x + 1, a.p.y - 1}}; }
Uneven uneven_next(Uneven a) { return (Uneven){a.low, (float)a.at}; }
Three three_next(Three a) { return (Three){{a.v[1], a.v[2], a.v[0]}}; }
Point point_among(int a, Point b, double c, Colour d, long e, Sample f, Point g, Point h, Point i) {
	return (Point){a + b.x * 10 + c * 100 + d.b * 1000 + (double)e * 10000, f.at + (double)f.n * 10 + g.y * 100 + h.x * 1000 + i.y * 10000};
}
Point point_slow(Point a, int ms) { usleep(ms * 1000); return point_turned(a); }
Colour colour_slow(int ms, Colour a) { usleep(ms * 1000); return colour_turned(a); }
Sample sample_slow(Sample a, int ms) { usleep(ms * 1000); return sample_next(a, ms); }
