/* What `import std/watch` keeps in C. See lib/watch.slop. */
#ifndef SL_WATCH_H
#define SL_WATCH_H

#include "tasks.h"

typedef struct SlWatch SlWatch;

SlWatch *sl_watch_new(void);
void sl_watch_free(SlWatch *w);
bool sl_watch_usable(SlWatch *w); /* false without inotify, or if the system won't give out another */
int64_t sl_watch_add(SlWatch *w, const SlString *directory); /* what events about it are marked with, or -1 */
void sl_watch_remove(SlWatch *w, int64_t watch);
/* Parks up to `ns` for the next event, or with no limit if `ns` is negative. False if none came. */
bool sl_watch_next(SlWatch *w, int64_t ns);
int64_t sl_watch_now(void);
int64_t sl_watch_event(SlWatch *w); /* of the last `next`: its watch */
int64_t sl_watch_kind(SlWatch *w); /* 0 made, 1 changed, 2 gone, 3 the directory itself went, 4 events were lost */
bool sl_watch_is_dir(SlWatch *w);
SlString *sl_watch_name(SlWatch *w);

#endif
