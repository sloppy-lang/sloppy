#include <string.h>
#include "notebook.h"

static SlString *kept;

SlString *notebook_title(const SlString *note) {
    const char *end = memchr(note->bytes, '\n', (size_t)note->len);
    return sl_string_copy(note->bytes, end ? end - note->bytes : note->len);
}

void notebook_keep(SlString *note) {
    sl_retain(note);
    if (kept) sl_release(kept);
    kept = note;
}

SlString *notebook_kept(void) {
    if (kept) sl_retain(kept);
    return kept;
}
