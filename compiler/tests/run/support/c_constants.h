/* For c_constants.slop: C's constants as a header gives them, a macro of each kind, an enum's, a `static const` and a variable C changes. */
#ifndef C_CONSTANTS_H
#define C_CONSTANTS_H
#include <stdint.h>
/* A system header with macros of its own that aren't values, as `__MALLOC_DEPRECATED`, which preparation leaves out. */
#include <malloc.h>

#define CC_COUNT 12
#define CC_MASK 0xFFFFFFF0u
#define CC_NEGATIVE (-7)
#define CC_NAME "constants"
#define CC_RATIO 2.5
#define CC_TYPE int /* a macro that isn't a value */
#define CC_EMPTY
enum cc_level { CC_LOW = 1, CC_HIGH = 40 };
static const double cc_third = 1.0 / 3.0;
static const int64_t cc_big = 5000000000;
extern int cc_counter;

void cc_bump(void);
#endif
