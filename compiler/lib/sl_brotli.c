/* `import std/brotli`'s decoder, around brotli's own in lib/brotli. See sl_brotli.h. */
#include "sl_brotli.h"
#include "sl_gzip.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "brotli/decode.h"

/* brotli's dictionary, which every stream may refer to: 122,784 bytes, built with BROTLI_EXTERNAL_DICTIONARY_DATA so it can be given here. It's in the program
 * as gzip, 58,916 bytes, made from lib/brotli/dictionary.gz, and inflated the first time a decoder is made, by `import std/gzip`'s inflater. */
extern const unsigned char sl_brotli_dictionary_gz[];
extern const size_t sl_brotli_dictionary_gz_size;
void BrotliSetDictionaryData(const uint8_t *data);

enum { DICTIONARY_SIZE = 122784 };

static pthread_once_t dictionary_once = PTHREAD_ONCE_INIT;
static unsigned char *dictionary;

static void inflate_dictionary(void) {
    dictionary = malloc(DICTIONARY_SIZE);
    if (!dictionary) abort();
    SlInflater *z = sl_inflate_new(1);
    SlString packed;
    memset(&packed, 0, sizeof packed);
    packed.len = (int64_t)sl_brotli_dictionary_gz_size;
    packed.bytes = (const char *)sl_brotli_dictionary_gz;
    sl_inflate_feed(z, &packed);
    size_t made = 0;
    for (;;) {
        SlString *piece = sl_inflate_next(z, true);
        if (!piece || made + (size_t)piece->len > DICTIONARY_SIZE) abort(); /* it's built in, and checked by its CRC-32 */
        memcpy(dictionary + made, piece->bytes, (size_t)piece->len);
        made += (size_t)piece->len;
        const bool empty = piece->len == 0;
        sl_release(piece);
        if (empty) break;
    }
    if (made != DICTIONARY_SIZE || !sl_inflate_done(z)) abort();
    sl_inflate_free(z);
    BrotliSetDictionaryData(dictionary);
}

static void *brotli_alloc(void *opaque, size_t size) {
    (void)opaque;
    return sl_buf_alloc(size);
}

static void brotli_free(void *opaque, void *block) {
    (void)opaque;
    if (block) sl_buf_free(block);
}

static BrotliDecoderState *new_decoder(void) {
    pthread_once(&dictionary_once, inflate_dictionary);
    BrotliDecoderState *d = BrotliDecoderCreateInstance(brotli_alloc, brotli_free, NULL);
    if (!d) abort();
    return d;
}

/* What went wrong, in words, as brotli has no error strings of its own. Where the input was cut decides which of its format errors it is, so they're one. */
static const char *explain(BrotliDecoderErrorCode code) {
    if (code == BROTLI_DECODER_ERROR_FORMAT_WINDOW_BITS) return "it's large-window brotli, which isn't read";
    if (code <= BROTLI_DECODER_ERROR_ALLOC_CONTEXT_MODES && code >= BROTLI_DECODER_ERROR_ALLOC_BLOCK_TYPE_TREES) return "there isn't the memory to read it";
    return "it's damaged";
}

static _Thread_local bool last_too_large;
static _Thread_local char last_error[192];

typedef struct Whole {
    const unsigned char *in;
    size_t in_size, limit;
    unsigned char *out;
    size_t out_size;
    bool failed, too_large;
    const char *why;
} Whole;

/* Streamed into a result that grows, up to `limit`, as a stream doesn't say how much it holds. All of it is held anyway, so any window is fine. */
static void decompress_job(void *arg) {
    Whole *w = arg;
    BrotliDecoderState *d = new_decoder();
    size_t capacity = w->in_size * 4 < 65536 ? 65536 : w->in_size * 4;
    if (capacity > w->limit + 1) capacity = w->limit + 1;
    w->out = malloc(capacity + 1);
    if (!w->out) abort();
    const uint8_t *in = w->in;
    size_t in_left = w->in_size;
    for (;;) {
        if (w->out_size == capacity) {
            if (capacity > w->limit) {
                w->failed = w->too_large = true;
                break;
            }
            capacity = capacity > (w->limit + 1) / 2 ? w->limit + 1 : capacity * 2;
            unsigned char *grown = realloc(w->out, capacity + 1);
            if (!grown) abort();
            w->out = grown;
        }
        uint8_t *out = w->out + w->out_size;
        size_t out_left = capacity - w->out_size;
        const BrotliDecoderResult r = BrotliDecoderDecompressStream(d, &in_left, &in, &out_left, &out, NULL);
        w->out_size = capacity - out_left;
        if (w->out_size > w->limit) {
            w->failed = w->too_large = true;
            break;
        }
        if (r == BROTLI_DECODER_RESULT_ERROR) {
            w->failed = true;
            w->why = explain(BrotliDecoderGetErrorCode(d));
            break;
        }
        if (r == BROTLI_DECODER_RESULT_SUCCESS) {
            if (in_left) {
                w->failed = true;
                w->why = "there's something after its end";
            }
            break;
        }
        if (r == BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT) {
            w->failed = true;
            w->why = "it's cut short";
            break;
        }
    }
    BrotliDecoderDestroyInstance(d);
}

SlString *sl_brotli_decompress(const SlString *data, int64_t limit) {
    Whole w = {.in = (const unsigned char *)data->bytes, .in_size = (size_t)data->len, .limit = limit < 0 ? 0 : (size_t)limit};
    sl_blocking(decompress_job, &w);
    if (w.failed) {
        last_too_large = w.too_large;
        snprintf(last_error, sizeof last_error, "%s", w.why ? w.why : "");
        free(w.out);
        return NULL;
    }
    w.out[w.out_size] = 0;
    return sl_string_take((char *)w.out, (int64_t)w.out_size);
}

bool sl_brotli_too_large(void) { return last_too_large; }
SlString *sl_brotli_error(void) { return sl_string_copy(last_error, (int64_t)strlen(last_error)); }

/* A piece at a time. brotli takes all the input it's given unless its output is full, and keeps the window, so only what it hasn't taken is kept here. */
enum { PIECE = 65536 };

struct SlUnbrotli {
    BrotliDecoderState *d;
    unsigned char *in;
    size_t in_at, in_size, in_capacity;
    uint64_t window;
    bool checked, ended, failed, last;
    unsigned char out[PIECE];
};

SlUnbrotli *sl_unbrotli_new(int64_t window) {
    SlUnbrotli *b = calloc(1, sizeof *b);
    if (!b) abort();
    b->d = new_decoder();
    b->window = window < 1 ? 1 : (uint64_t)window;
    return b;
}

void sl_unbrotli_free(SlUnbrotli *b) {
    BrotliDecoderDestroyInstance(b->d);
    free(b->in);
    free(b);
}

void sl_unbrotli_feed(SlUnbrotli *b, const SlString *data) {
    const size_t left = b->in_size - b->in_at, more = (size_t)data->len;
    if (left + more > b->in_capacity) {
        unsigned char *grown = malloc(left + more);
        if (!grown) abort();
        if (left) memcpy(grown, b->in + b->in_at, left);
        free(b->in);
        b->in = grown;
        b->in_capacity = left + more;
    } else if (left) {
        memmove(b->in, b->in + b->in_at, left);
    }
    if (more) memcpy(b->in + left, data->bytes, more);
    b->in_at = 0;
    b->in_size = left + more;
}

static SlString *unbrotli_fail(SlUnbrotli *b, const char *why) {
    b->failed = true;
    last_too_large = false;
    snprintf(last_error, sizeof last_error, "%s", why);
    return NULL;
}

/* The window a stream asks for, from its first 7 bits, as RFC 7932 9.1 has them: 1 << WBITS bytes, which is what the decoder holds. 0 for large-window
 * brotli, which the decoder refuses itself. */
static uint64_t window_asked(unsigned char first) {
    if (!(first & 1)) return (uint64_t)1 << 16;
    const unsigned n = (first >> 1) & 7, m = (first >> 4) & 7;
    if (n) return (uint64_t)1 << (17 + n);
    if (m == 1) return 0;
    return (uint64_t)1 << (m ? 8 + m : 17);
}

SlString *sl_unbrotli_next(SlUnbrotli *b, bool last) {
    if (b->failed) return NULL;
    b->last = last;
    const size_t have = b->in_size - b->in_at;
    if (b->ended) {
        if (have) return unbrotli_fail(b, "there's something after its end");
        return sl_string_copy("", 0);
    }
    if (!b->checked) {
        if (!have) {
            if (last) return unbrotli_fail(b, "it's cut short");
            return sl_string_copy("", 0);
        }
        const uint64_t asked = window_asked(b->in[b->in_at]);
        if (asked > b->window) {
            char why[192];
            snprintf(why, sizeof why, "it needs a window of %llu bytes, more than the %llu it's allowed: `window: %llu` takes it", (unsigned long long)asked, (unsigned long long)b->window, (unsigned long long)asked);
            return unbrotli_fail(b, why);
        }
        b->checked = true;
    }
    const uint8_t *in = b->in + b->in_at;
    size_t in_left = have;
    uint8_t *out = b->out;
    size_t out_left = PIECE;
    const BrotliDecoderResult r = BrotliDecoderDecompressStream(b->d, &in_left, &in, &out_left, &out, NULL);
    b->in_at += have - in_left;
    if (r == BROTLI_DECODER_RESULT_ERROR) return unbrotli_fail(b, explain(BrotliDecoderGetErrorCode(b->d)));
    if (r == BROTLI_DECODER_RESULT_SUCCESS) {
        b->ended = true;
        if (in_left) return unbrotli_fail(b, "there's something after its end");
    }
    if (out_left < PIECE) return sl_string_copy((const char *)b->out, (int64_t)(PIECE - out_left));
    if (r == BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT && last) return unbrotli_fail(b, "it's cut short");
    return sl_string_copy("", 0);
}

bool sl_unbrotli_done(SlUnbrotli *b) { return !b->failed && b->last && b->ended && b->in_at == b->in_size; }
