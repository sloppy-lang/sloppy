/* The C half of blob.slop. The first functions keep to SlBytes's rules in sloppy.h, and those after `blob_twice` break one each. */
#include "blob.h"

#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static void nap(int64_t ms) {
    struct timespec t = {(time_t)(ms / 1000), (long)(ms % 1000) * 1000000};
    while (nanosleep(&t, &t) != 0) {}
}

int64_t blob_sum(SlBytes data) {
    int64_t sum = 0;
    for (int64_t i = 0; i < data.len; i++) sum += data.data[i];
    return sum;
}

int64_t blob_length_or(SlBytes data, int64_t none) { return data.data ? data.len : none; }

SlBytes blob_reversed(SlBytes data) {
    uint8_t *out = sl_bytes_alloc(data.len);
    if (!out) return (SlBytes){NULL, 0};
    for (int64_t i = 0; i < data.len; i++) out[i] = data.data[data.len - 1 - i];
    return (SlBytes){out, data.len};
}

SlBytes blob_filled(int64_t byte, int64_t count) {
    uint8_t *out = sl_bytes_alloc(count);
    if (!out) return (SlBytes){NULL, 0};
    memset(out, (int)byte, (size_t)count);
    return (SlBytes){out, count};
}

/* `None` for nothing, as a `Bytes?`. */
SlBytes blob_unless_empty(SlBytes data) {
    if (data.len == 0) return (SlBytes){NULL, 0};
    uint8_t *out = sl_bytes_alloc(data.len);
    memcpy(out, data.data, (size_t)data.len);
    return (SlBytes){out, data.len};
}

/* Room for all of it, and only the first `keep` returned, as C that guesses a size too big does. */
SlBytes blob_kept(SlBytes data, int64_t keep) {
    uint8_t *out = sl_bytes_alloc(data.len);
    memcpy(out, data.data, (size_t)data.len);
    return (SlBytes){out, keep};
}

/* Room that doubles as it's filled, with what was in it kept each time. */
SlBytes blob_grown(int64_t count) {
    int64_t room = 1;
    uint8_t *out = sl_bytes_alloc(room);
    for (int64_t i = 0; i < count; i++) {
        if (i == room) {
            room *= 2;
            out = sl_bytes_grow(out, room);
            if (!out) return (SlBytes){NULL, 0};
        }
        out[i] = (uint8_t)(i % 251);
    }
    /* Room that's given up on goes back. */
    sl_bytes_free(sl_bytes_alloc(100));
    sl_bytes_free(NULL);
    return (SlBytes){out, count};
}

/* Many rooms out at once, all but the last given back, so what knows they're room has to keep each of them as it grows. */
SlBytes blob_many(int64_t count) {
    uint8_t *rooms[1000];
    if (count < 1 || count > 1000) return (SlBytes){NULL, 0};
    for (int64_t i = 0; i < count; i++) {
        rooms[i] = sl_bytes_alloc(1);
        rooms[i][0] = (uint8_t)i;
    }
    for (int64_t i = 0; i < count - 1; i++) sl_bytes_free(rooms[i]);
    return (SlBytes){rooms[count - 1], 1};
}

SlBytes blob_nothing(void) { return (SlBytes){NULL, 0}; }

/* These read the bytes only after waiting, so if they'd been freed or moved meanwhile, ASan would say so. */
int64_t blob_slow_sum(SlBytes data, int64_t ms) {
    nap(ms);
    return blob_sum(data);
}

SlBytes blob_slow_reversed(SlBytes data, int64_t ms) {
    nap(ms);
    return blob_reversed(data);
}

/* The same room, returned twice. */
SlBytes blob_twice(void) {
    static uint8_t *last;
    if (!last) {
        last = sl_bytes_alloc(3);
        memcpy(last, "abc", 3);
    }
    return (SlBytes){last, 3};
}

/* What it was lent, as if it were its own. */
SlBytes blob_lent_back(SlBytes data) { return data; }

/* More than it asked for room for. */
SlBytes blob_too_long(void) {
    uint8_t *out = sl_bytes_alloc(4);
    memcpy(out, "abcd", 4);
    return (SlBytes){out, 8};
}

/* From inside the room, not its start. */
SlBytes blob_from_the_middle(void) {
    uint8_t *out = sl_bytes_alloc(64);
    memset(out, 'x', 64);
    return (SlBytes){out + 32, 8};
}

/* What these return isn't room, or isn't any more. Nothing may read at it to find that out: before a malloc of 1 MiB is the start of its own mapping, and a
 * page after one that isn't mapped is as bad. The last malloc is kept here, so it isn't a leak. */
static void *stray;

SlBytes blob_malloced(int64_t size) {
    uint8_t *p = malloc((size_t)size);
    memset(p, 'm', (size_t)size);
    free(stray);
    stray = p;
    return (SlBytes){p, 4};
}

SlBytes blob_page_start(void) {
    long page = sysconf(_SC_PAGESIZE);
    uint8_t *two = mmap(NULL, (size_t)page * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (two == MAP_FAILED) abort();
    munmap(two, (size_t)page);
    memset(two + page, 'p', 16);
    return (SlBytes){two + page, 4};
}

SlBytes blob_freed(int64_t size) {
    uint8_t *p = sl_bytes_alloc(size);
    memset(p, 'f', (size_t)size);
    sl_bytes_free(p);
    return (SlBytes){p, 4};
}

/* The room's old place, after `grow` moved it. The new place is given back first. */
SlBytes blob_grown_away(void) {
    uint8_t *p = sl_bytes_alloc(8);
    memset(p, 'g', 8);
    sl_bytes_free(sl_bytes_grow(p, 1 << 20));
    return (SlBytes){p, 4};
}

/* Keeps the pointer it was lent, which it mustn't, to read it after the call. */
static SlBytes kept;
void blob_keep(SlBytes data) { kept = data; }
int64_t blob_kept_sum(void) { return blob_sum(kept); }

/* A string is lent as C's own, which ends at a 0, so every string has one after its bytes, `Bytes` frozen from a `MutBytes` and then read as text too. */
int64_t blob_text_length(const char *text) { return (int64_t)strlen(text); }

/* Keeps where a `MutBytes` has its bytes, and says whether that's where a string has them: one that was frozen without a copy does. */
static const void *noted;
void blob_note(const uint8_t *data) { noted = data; }
bool blob_is_noted(const char *text) { return text == noted; }
