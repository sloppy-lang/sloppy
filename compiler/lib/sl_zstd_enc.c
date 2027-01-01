/* `import std/zstd`'s encoder, around zstd's own in lib/zstd. See sl_zstd.h. */
#include "sl_zstd.h"
#include "sl_zstd_own.h"

#include <stdatomic.h>

static _Atomic(const void *) finders; /* sl_zstd_high.c's table, once something may ask for a level above 4 */

void sl_zstd_enc_finders(const void *table) { atomic_store_explicit(&finders, table, memory_order_release); }

#pragma clang attribute push(__attribute__((internal_linkage)), apply_to = function)
#include "sl_zstd_encoder.h"

/* zstd's functions of these names are in sl_zstd_high.c, as its own. Here, each calls that one. */
#define FINDER(NAME) \
    size_t ZSTD_compressBlock_##NAME(ZSTD_MatchState_t *ms, SeqStore_t *store, U32 rep[ZSTD_REP_NUM], const void *src, size_t size) { \
        return ((const SlZstdFinders *)atomic_load_explicit(&finders, memory_order_acquire))->NAME(ms, store, rep, src, size); \
    }
SL_ZSTD_FINDERS(FINDER)

/* And what zstd calls only with a dictionary, which nothing here gives it. */
#define NEVER(NAME) \
    size_t ZSTD_compressBlock_##NAME(ZSTD_MatchState_t *ms, SeqStore_t *store, U32 rep[ZSTD_REP_NUM], const void *src, size_t size) { \
        (void)ms, (void)store, (void)rep, (void)src, (void)size; \
        abort(); \
    }
NEVER(greedy_dictMatchState)
NEVER(greedy_dictMatchState_row)
NEVER(greedy_dedicatedDictSearch)
NEVER(greedy_dedicatedDictSearch_row)
NEVER(lazy_dictMatchState)
NEVER(lazy_dictMatchState_row)
NEVER(lazy_dedicatedDictSearch)
NEVER(lazy_dedicatedDictSearch_row)
NEVER(lazy2_dictMatchState)
NEVER(lazy2_dictMatchState_row)
NEVER(lazy2_dedicatedDictSearch)
NEVER(lazy2_dedicatedDictSearch_row)
NEVER(btlazy2_dictMatchState)
NEVER(btopt_dictMatchState)
NEVER(btultra_dictMatchState)
void ZSTD_dedicatedDictSearch_lazy_loadDictionary(ZSTD_MatchState_t *ms, const BYTE *ip) { (void)ms, (void)ip, abort(); }
U32 ZSTD_insertAndFindFirstIndex(ZSTD_MatchState_t *ms, const BYTE *ip) { (void)ms, (void)ip, abort(); }
void ZSTD_row_update(ZSTD_MatchState_t *ms, const BYTE *ip) { (void)ms, (void)ip, abort(); }
void ZSTD_updateTree(ZSTD_MatchState_t *ms, const BYTE *ip, const BYTE *end) { (void)ms, (void)ip, (void)end, abort(); }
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

/* A piece this large is compressed on the blocking pool; a smaller one takes about a millisecond at most, as gzip's do. */
enum { BLOCKING_FROM = 256 * 1024 };

/* The level of the next frame. For some sizes of input zstd does level 4 as the levels above it are, which would be in sl_zstd_high.c. So it's done as level 3
 * is, with level 4's larger tables. */
static void set_level(ZSTD_CCtx *c, int64_t level) {
    ZSTD_CCtx_setParameter(c, ZSTD_c_compressionLevel, (int)level);
    ZSTD_CCtx_setParameter(c, ZSTD_c_strategy, level == 4 ? ZSTD_dfast : 0);
}

static ZSTD_CCtx *new_cctx(int64_t level) {
    ZSTD_CCtx *c = ZSTD_createCCtx_advanced(MEMORY);
    if (!c) abort();
    set_level(c, level);
    ZSTD_CCtx_setParameter(c, ZSTD_c_checksumFlag, 1);
    return c;
}

/* Room for `size` bytes and a NUL, given back to the size used when that's much less. */
static SlString *taken(char *out, size_t room, size_t size) {
    if (size < room / 2) {
        char *smaller = realloc(out, size + 1);
        if (smaller) out = smaller;
    }
    out[size] = 0;
    return sl_string_take(out, (int64_t)size);
}

typedef struct FrameJob {
    const SlString *data;
    int64_t level;
    char *out;
    size_t room, size;
} FrameJob;

/* Past this, a thread's context is given back after its frame, as a high level on a big input can make it hundreds of megabytes. */
enum { KEPT_MOST = 4 << 20 };

/* One context per thread, made for whatever level is asked: it keeps its tables between frames, so a frame per piece costs no setting up. */
static void frame_job(void *arg) {
    static _Thread_local ZSTD_CCtx *kept;
    FrameJob *job = arg;
    if (!kept) kept = new_cctx(job->level);
    ZSTD_CCtx_reset(kept, ZSTD_reset_session_only);
    set_level(kept, job->level);
    const size_t made = ZSTD_compress2(kept, job->out, job->room, job->data->bytes, (size_t)job->data->len);
    if (ZSTD_isError(made)) abort(); /* only for a mistake here, as there's room for the worst case */
    job->size = made;
    if (ZSTD_sizeof_CCtx(kept) > KEPT_MOST) {
        ZSTD_freeCCtx(kept);
        kept = NULL;
    }
}

SlString *sl_zstd_enc_frame(const SlString *data, int64_t level) {
    FrameJob job = {data, level, NULL, ZSTD_compressBound((size_t)data->len), 0};
    job.out = malloc(job.room + 1);
    if (!job.out) abort();
    if (data->len < BLOCKING_FROM) frame_job(&job);
    else sl_blocking(frame_job, &job);
    return taken(job.out, job.room, job.size);
}

struct SlZstdStream {
    ZSTD_CCtx *c;
};

SlZstdStream *sl_zstd_enc_stream_new(int64_t level, int64_t window) {
    SlZstdStream *s = malloc(sizeof *s);
    if (!s) abort();
    s->c = new_cctx(level);
    int log = ZSTD_WINDOWLOG_MIN;
    while (log < ZSTD_WINDOWLOG_MAX && ((int64_t)1 << log) < window) log++;
    ZSTD_CCtx_setParameter(s->c, ZSTD_c_windowLog, log);
    return s;
}

void sl_zstd_enc_stream_free(SlZstdStream *s) {
    ZSTD_freeCCtx(s->c);
    free(s);
}

typedef struct StreamJob {
    ZSTD_CCtx *c;
    const SlString *data;
    ZSTD_EndDirective how;
    char *out;
    size_t room, size;
} StreamJob;

static void stream_job(void *arg) {
    StreamJob *job = arg;
    ZSTD_inBuffer in = {job->data ? job->data->bytes : "", job->data ? (size_t)job->data->len : 0, 0};
    for (;;) {
        ZSTD_outBuffer out = {job->out, job->room, job->size};
        const size_t left = ZSTD_compressStream2(job->c, &out, &in, job->how);
        if (ZSTD_isError(left)) abort();
        job->size = out.pos;
        if (left == 0 && in.pos == in.size) return;
        job->room *= 2;
        char *grown = realloc(job->out, job->room + 1);
        if (!grown) abort();
        job->out = grown;
    }
}

static SlString *stream_run(SlZstdStream *s, const SlString *data, ZSTD_EndDirective how) {
    StreamJob job = {s->c, data, how, NULL, ZSTD_compressBound(data ? (size_t)data->len : 0) + 32, 0};
    job.out = malloc(job.room + 1);
    if (!job.out) abort();
    if (!data || data->len < BLOCKING_FROM) stream_job(&job);
    else sl_blocking(stream_job, &job);
    return taken(job.out, job.room, job.size);
}

SlString *sl_zstd_enc_stream_add(SlZstdStream *s, const SlString *data) { return stream_run(s, data, ZSTD_e_flush); }
SlString *sl_zstd_enc_stream_end(SlZstdStream *s) { return stream_run(s, NULL, ZSTD_e_end); }
