#include <stdint.h>

// Enums C makes `unsigned int`, `int`, a byte and 64 bits, one with no tag that a typedef names, and one a typedef names again.
enum Shade { SHADE_DARK, SHADE_LIGHT = 7 };
enum Sign { SIGN_NEG = -3, SIGN_POS = 3 };
enum __attribute__((packed)) Tiny { TINY_ZERO, TINY_TOP = 200 };
enum Wide { WIDE_SMALL = 1, WIDE_BIG = 5000000000 };
typedef enum { LEVEL_LOW = 1, LEVEL_HIGH = 9 } level_t;
typedef enum Sign sign_t;

enum Shade shade_next(enum Shade s);
enum Sign sign_flip(enum Sign s);
sign_t sign_again(sign_t s);
enum Tiny tiny_echo(enum Tiny t);
enum Wide wide_twice(enum Wide w);
level_t level_up(level_t l);
void shade_out(enum Shade *s, int n);
void sign_bump(enum Sign *s);
