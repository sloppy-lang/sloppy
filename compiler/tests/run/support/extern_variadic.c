#include "extern_variadic.h"
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

int vcount(int n, ...) { return n; }

int64_t vsum(int n, ...) {
    va_list v;
    va_start(v, n);
    int64_t total = 0;
    for (int i = 0; i < n; i++) total += va_arg(v, int64_t) * (i + 1);
    va_end(v);
    return total;
}

double vmean(int n, ...) {
    va_list v;
    va_start(v, n);
    double total = 0;
    for (int i = 0; i < n; i++) total += va_arg(v, double);
    va_end(v);
    return n ? total / n : 0;
}

// l: int64_t, i: int, u: unsigned, d: double, s: a string's length, b: a bool, which comes as an int.
double vmix(const char *how, ...) {
    va_list v;
    va_start(v, how);
    double total = 0, scale = 1;
    for (const char *c = how; *c; c++, scale *= 10) {
        switch (*c) {
        case 'l': total += scale * (double)va_arg(v, int64_t); break;
        case 'i': total += scale * va_arg(v, int); break;
        case 'u': total += scale * va_arg(v, unsigned); break;
        case 'd': total += scale * va_arg(v, double); break;
        case 's': total += scale * (double)strlen(va_arg(v, const char *)); break;
        case 'b': total += scale * (va_arg(v, int) == 1 ? 1 : 0); break;
        }
    }
    va_end(v);
    return total;
}

const char *vpick(int n, ...) {
    va_list v;
    va_start(v, n);
    const char *picked = "";
    for (int i = 0; i <= n; i++) picked = va_arg(v, const char *);
    va_end(v);
    return picked;
}

int64_t vlent(const char *how, ...) {
    va_list v;
    va_start(v, how);
    int64_t total = 0;
    for (const char *c = how; *c; c++) {
        unsigned char *bytes = va_arg(v, unsigned char *);
        int64_t n = va_arg(v, int64_t);
        for (int64_t i = 0; i < n; i++) {
            if (*c == 'w') bytes[i] = (unsigned char)(i + 1);
            total += bytes[i];
        }
    }
    va_end(v);
    return total;
}

int vslots(const char *how, ...) {
    va_list v;
    va_start(v, how);
    int n = 0;
    for (const char *c = how; *c; c++, n++) {
        if (*c == 'l') {
            int64_t *p = va_arg(v, int64_t *);
            *p = *p * 2 + 1;
        } else {
            int *p = va_arg(v, int *);
            *p = *p * 3 + 7;
        }
    }
    va_end(v);
    return n;
}

double vpairs(const char *how, ...) {
    va_list v;
    va_start(v, how);
    double total = 0;
    for (const char *c = how; *c; c++) {
        VPair p = *c == 'v' ? va_arg(v, VPair) : *va_arg(v, VPair *);
        total += (double)p.a * p.b;
    }
    va_end(v);
    return total;
}

int vnames(const char *how, ...) {
    va_list v;
    va_start(v, how);
    int n = 0;
    for (const char *c = how; *c; c++, n++) {
        if (*c == 's') *va_arg(v, const char **) = "kept";
        else *va_arg(v, char **) = strdup("made");
    }
    va_end(v);
    return n;
}

void vfree(void *made) { free(made); }
