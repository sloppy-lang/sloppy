/* WASI has no signals, so no mask for sigsetjmp to save: these are setjmp and longjmp. Included before everything else, with -include. */
#include <setjmp.h>
#define sigjmp_buf jmp_buf
#define sigsetjmp(env, save) setjmp(env)
#define siglongjmp longjmp
