#include "extern_enum_numbers.h"

enum Shade shade_next(enum Shade s) { return s == SHADE_DARK ? SHADE_LIGHT : SHADE_DARK; }
enum Sign sign_flip(enum Sign s) { return (enum Sign)-s; }
sign_t sign_again(sign_t s) { return (sign_t)(s * 2); }
enum Tiny tiny_echo(enum Tiny t) { return (enum Tiny)(t + 1); }
enum Wide wide_twice(enum Wide w) { return (enum Wide)(w * 2); }
level_t level_up(level_t l) { return l == LEVEL_LOW ? LEVEL_HIGH : LEVEL_LOW; }
void shade_out(enum Shade *s, int n) { *s = n > 0 ? SHADE_LIGHT : SHADE_DARK; }
void sign_bump(enum Sign *s) { *s = (enum Sign)(*s - 1); }
