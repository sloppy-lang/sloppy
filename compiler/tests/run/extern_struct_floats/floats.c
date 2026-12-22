#include "floats.h"
#include <stdarg.h>
#include <unistd.h>

F1 f1_next(F1 a) { return (F1){a.x + 1}; }
F2 f2_turned(F2 a) { return (F2){a.y, a.x}; }
F5 f5_turned(F5 a) { return (F5){{a.v[1], a.v[2], a.v[3], a.v[4], a.v[0]}}; }
D1 d1_next(D1 a) { return (D1){a.x + 1}; }
double d2_whole(D2 a) { return 10 * a.x + a.y; }
D3 d3_turned(D3 a) { return (D3){a.y, a.z, a.x}; }
D4 d4_turned(D4 a) { return (D4){{a.v[1], a.v[2], a.v[3], a.v[0]}}; }
D5 d5_turned(D5 a) { return (D5){{a.v[1], a.v[2], a.v[3], a.v[4], a.v[0]}}; }
double fd_whole(FD a) { return 10 * a.x + a.y; }
DDI ddi_next(DDI a) { return (DDI){a.y, a.x, a.n + 1}; }

/* Each a digit of its own, so one in the place of another shows. */
static double digits(const double *d, int n) {
    double r = 0;
    for (int i = 0; i < n; i++) r = 10 * r + d[i];
    return r;
}

double floats_mixed(int a, F3 b, double c, F4 d, float e, F2 f, int g) {
    return digits((double[]){a, b.x, b.y, b.z, c, d.min.x, d.min.y, d.max.x, d.max.y, e, f.x, f.y, g}, 13);
}

double doubles_mixed(D3 a, int b, D4 c, D3 d, double e, D1 f, long g) {
    return digits((double[]){a.x, a.y, a.z, b, c.v[0], c.v[1], c.v[2], c.v[3], d.x, d.y, d.z, e, f.x, g}, 14);
}

D3 d3_among(F4 a, D3 b, F2 c, F2 d, int e, int f, int g, int h, int i, int j, int k, int l, int m, float n) {
    return (D3){digits((double[]){a.min.x, a.min.y, a.max.x, a.max.y}, 4), digits((double[]){b.x, b.y, b.z}, 3),
                digits((double[]){c.x, c.y, d.x, d.y}, 4) + digits((double[]){e, f, g, h, i}, 5) + digits((double[]){j, k, l, m, n}, 5)};
}

double floats_more(int n, ...) {
    va_list more;
    va_start(more, n);
    const F2 a = va_arg(more, F2);
    const double b = va_arg(more, double);
    const F3 c = va_arg(more, F3);
    va_end(more);
    return digits((double[]){n, a.x, a.y, b, c.x, c.y, c.z}, 7);
}

D4 d4_slow(D4 a, int ms, F3 b) {
    usleep((unsigned)ms * 1000);
    return (D4){{a.v[3], a.v[2], a.v[1] + b.x, a.v[0] + b.z}};
}
