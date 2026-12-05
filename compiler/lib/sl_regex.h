/* What `import std/regex` keeps in C. See lib/regex.slop. */
#ifndef SL_REGEX_H
#define SL_REGEX_H

#include "sloppy.h"

/* A pattern compiled to bytes only `find` understands, so it can be held as immutable data and captured by a task. NULL if invalid; `error` says why. */
SlString *sl_regex_compile(const SlString *pattern);
SlString *sl_regex_error(void);
int64_t sl_regex_groups(const SlString *program);
SlString *sl_regex_name(const SlString *program, int64_t group); /* NULL for a group that has no name */
bool sl_regex_can_skip(const SlString *program, int64_t group); /* whether a match can leave the group out */

/* The leftmost match that starts at or after `from`, in time proportional to program size times text size. With `groups` false, only the whole match's bounds are kept. */
bool sl_regex_find(const SlString *program, const SlString *text, int64_t from, bool groups);
int64_t sl_regex_at(int64_t slot); /* from the last `find`: 2n is where group n starts and 2n + 1 where it ends, or -1 if it took no part */
int64_t sl_regex_next(const SlString *text, int64_t at); /* where the character after the one at `at` starts */

#endif
