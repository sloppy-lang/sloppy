#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct __attribute__((packed)) { char kind; double at; } Packed;
typedef struct { long v[9]; } Nine;

int old_style();                    /* no prototype */
typedef int each(int);
each typed;                         /* and one declared with a typedef of its type */
Packed packed_next(Packed p);       /* a double that isn't on a multiple of 8 */
long nine_sum(Nine a, Nine b, Nine c, Nine d); /* 36 words */
long sum(int n, ...);
double wide(long double x);
int low(signed char c, unsigned short s);
int is_set(bool b);
static inline int a0(int n) { return n + 1; } /* as the compiler could name a parameter of its own */
double halved(double x);
#define NINE_AT(n, i) ((n).v[i])
#define PACKED(k, a) ((Packed){ (k), (a) })
