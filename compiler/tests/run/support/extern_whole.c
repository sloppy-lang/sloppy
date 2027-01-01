#include <stdio.h>
#include <string.h>
#include "extern_whole.h"

int64_t whole_length(const SlString *text) { return text->len; }

/* Room for `n` bytes that a string can take, with the 0 that each has after its last. */
static char *room_for(int64_t n) {
    char *made = sl_buf_alloc((size_t)n + 1);
    made[n] = 0;
    return made;
}

SlString *whole_reversed(SlString *data) {
    char *made = room_for(data->len);
    for (int64_t i = 0; i < data->len; i++) made[i] = data->bytes[data->len - 1 - i];
    return sl_string_take(made, data->len);
}

SlString *whole_joined(const SlString *a, const SlString *b) {
    if (!a && !b) return NULL;
    const int64_t before = a ? a->len : 0, after = b ? b->len : 0;
    char *made = room_for(before + after);
    if (a) memcpy(made, a->bytes, (size_t)before);
    if (b) memcpy(made + before, b->bytes, (size_t)after);
    return sl_string_take(made, before + after);
}

SlString *whole_back(SlString *text) {
    sl_retain(text);
    return text;
}

static SlString *kept;

static void keep_none(void) {
    if (kept) sl_release(kept);
    kept = NULL;
}

void whole_keep(SlString *text) {
    static bool ends;
    if (!ends) sl_at_end(keep_none);
    ends = true;
    sl_retain(text);
    keep_none();
    kept = text;
}

SlString *whole_kept(void) {
    SlString *was = kept;
    kept = NULL;
    return was;
}

SlString *whole_before(const SlString *text, const SlString *mark, int64_t *at) {
    *at = sl_string_index_of(text, mark, 0);
    return sl_string_copy(text->bytes, *at < 0 ? text->len : *at);
}

SlString *whole_taken(const SlString *data, int64_t *left) {
    *left = data->len > 2 ? data->len - 2 : 0;
    return data->len ? sl_string_copy(data->bytes, data->len - *left) : NULL;
}

int64_t whole_slow_sum(const SlString *data, const SlString *more, int64_t *longest) {
    int64_t sum = 0;
    for (int64_t i = 0; i < data->len; i++) sum += (unsigned char)data->bytes[i];
    *longest = data->len;
    if (!more) return sum;
    for (int64_t i = 0; i < more->len; i++) sum += (unsigned char)more->bytes[i];
    if (more->len > data->len) *longest = more->len;
    return sum;
}

SlString *whole_scaled(const SlString *name, WholeScale scale, double value) {
    const double scaled = scale.by * value + scale.plus;
    char said[32];
    const int n = snprintf(said, sizeof said, " %g", scaled < scale.most ? scaled : scale.most);
    char *made = room_for(name->len + n);
    memcpy(made, name->bytes, (size_t)name->len);
    memcpy(made + name->len, said, (size_t)n);
    return sl_string_take(made, name->len + n);
}
