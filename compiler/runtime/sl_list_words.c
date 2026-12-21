/* What the runtime's C puts in a list of strings, for a program compiled from its IR on wasm32, whose lists hold 8-byte words where C's
 * addresses are 4 bytes: the address in the low half and 0 above it. The runtime's own (`sl_string_split` and the rest, in sloppy.c) fill a
 * list as the C generator lays it out, so each of these has it fill one of those and moves what it put there into the program's. Sorting by
 * strings reads their addresses 8 bytes apart.
 * `sloppy emit-ll` calls these in their place (lab_ll_build), and site/objects.sh compiles this for the page. Once nothing is compiled
 * through C, the functions in sloppy.c can fill such a list themselves, and this goes. */
#include <stdlib.h>
#include <string.h>
#include "sloppy.h"

typedef struct {
    SlStringList list;
    SlString *room[8];
} SlNarrowList;

/* An empty list of C's addresses, its first items inside it as a list literal has them. */
#define SL_NARROW(name) SlNarrowList name = {.list = {.cap = 8}}; name.list.items = name.room

static void sl_widen(SlNarrowList *from, SlStringList *out) {
    for (int64_t i = 0; i < from->list.length; i++) {
        if (out->length == out->cap) out->items = sl_list_grow(out->items, &out->cap, out + 1, sizeof(uint64_t));
        ((uint64_t *)out->items)[out->length++] = (uintptr_t)from->list.items[i];
    }
    if (from->list.items != from->room) sl_buf_free(from->list.items);
}

void sl_string_split_words(const SlString *s, bool lines, SlStringList *out) {
    SL_NARROW(narrow);
    sl_string_split(s, lines, &narrow.list);
    sl_widen(&narrow, out);
}

void sl_string_split_on_words(const SlString *s, const SlString *sep, SlStringList *out) {
    SL_NARROW(narrow);
    sl_string_split_on(s, sep, &narrow.list);
    sl_widen(&narrow, out);
}

SlString *sl_list_dir_words(SlString *path, bool marked, SlStringList *out, SlBlocking on) {
    SL_NARROW(narrow);
    SlString *error = sl_list_dir(path, marked, &narrow.list, on);
    sl_widen(&narrow, out);
    return error;
}

/* sl_sort_order, with each string's key 8 bytes as the IR writes it; the rest are 8 bytes in C too. Two with the same key stay as they were. */
int64_t *sl_sort_order_words(void *keys, int64_t n, SlSortKey by) {
    if (by != SL_SORT_STRING) return sl_sort_order(keys, n, by);
    uint64_t const *key = keys;
    int64_t *order = (int64_t *)keys + n + 1, *scratch = order + n + 1;
    for (int64_t i = 0; i < n; i++) order[i] = i;
    for (int64_t width = 1; width < n; width *= 2) {
        for (int64_t lo = 0; lo < n; lo += 2 * width) {
            int64_t mid = lo + width < n ? lo + width : n, hi = lo + 2 * width < n ? lo + 2 * width : n;
            int64_t i = lo, j = mid, k = lo;
            while (i < mid && j < hi) {
                SlString *a = (SlString *)(uintptr_t)key[order[j]], *b = (SlString *)(uintptr_t)key[order[i]];
                scratch[k++] = sl_string_cmp(a, b) < 0 ? order[j++] : order[i++];
            }
            while (i < mid) scratch[k++] = order[i++];
            while (j < hi) scratch[k++] = order[j++];
        }
        int64_t *swap = order; order = scratch; scratch = swap;
    }
    return order;
}
