#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <stdlib.h>
#include <setjmp.h>
#include <wchar.h>
#include <stdarg.h>
extern _Thread_local int here;
typedef struct Bits { unsigned a : 3, b : 5; int c : 20; } Bits;
typedef struct __attribute__((packed)) Packed { char a; int b; } Packed;
typedef struct Wide { char a; _Alignas(32) int b; } Wide;
typedef struct Aligned { char a; int b __attribute__((aligned(16))); } Aligned;
typedef struct Flex { int n; int v[]; } Flex;
typedef struct Empty { } Empty;
typedef struct Long { long double d; } Long;
typedef struct Uni { union { float f; int i; } u; double d; } Uni;
typedef struct OneF { float f; } OneF; typedef struct F3I { float a, b, c; int d; } F3I;
typedef enum Neg { MINUS = -2, ZERO, ONE } Neg;
typedef enum __attribute__((packed)) Tiny { T0, T1 } Tiny;
typedef struct Middle { char a; int b __attribute__((aligned(16))); char c; short d; } Middle;
#pragma pack(push, 1)
typedef struct Tight { char a; int b; struct { char x; double y; } in; } Tight;
#pragma pack(pop)
#pragma pack(2)
typedef struct Two { char a; int b; } Two;
#pragma pack()
typedef struct Loose { char a; int b; } Loose;
typedef struct Holds { char a; Packed p; int z; } Holds;
typedef enum Vast { FEW = 1, MANY = 0x90000000, MOST = 0x700000000 } Vast;
typedef enum High { TOP = 0x80000000u } High;
typedef union Either { int *i; const char *c; } Either __attribute__((transparent_union));
typedef int Four __attribute__((vector_size(16)));
int other_way(int a, int b) __attribute__((ms_abi)); int either(Either e); extern int maybe(int) __attribute__((weak));
typedef int Grid[2][3];
typedef int (*Fn)(int); typedef Fn (*Pick)(int);
static inline int counted(void) { static int n; return ++n; }
static inline int named(void) { return (int)strlen(__func__); }
static int hidden = 5;
static inline int bump(void) { return ++hidden; }
int up(int); int down(int); Fn pick(int); int sumv(int, ...);
void t1(void); void t2(void); void t3(void); void t4(void); void t5(void); void t6(void); void t7(void); void t8(void); void t9(void); void t10(void); void t11(void); void t12(void); void t13(void); void t14(int); void t15(void); void t16(void); void t17(void); void t18(void); void t19(void); void t20(void); void t21(void); void t22(void); void t23(void); void t24(void); void t25(void); void t26(void); void t27(void); void t28(void); void t29(void); void t30(void); void t31(void); void t32(void); Uni un(Uni); OneF onef(OneF); F3I f3i(F3I, OneF);
/* --- */
void t1(void) { Bits b = {1, 2, 3}; b.c = -7; b.a += 9; printf("bits %d %d %d %zu\n", b.a, b.b, b.c, sizeof b); }
/* --- */
void t2(void) { Packed p = {1, 2}; printf("packed %zu %d\n", sizeof p, p.b); }
/* --- */
void t3(void) { Wide w = {1, 2}; Aligned a = {3, 4}; printf("aligned %zu %zu %d %d\n", sizeof w, sizeof a, w.b, a.b); }
/* --- */
void t4(void) { Flex *f = malloc(sizeof(Flex) + 8); f->n = 2; f->v[0] = 4; f->v[1] = 5; printf("flex %zu %d\n", sizeof(Flex), f->v[f->n - 1]); free(f); }
/* --- */
void t5(void) { Long l = {1.5L}; printf("long %zu %d\n", sizeof l, (int)(l.d * 2)); }
/* --- */
int up(int x) { return x + 1; }
/* --- */
int down(int x) { return x - 1; }
/* --- */
Fn pick(int x) { return x ? up : &down; }
/* --- */
void t6(void) { Pick p = pick; printf("pick %d %d %d\n", p(1)(5), (*p(0))(5), (**p)(1)(1)); }
/* --- */
void t7(void) { Neg n = MINUS; printf("enum %d %d %d %zu %zu\n", n, n < 0, ONE, sizeof(Neg), sizeof(Tiny)); }
/* --- */
void t8(void) { Grid g = {{1, 2, 3}, {4, 5, 6}}; int (*r)[3] = g; printf("grid %d %d %d %zu\n", g[1][2], r[1][0], *(*(g + 1) + 1), sizeof g[0]); }
/* --- */
void t9(void) { int n = 3; int v[n]; v[2] = 8; printf("vla %d %zu\n", v[2], sizeof v); }
/* --- */
void t10(void) { int x = 5; __asm__("nop"); __asm__ volatile("addl $1, %0" : "+r"(x)); printf("asm %d\n", x); }
/* --- */
void t11(void) { int a[10] = {[2 ... 4] = 7, 8}; printf("range %d %d %d\n", a[3], a[5], a[6]); }
/* --- */
void t12(void) { for (int i = 0; i < 9; i += 2) switch (i) { case 1 ... 4: printf("low "); break; default: printf("other "); } printf("\n"); }
/* --- */
void t13(void) { int z = 0, n = 0; printf("elvis %d %d\n", z ?: 9, ++n ?: 3); printf("%d\n", n); }
/* --- */
void t14(int k) { static void *const to[] = {&&a, &&b}; goto *to[k]; a: printf("a\n"); return; b: printf("b\n"); }
/* --- */
void t15(void) { printf("counted %d %d\n", counted(), named()); bump(); printf("%d\n", bump()); }
/* --- */
void t16(void) { printf("chars %d %d %d %d %zu %d\n", '\377', '\x80', L'a', 'ab', sizeof L"abc", u8"x"[0]); }
/* --- */
void t17(void) { printf("nums %g %d %u %lu %d %d\n", 0x1.8p3, 010, 0xffffffff, 0xffffffffffu + 1, -1 < 0u, 2147483648 > 0); }
/* --- */
void t18(void) { jmp_buf b; volatile int n = 0; if (setjmp(b) == 0) { n = 5; longjmp(b, 1); } else printf("jump %d\n", n); }
/* --- */
Uni un(Uni u) { u.u.i += 1; u.d *= 2; return u; }
/* --- */
OneF onef(OneF f) { f.f += 1; return f; }
/* --- */
F3I f3i(F3I a, OneF o) { a.d += (int)o.f; a.b = a.c; return a; }
/* --- */
void t19(void) { Uni u = un((Uni){{.i = 4}, 1.5}); F3I f = f3i((F3I){1, 2, 3, 4}, onef((OneF){2})); printf("abi %d %g %g %g %d\n", u.u.i, u.d, (double)f.a, (double)f.b, f.d); }
/* --- */
int sumv(int n, ...) { va_list a; va_start(a, n); int s = 0; while (n--) s += va_arg(a, int); va_end(a); return s; }
/* --- */
void t20(void) { printf("variadic %d %d\n", sumv(3, 1, 2, 3), sumv(8, 1, 2, 3, 4, 5, 6, 7, 8)); float f = 1.5f; printf("%g %c %hhd %ld %s\n", f, 'x', (signed char)300, -5L, (char *)"s"); }
/* --- */
void t21(void) { volatile int v = 3; const volatile int *p = &v; int a = v++ + 1; register int r = *p; printf("volatile %d %d\n", a, r); }
/* --- */
void t22(void) { int x = 1; { int x = 2; { extern int up(int); printf("scope %d %d\n", x, up(x)); } } typedef short T; T y = (T)70000; printf("%d %d %zu\n", x, y, sizeof(T)); }
/* --- */
void t23(void) { Empty e; (void)e; struct { int a; struct { int b; }; } s = {1, {2}}; printf("anon %d %zu\n", s.b, sizeof e); }
/* --- */
void t24(void) { unsigned char c = 200; signed char s = (signed char)c; printf("promote %d %d %d %d\n", c << 1, s >> 1, (unsigned char)(c + c), ~c); printf("%d %d\n", (c + 100) > 255, -s); long long m = -9223372036854775807ll - 1; printf("%lld %lld\n", m / 2, m % 10); }
/* --- */
void t25(void) { printf("sizes %zu %zu %zu %zu %zu\n", sizeof(long), sizeof(int *[3]), sizeof(int (*)[3]), sizeof 1.0f, _Alignof(double)); char a[] = "abc"; char b[2] = "xy"; printf("%zu %c %d\n", sizeof a, b[1], "abc" == 0); }
/* --- */
void t26(void) { __auto_type q = 5ll; __typeof__(q) w = q * 2; printf("auto %zu %lld\n", sizeof w, w); int i = 0; i = i++ * 0 + 4, i += 2; printf("%d\n", i); }
/* --- */
void t27(void) { Middle m = {1, 2, 3, 4}; printf("middle %zu %d %d %d\n", sizeof m, m.b, m.c, m.d); }
/* --- */
void t28(void) { Tight t = {1, 2, {3, 4.5}}; Two w = {5, 6}; Loose l = {7, 8}; printf("pack %zu %zu %zu %g %d\n", sizeof t, sizeof w, sizeof l, t.in.y, w.b); }
/* --- */
void t29(void) { Holds h = {1, {2, 3}, 4}; printf("holds %zu %d %d\n", sizeof h, h.p.b, h.z); }
/* --- */
void t30(void) { printf("wide %zu %zu %d %d\n", sizeof(Vast), sizeof(High), MANY > 0, TOP > -1); printf("%zu %zu\n", sizeof(FEW), sizeof(MANY)); }
/* --- */
__attribute__((ms_abi)) int other_way(int a, int b) { return a * 10 + b; }
/* --- */
int either(Either e) { return *e.i; }
/* --- */
void t31(void) { int x = 3; printf("called %d %d\n", other_way(1, 2), either(&x)); }
/* --- */
void t32(void) { Four v = {1, 2, 3, 4}; v += v; printf("vector %d %zu %d\n", v[2], sizeof v, maybe ? 1 : 0); }
/* --- */
int main(void) { t1(); t2(); t3(); t4(); t5(); t6(); t7(); t8(); t9(); t10(); t11(); t12(); t13(); t14(0); t14(1); t15(); t16(); t17(); t18(); t19(); t20(); t21(); t22(); t23(); t24(); t25(); t26(); t27(); t28(); t29(); t30(); t31(); t32(); }
