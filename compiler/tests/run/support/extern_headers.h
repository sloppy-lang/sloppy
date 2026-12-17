#include <stdint.h>
#include <stdbool.h>
typedef struct Thing Thing;
int64_t plain(int64_t a);
int narrow_back(int64_t a);
unsigned narrow_unsigned(int64_t a);
int64_t narrow_in(int a);
bool flag_of(int64_t a);
int int_flag(int64_t a);
double half(double a);
int64_t from_float(float a);
double widen(int64_t a);
const char *say(const char *s);
static inline int64_t hidden(int64_t a) { return a * 3; }
static int64_t hidden_too(int64_t a) { return a * 5; }
#define shout(a) ((int64_t)(a) + 1000)
int64_t masked(int64_t a);
#define masked(a) (masked)((a) + 7)
int64_t renamed(int64_t a) __asm__("other_name");
int64_t many(int64_t n, ...);
int64_t eight(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h);
double mixed(double a, int64_t aa, double b, int64_t bb, double c, int64_t cc, double d, int64_t dd, double e, int64_t ee, double f, int64_t ff, double g, int64_t gg, double h, int64_t hh, double i, int64_t ii, double j, int64_t jj, bool last);
Thing *thing_new(int64_t a);
int64_t thing_get(Thing *t);
void thing_free(Thing *t);
