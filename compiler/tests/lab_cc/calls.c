#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#define SQUARE(x) ((x) * (x))
#define SWAP(T, a, b) do { T tmp = a; a = b; b = tmp; } while (0)
typedef struct Pair { int64_t a, b; } Pair;
typedef struct Mixed { double d; int32_t i; } Mixed;
typedef struct Floats { float x, y, z; } Floats;
typedef struct Small { uint8_t c[3]; } Small;
typedef struct Big { int64_t v[5]; bool last; } Big;
typedef struct Tagged { int tag; union { int64_t i; double d; struct { int8_t x; void *p; } both; } as; } Tagged;
typedef struct Nested { struct { int a; union { int b; float c; }; }; Pair pairs[2]; const char *name; } Nested;
typedef int (*Op)(int, int);
extern _Thread_local int here;
extern int64_t numbers[4];
extern const char *const names[];
extern Nested nested;
extern const double constants[3];
extern Op const ops[];
static const uint8_t TABLE[16] = {1, 2, 3, [8] = 9, 10};
static inline int twice(int x) { return 2 * x; }
static inline Pair pair_of(int64_t a, int64_t b) { return (Pair){a, b}; }
static inline int through(int x) { return twice(x) + TABLE[x & 15]; }
int add(int a, int b); int sub(int a, int b);
Mixed mixed(double d, int i, Mixed m); Floats floats(Floats a, float by); Small small(Small s, int at); Big big(Big b, int at, Pair p);
Tagged tagged(int how); double many(double a, int b, float c, int64_t d, Pair e, Big f, int g, int h, int i, Floats j, double k, uint8_t l, int m);
int by_table(const Op *table, int at, int x); int walk(int n); int choose(int x); int64_t unsigned_ones(uint32_t a, uint64_t b);
void converts(double d, uint64_t u, int64_t i, float f); void logic(int a, int b); void deep(int n); int sum_of(int n, ...);
__attribute__((noinline, preserve_most)) int keeps_is_for_clang(int a); void updates(void); void overflows(int64_t a, int32_t b); int big_frame(int n); void texts(void);
int counted(int by); int on_this_thread(int by); int64_t together(void); void atomics(void); int wide_shifts(int64_t a, int by);
// Enums named by their tag alone are what their definitions make them: one with a negative constant is an `int`, and a packed one the smallest that holds them.
enum Shade { SHADE_DARK, SHADE_LIGHT = 7 }; enum Sign { SIGN_NEG = -3, SIGN_POS = 3 }; enum __attribute__((packed)) Tiny { TINY_ZERO, TINY_TOP = 200 };
enum Small16 { SMALL_LOW = -200, SMALL_HIGH = 200 } __attribute__((packed)); enum __attribute__((__packed__)) Fits8 { FITS_LOW = -100, FITS_HIGH = 100 };
void enum_casts(int64_t x);
/* --- */
_Thread_local int here_unused_marker_is_for_clang;
/* --- */
int64_t numbers[4] = {1, -2, 1ll << 40};
/* --- */
const char *const names[] = {"one", "two" " and more", &"three"[2], NULL};
/* --- */
Nested nested = {{1, .c = 2.5f}, {{3, 4}, {.b = 6}}, .name = "nested"};
/* --- */
const double constants[3] = {-1.5, 1e300, 3};
/* --- */
int add(int a, int b) { return a + b; }
/* --- */
int sub(int a, int b) { return a - b; }
/* --- */
Op const ops[] = {add, &sub};
/* --- */
Mixed mixed(double d, int i, Mixed m) { m.d += d; m.i -= i; return m; }
/* --- */
Floats floats(Floats a, float by) { Floats r = a; r.x *= by; r.y /= by; r.z = -r.z; return r; }
/* --- */
Small small(Small s, int at) { s.c[at] += 200; return s; }
/* --- */
Big big(Big b, int at, Pair p) { b.v[at] = p.a - p.b; b.last = !b.last; return b; }
/* --- */
Tagged tagged(int how) {
    switch (how) {
    case 0: return (Tagged){.tag = 0, .as.i = -7};
    case 1: { Tagged t = {1}; t.as.d = 2.25; return t; }
    default: return (Tagged){.tag = how, .as = {.both = {.x = -3, .p = &nested}}};
    }
}
/* --- */
double many(double a, int b, float c, int64_t d, Pair e, Big f, int g, int h, int i, Floats j, double k, uint8_t l, int m) {
    return a + b + c + d + e.a * e.b + f.v[4] + f.last + g * 2 + h * 3 + i * 5 + j.x + j.y + j.z + k + l * 7 + m;
}
/* --- */
int by_table(const Op *table, int at, int x) { return table[at](x, 10) + (*table[1 - at])(x, 1) + (&(*table))[at](1, 1); }
/* --- */
int walk(int n) {
    int total = 0, i = 0;
    for (int k = 0; k < n; k++) {
        if (k % 3 == 0) continue;
        if (k > 20) break;
        total += k;
    }
    while (i < n) { if (++i == 7) goto out; total ^= i << 2; }
out:;
    do { total -= i--; } while (i > 3);
    return total;
}
/* --- */
int choose(int x) {
    int r = 0;
    switch (x) { case 1: r = 10; case 2: r += 5; break; case -3: return -33; case 1000000: r = 9; break; default: r = x > 5 ? x < 8 ? 1 : 2 : 3; }
    return r;
}
/* --- */
int64_t unsigned_ones(uint32_t a, uint64_t b) {
    printf("%u %u %u %llu %llu %d %d\n", a - 5, a >> 3, ~a, (unsigned long long)(b / 3), (unsigned long long)(b % 10), a < 5u, b > 9223372036854775808ull);
    uint8_t c = (uint8_t)a; int8_t s = (int8_t)a; uint16_t w = (uint16_t)(c << 9); int16_t v = (int16_t)w;
    c += 250; s >>= 1; w ^= 0xffff; v -= 1;
    printf("%d %d %d %d %lld\n", c, s, w, v, (long long)(a * 3 + b));
    return (int64_t)(int32_t)a + (a ? -1 : 1) * (int64_t)sizeof(Big);
}
/* --- */
void converts(double d, uint64_t u, int64_t i, float f) {
    printf("%g %g %g %g\n", (double)u, (double)(float)u, (double)i, (double)(float)i);
    printf("%lld %d %u %d %g\n", (long long)d, (int)d, (unsigned)(d < 0 ? -d : d), (int)(short)f, f * 2 + d);
    printf("%d%d%d%d%d%d %d\n", d < f, d <= f, d > f, d >= f, d == f, d != f, !d);
    double nan = __builtin_nan("");
    printf("%d%d%d%d %d%d%d\n", nan < 1, nan >= 1, nan == nan, nan != nan, __builtin_isfinite(d), __builtin_isfinite(nan), __builtin_isfinite(__builtin_inf()));
    printf("%llu %g %g\n", (unsigned long long)(uint64_t)(d < 0 ? 1.5e19 : d), sqrt(fabs(d)), -f);
    bool b = d; printf("%d %d %d\n", b, (bool)0.0, (bool)&b);
}
/* --- */
void logic(int a, int b) {
    int n = 0;
    if (a && (n++, b)) printf("both %d\n", n);
    if (a || (n++, b)) printf("either %d\n", n);
    if (!(a < b) && !(a == b)) printf("more\n"); else if (a == b || 0) printf("same\n");
    printf("%d %d %d %d\n", a && b, a || b, !a, (a > b) + (a >= b) * 2);
    printf("%s\n", a > b ? "a" : b > a ? "b" : "-");
}
/* --- */
void deep(int n) { here = n; int *p = &here; *p += 1; printf("%d %d %d\n", here, *p, through(n)); if (n > 0) deep(n - 1); }
/* --- */
__attribute__((noinline, preserve_most)) int keeps_is_for_clang(int a) { return add(a, 1) * 2; }
/* --- */
void updates(void) {
    int64_t a[4] = {1, 2}; int64_t *p = a; Pair pairs[2] = {{1, 2}, {3, 4}}; Pair *q = pairs; char text[8] = "ab"; unsigned char wraps = 255;
    *p++ += 5; *++p = p[-1]--; q++->a = 9; q->b <<= 3; text[2] = 'c'; wraps++;
    int x = 5, y = x++ + ++x; x |= 64; x &= ~1; x %= 50; y = y, x;
    SWAP(int, x, y);
    Pair copy = pairs[0], *same = &copy; same->b = SQUARE(copy.a + 1); pairs[1] = *same;
    printf("%lld %lld %lld %lld %td %lld %lld %lld %lld %s %d %d %d\n", (long long)a[0], (long long)a[1], (long long)a[2], (long long)a[3], p - a,
        (long long)pairs[0].a, (long long)pairs[0].b, (long long)pairs[1].a, (long long)pairs[1].b, text, wraps, x, y);
    printf("%d %zu %zu %d\n", ({ int t = keeps_is_for_clang(x); t + 1; }), offsetof(Tagged, as.both.p), sizeof(Nested), __builtin_types_compatible_p(Pair, __typeof__(copy)));
}
/* --- */
void overflows(int64_t a, int32_t b) {
    int64_t r; int32_t s; uint64_t u; uint8_t t;
    printf("%d", __builtin_add_overflow(a, 1, &r)); printf(" %lld\n", (long long)r);
    printf("%d", __builtin_mul_overflow(a, a, &r)); printf(" %lld\n", (long long)r);
    printf("%d", __builtin_sub_overflow(b, 2, &s)); printf(" %d\n", s);
    printf("%d", __builtin_mul_overflow(b, b, &s)); printf(" %d\n", s);
    printf("%d", __builtin_add_overflow((uint64_t)a, ~0ull, &u)); printf(" %llu\n", (unsigned long long)u);
    printf("%d", __builtin_add_overflow((uint8_t)200, (uint8_t)100, &t)); printf(" %d\n", t);
}
/* --- */
int big_frame(int n) { char space[20000]; memset(space, n, sizeof space); space[19999] = 1; int64_t many[40] = {[39] = 4}; return space[0] + space[19999] + (int)many[39] + (int)many[0]; }
/* --- */
void texts(void) {
    static const char LOCAL[] = "local \x41\101\t|\0hidden";
    printf("%s %zu %c %d %s\n", LOCAL, sizeof LOCAL, *"first", '\n', "fn");
    for (int i = 0; names[i]; i++) printf("%s ", names[i]);
    printf("%d %g %lld %s %g\n", nested.a, (double)nested.c, (long long)nested.pairs[1].b, nested.name, constants[0] + constants[2]);
}
/* --- */
int counted(int by) { static int so_far = 40; static const int steps[] = {1, 2, 3}; static struct { int a; const char *name; } last = {7, "seven"}; so_far += by * steps[by & 1]; last.a++; return so_far + last.a + (int)strlen(last.name); }
/* --- */
int on_this_thread(int by) { static _Thread_local int mine = 5; static _Thread_local char room[40]; mine += by; room[by & 31]++; return mine * 100 + room[by & 31]; }
/* --- */
static _Atomic(int64_t) total;
static void *adds(void *by) { for (int i = 0; i < 20000; i++) atomic_fetch_add(&total, *(int *)by); return (void *)(intptr_t)on_this_thread(*(int *)by); }
int64_t together(void) { pthread_t t[4]; int by[4] = {1, 2, 3, -4}; int64_t said = 0; for (int i = 0; i < 4; i++) pthread_create(&t[i], NULL, adds, &by[i]); for (int i = 0; i < 4; i++) { void *r; pthread_join(t[i], &r); said = said * 1000 + (intptr_t)r; } return said + atomic_load(&total); }
/* --- */
void atomics(void) {
    _Atomic(int) a; _Atomic(bool) b; _Atomic(uint16_t) s; _Atomic(const char *) t;
    atomic_store(&a, -5); atomic_store(&b, true); atomic_store(&s, 65535); atomic_store(&t, "was");
    int old = atomic_exchange(&a, 9), sub = atomic_fetch_sub(&a, 11), want = 3; uint16_t wraps = atomic_fetch_add(&s, 2);
    bool no = atomic_compare_exchange_strong(&a, &want, 100), yes = atomic_compare_exchange_strong(&a, &want, 100);
    const char *text = atomic_exchange(&t, "is");
    printf("%d %d %d %d %d %d %d %d %d %s %s\n", old, sub, want, no, yes, atomic_load(&a), atomic_load(&b), wraps, atomic_load(&s), text, atomic_load(&t));
}
/* --- */
int wide_shifts(int64_t a, int by) { uint32_t u = (uint32_t)a; int32_t i = (int32_t)a; int8_t c = (int8_t)a; return (int)((a >> by) ^ (a << by)) + (int)(u >> (by & 31)) - (i >> (by & 31)) + (c * i) % 1000 + (int)(u / 7u) + i / -3; }
/* --- */
void enum_casts(int64_t x) {
    printf("%d %d %d %d %d ", (int64_t)(enum Tiny)x == x, (int64_t)(enum Sign)x == x, (int64_t)(enum Shade)x == x, (int64_t)(enum Small16)x == x, (int64_t)(enum Fits8)x == x);
    printf("%d %d %d %d %d %d %d\n", ((enum Tiny)x < 0) != (x < 0), ((enum Sign)x < 0) != (x < 0), ((enum Shade)x < 0) != (x < 0), (int)sizeof(enum Tiny), (int)sizeof(enum Small16), (int)sizeof(enum Fits8), (int)(enum Sign)x);
}
/* --- */
int main(void) {
    Mixed m = mixed(1.5, 3, (Mixed){2, 10}); Floats f = floats((Floats){1, 2, 3}, 4); Small s = small((Small){{1, 100, 3}}, 1); Big b = {{1, 2, 3, 4, 5}, true};
    printf("%g %d %g %g %g %d %d %d\n", m.d, m.i, (double)f.x, (double)f.y, (double)f.z, s.c[0], s.c[1], s.c[2]);
    b = big(b, 2, pair_of(50, 8)); printf("%lld %lld %d\n", (long long)b.v[2], (long long)big(b, 0, (Pair){1, 2}).v[0], b.last);
    for (int i = 0; i < 3; i++) { Tagged t = tagged(i); printf("%d %lld %d\n", t.tag, i < 2 ? (long long)t.as.i : 0, i == 2 ? t.as.both.p == (void *)&nested : 0); }
    printf("%g\n", many(1, 2, 3, 4, (Pair){5, 6}, b, 7, 8, 9, f, 10, 11, 12));
    printf("%d %d\n", by_table(ops, 0, 5), by_table(ops, 1, 5));
    for (int i = -4; i < 30; i += 5) printf("%d %d ", walk(i), choose(i));
    printf("%d %d\n", choose(1), choose(1000000));
    printf("%lld %lld\n", (long long)unsigned_ones(3, ~0ull), (long long)unsigned_ones(4000000000u, 12345));
    converts(-3.75, 18446744073709551615ull, -9007199254740993ll, 1.5f); converts(1e10, 9223372036854775809ull, 5, -2.25f); converts(0, 7, 0, 0);
    logic(1, 2); logic(0, 0); logic(3, 0); deep(3); updates();
    overflows(9223372036854775807ll, 2147483647); overflows(3, -2147483647 - 1);
    printf("%d %d %d %d\n", counted(1), counted(2), on_this_thread(3), on_this_thread(3)); printf("%lld\n", (long long)together()); atomics();
    for (int i = 0; i < 40; i += 7) printf("%d ", wide_shifts(0x123456789abcdefll * (i - 9), i)); printf("\n");
    for (int i = 0; i < 6; i++) enum_casts((int64_t[]){300, -1, 3000000000ll, 199, -150, 70000}[i]);
    printf("%d %d\n", big_frame(1), big_frame(0)); texts(); printf("%lld\n", (long long)(numbers[0] + numbers[1] + numbers[2] + numbers[3]));
}
