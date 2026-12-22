#ifndef FLOATS_H
#define FLOATS_H

/* What main.slop declares: structs of nothing but floats or doubles, which AArch64 passes and gives back with each
 * in a float register of its own, up to four of them whatever their size, and beside them structs that aren't that. */
typedef struct { float x; } F1;
typedef struct { float x, y; } F2;
typedef struct { float x, y, z; } F3;
typedef struct { F2 min, max; } F4;
typedef struct { float v[5]; } F5;
typedef struct { double x; } D1;
typedef struct { double x, y; } D2;
typedef struct { double x, y, z; } D3;
typedef struct { double v[4]; } D4;
typedef struct { double v[5]; } D5;
typedef struct { float x; double y; } FD;
typedef struct { double x, y; int n; } DDI;

F1 f1_next(F1 a);
F2 f2_turned(F2 a);
F5 f5_turned(F5 a);
D1 d1_next(D1 a);
double d2_whole(D2 a);
D3 d3_turned(D3 a);
D4 d4_turned(D4 a);
D5 d5_turned(D5 a);
double fd_whole(FD a);
DDI ddi_next(DDI a);
/* Some in registers, one that no longer fits, and what comes after it, on the stack. */
double floats_mixed(int a, F3 b, double c, F4 d, float e, F2 f, int g);
double doubles_mixed(D3 a, int b, D4 c, D3 d, double e, D1 f, long g);
/* And one given back, with what it takes on the stack too. */
D3 d3_among(F4 a, D3 b, F2 c, F2 d, int e, int f, int g, int h, int i, int j, int k, int l, int m, float n);
/* Through `...`, where a float is a double but a struct's own aren't. */
double floats_more(int n, ...);
D4 d4_slow(D4 a, int ms, F3 b);
#endif
