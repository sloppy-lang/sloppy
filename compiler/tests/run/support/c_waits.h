/* C that waits by the functions in sloppy.h, as a package for a database would: both ends of a connection, in one program. */
#ifndef C_WAITS_H
#define C_WAITS_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "sloppy.h" /* `SlBytes` */

int ends_open(void); /* one end of a new connection, which doesn't block */
int ends_other(int end);
void ends_close(int end); /* only this one, and nobody else is told */

/* Each returns how many bytes it had once it's done, or minus an `errno`, which is ECANCELED if the task was cancelled. `ends_last` is what the last one returned, for
 * when the task stopped with it. */
int64_t ends_read(int end, int64_t count, int64_t ms); /* until it has as many, the other end hangs up, or nothing comes for `ms`, which below 0 is no limit */
int64_t ends_write(int end, int64_t count);
int64_t ends_ask(int end, int64_t ms); /* sends a question and waits for its answer. If the task is cancelled it sends another byte, and waits for that one's anyway */
int64_t ends_last(void);

/* Which came first: 1 if it can be read, 2 if it can be written, 3 if both can, or 0 if nothing did for `ms`. */
int ends_either(int end, int64_t ms);

bool wait_ms(int64_t ms);
bool wait_turns(int64_t count);
bool wait_for_call(int64_t ms);
int64_t waited_ms(int64_t ms); /* by `sl_now_ns` */
int64_t blocking_wait_ms(int64_t ms);

/* Each waits `ms`, and returns nothing if its task was cancelled meanwhile, or with `anyway` what it returns otherwise. `things_live` is how many haven't been freed. */
typedef struct Thing Thing;
Thing *thing_after(int64_t ms, bool anyway);
Thing *thing_maybe(int64_t ms, bool anyway);
void thing_free(Thing *thing); /* waits too */
char *text_after(int64_t ms, bool anyway);
void text_free(char *text);
SlBytes bytes_after(int64_t ms, bool anyway);
size_t size_after(int64_t ms, bool anyway);
size_t size_beside(int64_t ms, bool anyway, char **text, Thing **thing);
char *text_beside(int64_t ms, bool anyway, char **text, Thing **thing);
int64_t things_live(void);
int64_t frees_told(void); /* how often `thing_free` was told that its task was cancelled */
#endif
