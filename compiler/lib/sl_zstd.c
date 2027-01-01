/* `import std/zstd`'s decoder, around zstd's own in lib/zstd. See sl_zstd.h. */
#include "sl_zstd.h"
#include "sl_zstd_own.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma clang attribute push(__attribute__((internal_linkage)), apply_to = function)
#include "zstd/common/entropy_common.c"
#include "zstd/common/error_private.c"
#include "zstd/common/fse_decompress.c"
#include "zstd/common/xxhash.c"
#include "zstd/common/zstd_common.c"
#include "zstd/decompress/huf_decompress.c"
#include "zstd/decompress/zstd_ddict.c"
#include "zstd/decompress/zstd_decompress.c"
#include "zstd/decompress/zstd_decompress_block.c"
#pragma clang attribute pop

static void *zstd_alloc(void *opaque, size_t size) {
    (void)opaque;
    return sl_buf_alloc(size);
}

static void zstd_free(void *opaque, void *block) {
    (void)opaque;
    sl_buf_free(block);
}

static const ZSTD_customMem MEMORY = {zstd_alloc, zstd_free, NULL};

static ZSTD_DCtx *new_dctx(void) {
    ZSTD_DCtx *d = ZSTD_createDCtx_advanced(MEMORY);
    if (!d) abort();
    return d;
}

/* The smallest power of two at least `bytes`, as a log, within what zstd allows. */
static int window_log(uint64_t bytes) {
    int log = ZSTD_WINDOWLOG_MIN;
    while (log < ZSTD_WINDOWLOG_MAX && ((uint64_t)1 << log) < bytes) log++;
    return log;
}

/* What went wrong, in words, as zstd's own error strings are left out. `frame` is where the frame that failed starts, for a window that's too large. */
static void explain(char *out, size_t room, size_t code, const unsigned char *frame, size_t frame_size, uint64_t window) {
    switch (ZSTD_getErrorCode(code)) {
    case ZSTD_error_prefix_unknown: snprintf(out, room, "it isn't zstd"); return;
    case ZSTD_error_version_unsupported: snprintf(out, room, "it's an old zstd format, from before version 0.8, which isn't read"); return;
    case ZSTD_error_frameParameter_unsupported: snprintf(out, room, "its frame header has flags that mean nothing"); return;
    case ZSTD_error_frameParameter_windowTooLarge: {
        ZSTD_FrameHeader h;
        if (frame && ZSTD_getFrameHeader(&h, frame, frame_size) == 0 && h.windowSize > window && h.windowSize <= (uint64_t)1 << ZSTD_WINDOWLOG_MAX) {
            snprintf(out, room, "a frame in it needs a window of %llu bytes, more than the %llu it's allowed: `window: %llu` takes it", h.windowSize, (unsigned long long)window, h.windowSize);
        } else {
            snprintf(out, room, "a frame in it needs a larger window than zstd allows");
        }
        return;
    }
    case ZSTD_error_checksum_wrong: snprintf(out, room, "its checksum is wrong"); return;
    case ZSTD_error_dictionary_wrong: snprintf(out, room, "it was made with a dictionary, which isn't read"); return;
    case ZSTD_error_memory_allocation: snprintf(out, room, "there isn't the memory to read it"); return;
    default: snprintf(out, room, "it's damaged"); return; /* which zstd calls different things depending on where the input was cut */
    }
}

static _Thread_local bool last_too_large;
static _Thread_local char last_error[192];

typedef struct Whole {
    const unsigned char *in;
    size_t in_size, limit;
    unsigned char *out;
    size_t out_size;
    bool failed, too_large;
    char why[192];
} Whole;

static void whole_fail(Whole *w, size_t code, const unsigned char *frame, size_t frame_size) {
    w->failed = true;
    explain(w->why, sizeof w->why, code, frame, frame_size, (uint64_t)1 << ZSTD_WINDOWLOG_MAX);
}

/* Every frame says how much it holds, as one made all at once does: each goes straight into the result, which needs no window of its own. False if any doesn't. */
static bool whole_known(Whole *w, ZSTD_DCtx *d) {
    unsigned long long total = 0;
    for (size_t at = 0; at < w->in_size;) {
        const size_t frame = ZSTD_findFrameCompressedSize(w->in + at, w->in_size - at);
        if (ZSTD_isError(frame)) return false;
        const unsigned long long n = ZSTD_getFrameContentSize(w->in + at, frame);
        if (n == ZSTD_CONTENTSIZE_UNKNOWN || n == ZSTD_CONTENTSIZE_ERROR) return false;
        if (n > w->limit - total) {
            w->failed = w->too_large = true;
            return true;
        }
        total += n;
        at += frame;
    }
    w->out = malloc((size_t)total + 1);
    if (!w->out) abort();
    for (size_t at = 0; at < w->in_size;) {
        const size_t frame = ZSTD_findFrameCompressedSize(w->in + at, w->in_size - at);
        const size_t made = ZSTD_decompressDCtx(d, w->out + w->out_size, (size_t)total - w->out_size, w->in + at, frame);
        if (ZSTD_isError(made)) {
            whole_fail(w, made, w->in + at, frame);
            return true;
        }
        w->out_size += made;
        at += frame;
    }
    return true;
}

/* At most what the frames from `at` on can make, by their block headers, or 0 if they're damaged or it's more than could be set aside. */
static size_t rest_bound(const Whole *w, size_t at) {
    const unsigned long long bound = ZSTD_decompressBound(w->in + at, w->in_size - at);
    return bound == ZSTD_CONTENTSIZE_ERROR || bound > SIZE_MAX / 64 ? 0 : (size_t)bound;
}

/* Frames made a piece at a time don't say how much they hold. Each is decoded a block at a time straight into the result, which grows up to `limit`: zstd looks
 * back into what the frame has made where it lies in the result, so the result is the frame's window and nothing else is set aside, whatever window the frame
 * asks for. Ten bytes may ask for 2 GiB and make one. What's looked back into can't move, so a frame that runs out of room is decoded again from its start into
 * a result at least twice as large: at worst three times the work for that frame. How large is guessed from the block headers, as zstd makes every block but
 * a frame's last as large as it can, so the tool's frames are decoded once; but no more than 32 times the input to start with, or 8 times what a frame ran out
 * of room in, as a frame of empty blocks says it could make 128 KiB with each 3 bytes. */
static void whole_streamed(Whole *w, ZSTD_DCtx *d) {
    /* A block more than `limit`, so a block always has room once it's that large: one that doesn't fit then is damaged, and one that fits and goes past `limit`
     * is too large, as when zstd had a window of its own and gave the result what it made a block at a time. */
    const size_t most = w->limit + 1 + ZSTD_BLOCKSIZE_MAX;
    size_t capacity = w->in_size * 4 < 65536 ? 65536 : w->in_size * 4;
    const size_t bound = rest_bound(w, 0), far = w->in_size * 32 < capacity ? capacity : w->in_size * 32;
    if (bound > capacity) capacity = bound < far ? bound : far;
    if (capacity > most) capacity = most;
    free(w->out);
    w->out = malloc(capacity + 1);
    if (!w->out) abort();
    w->out_size = 0;
    size_t at = 0;
    while (at < w->in_size) {
        ZSTD_FrameHeader h;
        const size_t header = ZSTD_getFrameHeader(&h, w->in + at, w->in_size - at);
        if (ZSTD_isError(header)) {
            whole_fail(w, header, w->in + at, w->in_size - at);
            return;
        }
        if (header > 0) break; /* cut short */
        /* What a frame says it holds is as much room as it gets, as zstd's own buffer for it was that large, so one that holds more is damaged. */
        const unsigned long long said = h.frameType == ZSTD_frame && h.frameContentSize != ZSTD_CONTENTSIZE_UNKNOWN ? h.frameContentSize : ULLONG_MAX;
        /* A window larger than zstd allows is refused, as zstd refused it when it set one aside: but for a frame that says a size that fits, as one of those was
         * decoded straight into the result. A dictionary is refused first. */
        const bool fits = said <= w->limit - w->out_size;
        if (!fits && h.frameType == ZSTD_frame && h.dictID == 0 && h.windowSize > (uint64_t)1 << ZSTD_WINDOWLOG_MAX) {
            whole_fail(w, (size_t)-ZSTD_error_frameParameter_windowTooLarge, NULL, 0);
            return;
        }
        const size_t frame_at = at, frame_out = w->out_size;
        ZSTD_decompressBegin(d);
        for (size_t need; (need = ZSTD_nextSrcSizeToDecompress(d)) > 0;) {
            if (need > w->in_size - at) goto cut_short;
            size_t room = capacity - w->out_size;
            bool cramped = room < h.blockSizeMax && capacity < most;
            if (said - (w->out_size - frame_out) < room) room = (size_t)(said - (w->out_size - frame_out)), cramped = false;
            const size_t made = ZSTD_decompressContinue(d, w->out + w->out_size, room, w->in + at, need);
            if (ZSTD_isError(made) && ZSTD_getErrorCode(made) == ZSTD_error_dstSize_tooSmall && cramped) {
                const size_t rest = rest_bound(w, frame_at), far = capacity > most / 8 ? most : capacity * 8;
                size_t grown = capacity > most / 2 ? most : capacity * 2;
                if (frame_out + rest > grown) grown = frame_out + rest < far ? frame_out + rest : far;
                capacity = grown < most ? grown : most;
                unsigned char *moved = realloc(w->out, capacity + 1);
                if (!moved) abort();
                w->out = moved;
                at = frame_at, w->out_size = frame_out;
                ZSTD_decompressBegin(d);
                continue;
            }
            if (ZSTD_isError(made)) {
                whole_fail(w, made, w->in + frame_at, w->in_size - frame_at);
                return;
            }
            at += need;
            w->out_size += made;
            if (w->out_size > w->limit) {
                w->failed = w->too_large = true;
                return;
            }
            /* Its size against what it said, once the blocks are over and before the checksum, as zstd doesn't when the last block is empty. */
            const bool over = ZSTD_nextSrcSizeToDecompress(d) == 0 || ZSTD_nextInputType(d) == ZSTDnit_checksum;
            if (over && said != ULLONG_MAX && w->out_size - frame_out != said) {
                whole_fail(w, (size_t)-ZSTD_error_corruption_detected, NULL, 0);
                return;
            }
        }
    }
    if (at == w->in_size) return;
cut_short:
    w->failed = true;
    snprintf(w->why, sizeof w->why, "it's cut short");
}

static void decompress_job(void *arg) {
    Whole *w = arg;
    ZSTD_DCtx *d = new_dctx();
    if (w->in_size == 0) {
        w->failed = true;
        snprintf(w->why, sizeof w->why, "it's cut short");
    } else if (!whole_known(w, d)) {
        whole_streamed(w, d);
    }
    ZSTD_freeDCtx(d);
}

SlString *sl_zstd_decompress(const SlString *data, int64_t limit) {
    Whole w = {.in = (const unsigned char *)data->bytes, .in_size = (size_t)data->len, .limit = limit < 0 ? 0 : (size_t)limit};
    sl_blocking(decompress_job, &w);
    if (w.failed) {
        last_too_large = w.too_large;
        snprintf(last_error, sizeof last_error, "%s", w.why);
        free(w.out);
        return NULL;
    }
    w.out[w.out_size] = 0;
    return sl_string_take((char *)w.out, (int64_t)w.out_size);
}

bool sl_zstd_too_large(void) { return last_too_large; }
SlString *sl_zstd_error(void) { return sl_string_copy(last_error, (int64_t)strlen(last_error)); }

/* A piece at a time. zstd keeps the window and any part of a block it's been given, so only input it hasn't taken yet is kept here, which is little but
 * the start of a frame, whose header is read here first to check its window. */
enum { PIECE = 65536 };

struct SlUnzstd {
    ZSTD_DCtx *d;
    unsigned char *in;
    size_t in_at, in_size, in_capacity;
    uint64_t window;
    bool at_frame, any_frame, failed, last;
    unsigned char out[PIECE];
};

SlUnzstd *sl_unzstd_new(int64_t window) {
    SlUnzstd *z = calloc(1, sizeof *z);
    if (!z) abort();
    z->d = new_dctx();
    z->window = window < 1 ? 1 : (uint64_t)window;
    z->at_frame = true;
    ZSTD_DCtx_setParameter(z->d, ZSTD_d_windowLogMax, window_log(z->window));
    return z;
}

void sl_unzstd_free(SlUnzstd *z) {
    ZSTD_freeDCtx(z->d);
    free(z->in);
    free(z);
}

void sl_unzstd_feed(SlUnzstd *z, const SlString *data) {
    const size_t left = z->in_size - z->in_at, more = (size_t)data->len;
    if (left + more > z->in_capacity) {
        unsigned char *grown = malloc(left + more);
        if (!grown) abort();
        if (left) memcpy(grown, z->in + z->in_at, left);
        free(z->in);
        z->in = grown;
        z->in_capacity = left + more;
    } else if (left) {
        memmove(z->in, z->in + z->in_at, left);
    }
    if (more) memcpy(z->in + left, data->bytes, more);
    z->in_at = 0;
    z->in_size = left + more;
}

static SlString *unzstd_fail(SlUnzstd *z, const char *why) {
    z->failed = true;
    last_too_large = false;
    snprintf(last_error, sizeof last_error, "%s", why);
    return NULL;
}

SlString *sl_unzstd_next(SlUnzstd *z, bool last) {
    if (z->failed) return NULL;
    z->last = last;
    for (;;) {
        /* Before anything's been fed, `in` is NULL, and NULL + 0 is undefined before C23, which clang 18's UBSan says. */
        const unsigned char *at = z->in ? z->in + z->in_at : NULL;
        const size_t have = z->in_size - z->in_at;
        if (z->at_frame) {
            if (have == 0) {
                if (last && !z->any_frame) return unzstd_fail(z, "it's cut short");
                return sl_string_copy("", 0);
            }
            ZSTD_FrameHeader h;
            const size_t need = ZSTD_getFrameHeader(&h, at, have);
            if (ZSTD_isError(need)) {
                char why[192];
                explain(why, sizeof why, need, at, have, z->window);
                return unzstd_fail(z, why);
            }
            if (need > 0) {
                if (last) return unzstd_fail(z, "it's cut short");
                return sl_string_copy("", 0);
            }
            if (h.frameType == ZSTD_frame && h.windowSize > z->window) {
                char why[192];
                snprintf(why, sizeof why, "a frame in it needs a window of %llu bytes, more than the %llu it's allowed: `window: %llu` takes it", h.windowSize, (unsigned long long)z->window, h.windowSize);
                return unzstd_fail(z, why);
            }
            z->at_frame = false;
        }
        ZSTD_inBuffer in = {at, have, 0};
        ZSTD_outBuffer out = {z->out, PIECE, 0};
        const size_t left = ZSTD_decompressStream(z->d, &out, &in);
        z->in_at += in.pos;
        if (ZSTD_isError(left)) {
            char why[192];
            explain(why, sizeof why, left, at, have, z->window);
            return unzstd_fail(z, why);
        }
        if (left == 0) {
            z->at_frame = true;
            z->any_frame = true;
        }
        if (out.pos > 0) return sl_string_copy((const char *)z->out, (int64_t)out.pos);
        if (left == 0) continue;
        if (in.pos == 0 || z->in_at == z->in_size) {
            if (last) return unzstd_fail(z, "it's cut short");
            return sl_string_copy("", 0);
        }
    }
}

bool sl_unzstd_done(SlUnzstd *z) { return !z->failed && z->last && z->at_frame && z->any_frame && z->in_at == z->in_size; }
int64_t sl_unzstd_unused(SlUnzstd *z) { return (int64_t)(z->in_size - z->in_at); }
