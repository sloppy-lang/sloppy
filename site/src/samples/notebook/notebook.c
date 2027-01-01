#include <string.h>
#include "notebook.h"

static SlString *kept;

SlString *notebook_title(const SlString *note) {
    const char *end = memchr(note->bytes, '\n', (size_t)note->len);
    return sl_string_copy(note->bytes, end ? end - note->bytes : note->len);
}

static void release_kept(void) {
    sl_release(kept);
}

void notebook_keep(SlString *note) {
    if (!kept) sl_at_end(release_kept);
    sl_retain(note);
    sl_release(kept);
    kept = note;
}

SlString *notebook_kept(void) {
    sl_retain(kept);
    return kept;
}
