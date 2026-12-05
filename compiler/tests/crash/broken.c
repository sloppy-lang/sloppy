#include "sloppy.h"
#include "tasks.h"

#include "broken.h"

void broken_channel(void) {
    int64_t item = 1;
    SlChan *c = sl_chan_new(2, sizeof item, NULL);
    c->count = 3;
    sl_chan_try_send(c, &item);
}

void broken_scope(void) {
    SlScope *s = sl_scope_new();
    s->first = sl_current_task();
    sl_scope_end(s, false);
}

void broken_descriptor(void) { sl_fd_wait(-1, false, 0); }

/* The two are the same size, so the second goes onto the list in front of the first, whose link is where its count was. */
void broken_freed(void) {
    SlString *first = sl_string_copy("one", 3), *second = sl_string_copy("two", 3);
    sl_release(first);
    first->h.rc++;
    sl_release(second);
}

void broken_length(void) { sl_string_copy("backwards", -1); }
