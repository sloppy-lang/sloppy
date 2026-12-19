#include <stdint.h>
#include <stdbool.h>

// Macros that take arguments, which have no symbol: a program calls each by its name, as C does.
typedef struct Box Box;
Box *box_new(int64_t v);
int64_t box_get(Box *b);
void box_free(Box *b);
void box_add(Box *b, int64_t v);
int64_t scaled(int64_t a);
long slow_add(long a, long b);
int64_t counted(void);
void count_by(int n);

#define shout(a) ((int64_t)(a) + 1000)
#define scaled(a) (scaled)((a) + 1)
#define pick(s, n) ((n) ? (s) : "none")
#define half(x) ((x) / 2.0)
#define third(x) ((float)(x) / 3.0f)
#define is_even(n) ((n) % 2 == 0)
#define BOX_TWICE(b) (box_get(b) * 2)
#define BOX_BUMP(b, v) box_add((b), (v))
#define COUNT(n) count_by(n)
#define CLAMP8(x) ((unsigned char)((x) > 255 ? 255 : (x) < 0 ? 0 : (x)))
#define SIGNED_HALF(x) ((short)((x) / 2))
#define SLOW_ADD(a, b) slow_add((a), (b))
#define WIDE(x) ((uint64_t)(x) << 33)
