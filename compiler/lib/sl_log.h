/* What `import std/log` keeps outside Sloppy: which levels are on, what's been set up, and writing that can't hold up the program. See lib/sl_log.c. */
#ifndef SL_LOG_H
#define SL_LOG_H

#include "sloppy.h"

/* 0 for trace, up to 4 for error, and 5 is off. */
bool sl_log_enabled(const SlString *logger, int64_t level);
int64_t sl_log_rule(const SlString *logger); /* the level its nearest rule says, or info if none does */
void sl_log_rules(const SlString *rules); /* replaces the rules from code, with `SLOPPY_LOG` still on top */
void sl_log_unruled(int64_t level); /* what a logger no rule covers produces */

/* What `setup` made, held here so any task can reach it. `sl_log_install` takes over both references, and `sl_log_config` returns a new one, or NULL. Both are
 * released at the end of the program. */
void *sl_log_config(void);
bool sl_log_other_core(void); /* whether this is a task on another core, where nothing's installed by asking for it */
bool sl_log_first_complaint(void); /* whether this is the first time something from outside has been found wrong */
void sl_log_install(void *config, void *flush);

bool sl_log_colors(void); /* whether stdout gets color, as the runtime decides it for `print` too */
int64_t sl_log_now(void); /* nanoseconds since 1970 */
SlString *sl_log_stamp(int64_t nanos, bool utc);

void sl_log_stdout(const SlString *line);
void sl_log_stdout_flush(void);
/* The same `path` is the same file, however many times it's set up. `rotate` is 0 for never, 1 for daily and 2 for by size. */
int64_t sl_log_file(const SlString *path, int64_t rotate, int64_t size, int64_t keep);
void sl_log_file_write(int64_t file, const SlString *line);
void sl_log_wait(int64_t file);
bool sl_log_ending(void);

#endif
